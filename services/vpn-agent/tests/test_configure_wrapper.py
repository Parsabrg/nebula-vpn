"""infrastructure/configure/apply-request.py: what root lets through to the
installer, checked again whatever the agent said."""

import importlib.util
import json
import os
from pathlib import Path
from types import ModuleType

import pytest

SCRIPT = Path(__file__).resolve().parents[3] / "infrastructure" / "configure" / "apply-request.py"
JOB = "a" * 32


def _wrapper() -> ModuleType:
    spec = importlib.util.spec_from_file_location("apply_request", SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


wrapper = _wrapper()


def _request(**changes: object) -> dict[str, object]:
    return {"job": JOB, "protocols": {"grpc": 8447}, "wg_port": 51820, "hop": "", **changes}


@pytest.mark.parametrize(
    ("raw", "reason"),
    [
        ([], "the request has the wrong fields"),
        ({**_request(), "extra": 1}, "the request has the wrong fields"),
        (_request(job="A" * 32), "the job id is malformed"),
        (_request(job="a" * 32 + "\n"), "the job id is malformed"),
        (_request(protocols={"wireguard": 1}), "an unknown protocol"),
        (_request(protocols={"grpc": True}), "a port is not a number from 1 to 65535"),
        (_request(protocols={"grpc": "8447"}), "a port is not a number from 1 to 65535"),
        (_request(wg_port=0), "a port is not a number from 1 to 65535"),
        (_request(protocols={"reality": 65535}), "reality needs the port after 65535 too"),
        (_request(protocols={"grpc": 8447, "ws": 8447}), "two protocols on one port"),
        (_request(protocols={"vmess": 8454, "tcp": 8455}), "two protocols on one port"),
        (_request(protocols={"grpc": 22}), "port 22 is kept for the server itself"),
        (_request(protocols={"grpc": 2222}), "port 2222 is kept for the server itself"),
        (_request(protocols={"tcp": 443}), "TCP 443 is nginx's"),
        (_request(hop="20000-50000\n"), "the hop range is malformed"),
        (_request(hop="5000-4000"), "the hop range is not low-high within 1024-65535"),
        (_request(wg_port=30000, hop="20000-50000"), "a UDP port is inside the hop range"),
        (_request(hop=None), "the hop range is malformed"),
    ],
)
def test_refused(raw: object, reason: str) -> None:
    with pytest.raises(wrapper.Refused, match=f"^{reason}$"):
        wrapper.check(raw, wrapper.RESERVED | {2222})


def test_the_installer_gets_only_what_was_asked(tmp_path: Path) -> None:
    request = wrapper.check(
        _request(protocols={"hysteria": 443, "vmess": 8454}, hop="20000-50000"), wrapper.RESERVED
    )
    env = wrapper.environment(request, tmp_path / "codes")
    assert env["NEBULA_PROTOCOLS"] == "hysteria vmess"
    assert env["NEBULA_XRAY_HYSTERIA_PORT"] == "443"
    assert env["NEBULA_XRAY_VMESS_PORT"] == "8454"
    assert env["NEBULA_XRAY_HYSTERIA_HOP_PORTS"] == "20000-50000"
    # Built here, nothing inherited: only what the run needs.
    assert set(env) == {
        "PATH",
        "LANG",
        "HOME",
        "NEBULA_ASSUME_YES",
        "NEBULA_PROTOCOLS",
        "NEBULA_WG_LISTEN_PORT",
        "NEBULA_XRAY_HYSTERIA_HOP_PORTS",
        "NEBULA_CODES_FILE",
        "NEBULA_XRAY_HYSTERIA_PORT",
        "NEBULA_XRAY_VMESS_PORT",
    }
    # None on, and no range: still said, never left to a question.
    none = wrapper.environment(wrapper.check(_request(protocols={}), wrapper.RESERVED), tmp_path)
    assert none["NEBULA_PROTOCOLS"] == "none" and none["NEBULA_XRAY_HYSTERIA_HOP_PORTS"] == ""


def test_only_the_installer_s_error_line_is_passed_on() -> None:
    # As install.sh's die() writes it, colours included.
    log = "\x1b[1m==> Protocols\x1b[0m\nsecret stuff\n\x1b[31merror:\x1b[0m '99999' is not a port\n"
    assert wrapper.last_error(log) == "'99999' is not a port"
    assert "configure.log" in wrapper.last_error("nothing useful")


@pytest.mark.skipif(os.name == "nt", reason="O_NOFOLLOW and FIFOs are POSIX")
def test_a_request_that_is_not_a_plain_file_is_refused(tmp_path: Path) -> None:
    fifo = tmp_path / "fifo.json"
    os.mkfifo(fifo)  # type: ignore[attr-defined,unused-ignore]
    with pytest.raises(wrapper.Refused):
        wrapper.read_request(fifo)
    target = tmp_path / "target.json"
    target.write_text(json.dumps(_request()), encoding="utf-8")
    link = tmp_path / "link.json"
    link.symlink_to(target)
    with pytest.raises(OSError):
        wrapper.read_request(link)
    big = tmp_path / "big.json"
    big.write_text(" " * 5000, encoding="utf-8")
    with pytest.raises(wrapper.Refused):
        wrapper.read_request(big)
    assert wrapper.read_request(target) == _request()


def test_the_tls_key_exchange_setting_is_passed_on_only_when_asked(tmp_path: Path) -> None:
    asked = wrapper.check(_request(tls_pq="auto"), wrapper.RESERVED)
    assert wrapper.environment(asked, tmp_path)["NEBULA_TLS_PQ"] == "auto"
    left = wrapper.check(_request(), wrapper.RESERVED)
    assert "NEBULA_TLS_PQ" not in wrapper.environment(left, tmp_path)


@pytest.mark.parametrize("value", ["yes", "", 1, "auto; reboot"])
def test_an_unknown_tls_key_exchange_setting_is_refused(value: object) -> None:
    with pytest.raises(wrapper.Refused, match="TLS key exchange"):
        wrapper.check(_request(tls_pq=value), wrapper.RESERVED)


def test_the_bbr_setting_is_checked_and_passed_on_only_when_asked(tmp_path: Path) -> None:
    asked = wrapper.check(_request(bbr="off", tls_pq="on"), wrapper.RESERVED)
    assert wrapper.environment(asked, tmp_path)["NEBULA_BBR"] == "off"
    left = wrapper.check(_request(), wrapper.RESERVED)
    assert "NEBULA_BBR" not in wrapper.environment(left, tmp_path)
    for value in ("auto", "", 1, "on; reboot"):
        with pytest.raises(wrapper.Refused, match="BBR"):
            wrapper.check(_request(bbr=value), wrapper.RESERVED)


def test_upstreams_are_checked_and_written_with_the_rest_kept(tmp_path: Path) -> None:
    for raw, reason in [
        ({"job": JOB, "dns": []}, "from 1 to 8 upstreams"),
        ({"job": JOB, "dns": ["tcp://1.1.1.1:53"] * 2}, "an upstream is listed twice"),
        ({"job": JOB, "dns": ["tcp://1.1.1.1:53 -u x"]}, r"an upstream is not .*"),
        ({"job": JOB, "dns": "tcp://1.1.1.1:53"}, "from 1 to 8 upstreams"),
        ({"job": JOB, "dns": [], "hop": ""}, "the request has the wrong fields"),
    ]:
        with pytest.raises(wrapper.Refused, match=f"^{reason}$"):
            wrapper.check(raw, wrapper.RESERVED)
    request = wrapper.check({"job": JOB, "dns": ["tcp://1.1.1.1:53"]}, wrapper.RESERVED)
    assert request == {"job": JOB, "dns": ["tcp://1.1.1.1:53"]}
    dns_env = tmp_path / "dns.env"
    dns_env.write_text(
        "NEBULA_DNS_UPSTREAMS=-u https://1.1.1.1/dns-query\nNEBULA_DNS_WG=--listen=10.77.0.1\n",
        encoding="utf-8",
    )
    wrapper.set_upstreams(dns_env, ["tcp://1.1.1.1:53", "https://8.8.8.8/dns-query"])
    assert dns_env.read_text(encoding="utf-8") == (
        "NEBULA_DNS_UPSTREAMS=-u tcp://1.1.1.1:53 -u https://8.8.8.8/dns-query\n"
        "NEBULA_DNS_WG=--listen=10.77.0.1\n"
    )


def test_upstreams_that_do_not_answer_are_rolled_back(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    dns_env = tmp_path / "dns.env"
    before = "NEBULA_DNS_UPSTREAMS=-u tcp://1.1.1.1:53\nNEBULA_DNS_WG=\n"
    dns_env.write_text(before, encoding="utf-8")
    restarts: list[str] = []

    def restart() -> str:
        restarts.append("r")
        return ""

    monkeypatch.setattr(wrapper, "restart_resolver", restart)
    request = {"job": JOB, "dns": ["https://1.1.1.1/dns-query"]}

    monkeypatch.setattr(wrapper, "resolver_answers", lambda: False)
    code, output = wrapper.apply_dns(request, dns_env)
    assert code == 1 and "the old ones are back" in wrapper.last_error(output)
    assert dns_env.read_text(encoding="utf-8") == before
    assert restarts == ["r", "r"]

    monkeypatch.setattr(wrapper, "resolver_answers", lambda: True)
    assert wrapper.apply_dns(request, dns_env)[0] == 0
    assert dns_env.read_text(encoding="utf-8").startswith(
        "NEBULA_DNS_UPSTREAMS=-u https://1.1.1.1/dns-query\n"
    )
    assert wrapper.apply_dns(request, tmp_path / "none")[0] == 1


def test_the_probe_wants_an_answer_without_an_error(monkeypatch: pytest.MonkeyPatch) -> None:
    replies: list[bytes] = []

    class Udp:
        def __enter__(self) -> "Udp":
            return self

        def __exit__(self, *_: object) -> None:
            return None

        def settimeout(self, _: float) -> None:
            return None

        def sendto(self, _: bytes, __: object) -> None:
            return None

        def recv(self, _: int) -> bytes:
            if not replies:
                raise TimeoutError
            return replies.pop(0)

    monkeypatch.setattr(wrapper.socket, "socket", lambda *_: Udp())
    assert not wrapper.resolver_answers(tries=2, wait=0)
    replies.append(bytes.fromhex("abcd8182") + bytes(20))  # SERVFAIL
    assert not wrapper.resolver_answers(tries=1, wait=0)
    replies.append(bytes.fromhex("abcd8180") + bytes(20))
    assert wrapper.resolver_answers(tries=1, wait=0)


def test_the_admin_allowlist_is_checked_written_and_rolled_back(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    for bad in (["1.2.3.4"], "1.2.3.4;", "", ",".join(["10.0.0.1"] * 33)):
        with pytest.raises(wrapper.Refused):
            wrapper.check({"job": JOB, "admin_allow": bad}, wrapper.RESERVED)
    request = wrapper.check({"job": JOB, "admin_allow": "203.0.113.7, ::1"}, wrapper.RESERVED)
    assert request == {"job": JOB, "admin_allow": "203.0.113.7/32,::1/128"}

    snippet, conf = tmp_path / "allow.conf", tmp_path / "install.conf"
    snippet.write_text("# From NEBULA_ADMIN_ALLOW=any (install.sh).\n", encoding="utf-8")
    conf.write_text("NEBULA_DOMAIN=example.com\nNEBULA_ADMIN_ALLOW=any\n", encoding="utf-8")
    calls: list[tuple[str, ...]] = []
    answers = {"nginx": ""}

    def run(*args: str) -> str:
        calls.append(args)
        return answers["nginx"] if args[0].endswith("nginx") else ""

    monkeypatch.setattr(wrapper, "run", run)
    assert wrapper.apply_allow(request, snippet, conf)[0] == 0
    assert snippet.read_text(encoding="utf-8") == (
        "# From NEBULA_ADMIN_ALLOW=203.0.113.7/32,::1/128 (admin panel).\n"
        "allow 203.0.113.7/32;\nallow ::1/128;\ndeny all;\n"
    )
    assert conf.read_text(encoding="utf-8") == (
        "NEBULA_DOMAIN=example.com\nNEBULA_ADMIN_ALLOW=203.0.113.7/32,::1/128\n"
    )

    # nginx refuses it: both files as they were.
    before = snippet.read_text(encoding="utf-8"), conf.read_text(encoding="utf-8")
    answers["nginx"] = "nginx: [emerg] something"
    code, output = wrapper.apply_allow({"job": JOB, "admin_allow": "any"}, snippet, conf)
    assert code == 1 and "the old one is back" in wrapper.last_error(output)
    assert (snippet.read_text(encoding="utf-8"), conf.read_text(encoding="utf-8")) == before
    assert wrapper.apply_allow(request, tmp_path / "none", conf)[0] == 1
    assert wrapper.allow_snippet("any") == "# From NEBULA_ADMIN_ALLOW=any (admin panel).\n"


def test_the_admin_email_goes_to_certbot_and_the_saved_answers(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    for bad in (
        ["a@example.com"],
        "a@example",
        "a@example.com -q",
        "-q@example.com",
        "x" * 250 + "@example.com",
    ):
        with pytest.raises(wrapper.Refused, match=r"^the email address is malformed$"):
            wrapper.check({"job": JOB, "admin_email": bad}, wrapper.RESERVED)
    request = wrapper.check({"job": JOB, "admin_email": "ops@example.org"}, wrapper.RESERVED)
    conf, accounts = tmp_path / "install.conf", tmp_path / "accounts"
    conf.write_text(
        "NEBULA_ADMIN_EMAIL=old@example.org\nNEBULA_DOMAIN=example.org\n", encoding="utf-8"
    )
    calls: list[tuple[str, ...]] = []
    answer = {"certbot": ""}

    def run(*args: str) -> str:
        calls.append(args)
        return answer["certbot"]

    monkeypatch.setattr(wrapper, "run", run)
    # No certbot account here (a server without its own certificate).
    assert wrapper.apply_email(request, conf, accounts)[0] == 0 and calls == []
    assert conf.read_text(encoding="utf-8") == (
        "NEBULA_DOMAIN=example.org\nNEBULA_ADMIN_EMAIL=ops@example.org\n"
    )
    (accounts / "acme-v02.api.letsencrypt.org").mkdir(parents=True)
    assert wrapper.apply_email(request, conf, accounts)[0] == 0
    assert calls[0][:3] == ("/usr/bin/certbot", "update_account", "--email=ops@example.org")
    answer["certbot"] = "An unexpected error"
    code, output = wrapper.apply_email({"job": JOB, "admin_email": "x@example.org"}, conf, accounts)
    assert code == 1 and wrapper.last_error(output) == "certbot did not take the address"
    assert "ops@example.org" in conf.read_text(encoding="utf-8")


def test_a_cdn_name_is_checked_and_passed_on(tmp_path: Path) -> None:
    asked = wrapper.check(_request(cdn_name="cdn-nl.example.org"), wrapper.RESERVED)
    assert wrapper.environment(asked, tmp_path)["NEBULA_CDN_NAME"] == "cdn-nl.example.org"
    assert "NEBULA_CDN_NAME" not in wrapper.environment(
        wrapper.check(_request(), wrapper.RESERVED), tmp_path
    )
    for value in ("nodots", "a b.example.org", "x.example.org;id", "CDN.example.org", 5):
        with pytest.raises(wrapper.Refused):
            wrapper.check(_request(cdn_name=value), wrapper.RESERVED)
