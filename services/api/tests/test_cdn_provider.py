"""The CDN route's settings at Cloudflare, and the mail domain's DMARC record."""

import asyncio
import functools
import json
from typing import Any

import httpx
import pytest

from nebula_api import dns_provider
from nebula_api.dns_provider import cdn_rules, merge_rules
from nebula_api.dns_records import DMARC, Record, ServerAddress, judge, needed
from nebula_api.settings import Settings

CDN = "cdn.example.org"


class FakeZone:
    """One zone, example.org; rulesets and settings as Cloudflare keeps them."""

    def __init__(self, *, websockets: str = "off") -> None:
        self.rulesets: dict[str, list[dict[str, Any]]] = {}
        self.settings = {"websockets": websockets}
        self.txt: list[str] = []
        self.calls: list[tuple[str, str]] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        path = request.url.path.removeprefix("/client/v4")
        body: Any = json.loads(request.content) if request.content else None
        self.calls.append((request.method, path))
        if path == "/zones":
            found = request.url.params["name"] == "example.org"
            return _ok([{"id": "z1"}] if found else [])
        if "/rulesets/phases/" in path:
            phase = path.split("/phases/")[1].removesuffix("/entrypoint")
            if request.method == "GET":
                if phase not in self.rulesets:
                    return httpx.Response(404, json={"success": False, "errors": []})
                return _ok({"rules": self.rulesets[phase]})
            self.rulesets[phase] = [
                {**rule, "id": rule.get("id", f"r{i}"), "version": "1"}
                for i, rule in enumerate(body["rules"])
            ]
            return _ok({"rules": self.rulesets[phase]})
        if "/settings/" in path:
            name = path.rsplit("/", 1)[1]
            if name not in self.settings:
                return httpx.Response(
                    400, json={"success": False, "errors": [{"message": "Undefined zone setting"}]}
                )
            if request.method == "PATCH":
                self.settings[name] = body["value"]
            return _ok({"id": name, "value": self.settings[name]})
        if path.endswith("/dns_records"):
            if request.method == "GET":
                return _ok([{"id": f"t{i}", "content": c} for i, c in enumerate(self.txt)])
            self.txt.append(body["content"])
            return _ok({"id": "new"})
        raise AssertionError(f"unexpected {request.method} {path}")


def _ok(result: Any) -> httpx.Response:
    return httpx.Response(200, json={"success": True, "result": result})


def _fake(monkeypatch: pytest.MonkeyPatch, zone: FakeZone) -> FakeZone:
    real = httpx.AsyncClient
    monkeypatch.setattr(
        httpx, "AsyncClient", functools.partial(real, transport=httpx.MockTransport(zone))
    )
    return zone


def _settings(cdn_host: str = CDN) -> Settings:
    return Settings(cdn_host=cdn_host, cdn_origin_port=8445, cdn_grpc_port=8447)


def test_the_route_needs_a_port_rule_a_grpc_rule_after_it_and_a_strict_check() -> None:
    rules = cdn_rules(CDN, 8445, 8447)

    port, grpc = rules["http_request_origin"]
    assert port["action_parameters"] == {"origin": {"port": 8445}}
    assert grpc["action_parameters"] == {"origin": {"port": 8447}}
    assert "application/grpc" in grpc["expression"]
    strict, acme = rules["http_config_settings"]
    assert strict["action_parameters"] == {"ssl": "strict"}
    # The certificate's own check is left out of both, so it can pass before
    # the certificate covers the name.
    assert "not starts_with" in port["expression"]
    assert "not starts_with" in strict["expression"]
    assert acme["action_parameters"] == {"ssl": "flexible"}


def test_a_rule_doing_the_same_is_kept_and_others_are_never_touched() -> None:
    wanted = cdn_rules(CDN, 8445, 8447)["http_request_origin"]
    someone_elses = {
        "id": "x",
        "description": "blog",
        "expression": "true",
        "action": "route",
        "action_parameters": {"origin": {"port": 8080}},
        "version": "3",
    }
    by_hand = {**wanted[0], "id": "h", "description": "made by hand"}

    rules, changes = merge_rules([someone_elses, by_hand], wanted)

    assert changes == [(wanted[1]["description"], "created")]
    assert rules[0] == {k: v for k, v in someone_elses.items() if k != "version"}
    assert rules[1]["description"] == "made by hand"
    assert rules[2]["description"] == wanted[1]["description"]


def test_a_rule_of_ours_that_drifted_is_replaced_where_it_stands() -> None:
    wanted = cdn_rules(CDN, 8445, 8447)["http_request_origin"]
    stale = {**wanted[0], "id": "ours", "action_parameters": {"origin": {"port": 9999}}}

    rules, changes = merge_rules([stale], wanted)

    assert changes[0] == (wanted[0]["description"], "updated")
    assert rules[0]["id"] == "ours"
    assert rules[0]["action_parameters"] == {"origin": {"port": 8445}}


def test_apply_makes_everything_once_then_nothing(monkeypatch: pytest.MonkeyPatch) -> None:
    zone = _fake(monkeypatch, FakeZone())

    first = asyncio.run(dns_provider.apply_cdn("secret", _settings()))

    assert {(a.what, a.change) for a in first} >= {
        ("origin rules", "created"),
        ("configuration rule", "created"),
        ("websockets", "updated"),
    }
    assert all(a.ok for a in first)
    assert len(zone.rulesets["http_request_origin"]) == 2
    assert len(zone.rulesets["http_config_settings"]) == 2
    assert zone.settings["websockets"] == "on"
    assert any(a.what == "grpc" and "dashboard" in a.detail for a in first)

    second = asyncio.run(dns_provider.apply_cdn("secret", _settings()))

    assert all(a.change is None for a in second)
    puts = [call for call in zone.calls if call[0] == "PUT"]
    assert len(puts) == 2, "the second run must not write the rules again"


def test_a_name_outside_the_account_is_skipped_and_said_so(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _fake(monkeypatch, FakeZone())

    (result,) = asyncio.run(dns_provider.apply_cdn("secret", _settings("d1.cloudfront.net")))

    assert result.detail == "not in this Cloudflare account"
    assert result.ok


def test_a_refused_change_is_reported_as_a_failure(monkeypatch: pytest.MonkeyPatch) -> None:
    zone = FakeZone()
    zone.settings = {}  # every settings call is refused
    _fake(monkeypatch, zone)

    results = asyncio.run(dns_provider.apply_cdn("secret", _settings()))

    assert not results[-1].ok
    assert "Undefined zone setting" in results[-1].detail


def test_without_cdn_names_nothing_is_asked(monkeypatch: pytest.MonkeyPatch) -> None:
    zone = _fake(monkeypatch, FakeZone())

    assert asyncio.run(dns_provider.apply_cdn("secret", _settings(""))) == []
    assert zone.calls == []


def test_the_mail_domain_needs_a_dmarc_record_only_when_mail_is_sent() -> None:
    servers = [ServerAddress("de-1", "vpn.example.org", "172.30.101.1")]

    without = needed(Settings(public_ip="198.51.100.7"), servers, [])
    with_mail = needed(Settings(public_ip="198.51.100.7", mail_domain="Example.org"), servers, [])

    assert not [r for r in without if r.type == "TXT"]
    (dmarc,) = [r for r in with_mail if r.type == "TXT"]
    assert (dmarc.name, dmarc.value, dmarc.purpose) == ("_dmarc.example.org", DMARC, "mail")


@pytest.mark.parametrize(
    ("found", "ok"),
    [
        ([], False),
        (['"v=dmarc1; p=reject; rua=mailto:a@example.org"'], True),
        (['"google-site-verification=abc"'], False),
    ],
)
def test_any_dmarc_policy_counts(found: list[str], ok: bool) -> None:
    record = Record("_dmarc.example.org", "TXT", DMARC, "mail")

    assert judge(record, found).ok is ok


def test_dmarc_is_added_beside_other_txt_records_never_over_them(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    zone = _fake(monkeypatch, FakeZone())
    zone.txt = ["google-site-verification=abc"]
    record = Record("_dmarc.example.org", "TXT", DMARC, "mail")

    (first,) = asyncio.run(dns_provider.apply("secret", [record]))
    (second,) = asyncio.run(dns_provider.apply("secret", [record]))

    assert first.change == "created"
    assert second.change is None
    assert zone.txt == ["google-site-verification=abc", DMARC]


def test_a_name_too_deep_for_cloudflares_certificate_is_refused(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    zone = _fake(monkeypatch, FakeZone())

    (result,) = asyncio.run(dns_provider.apply_cdn("secret", _settings("cdn.vpn.example.org")))

    assert not result.ok
    assert "one level under example.org" in result.detail
    assert not zone.rulesets, "no rules are made for a name that cannot work"
