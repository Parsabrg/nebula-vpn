"""The DNS tunnel's other engines, StormDNS and Soar, and the router on port 53.

Like CottenDNS (cottendns.py), each forwards every tunnelled connection to
this server's VLESS Encryption inbound and nowhere else: StormDNS in its TCP
mode (FORWARD_IP/FORWARD_PORT), Soar through nebula-soar, whose server dials
only its -target. Each listens on loopback; the router (CottenRouter, as
nebula-dnsrouter) holds port 53 of the server's address and sends each name
to its engine unchanged. Where another program owns port 53 there is no
router here (dns_router_listen empty): that program forwards the names.

Names and keys come from the control plane (api/v1_dns_tunnel.py) as desired
state. No names for an engine: it is stopped and its files removed.
"""

import asyncio
import json
from pathlib import Path

from nebula_agent.drivers.cottendns import _quote, _remove, _systemctl, _write_if_changed
from nebula_agent.settings import Settings

STORMDNS_UNIT = "nebula-stormdns.service"
SOAR_UNIT = "nebula-soar.service"
ROUTER_UNIT = "nebula-dnsrouter.service"


def render_stormdns_config(settings: Settings, domains: list[str]) -> str:
    host, _, port = settings.stormdns_listen.rpartition(":")
    key_file = Path(str(settings.stormdns_config_file)).with_name("key")
    return "\n".join(
        [
            "# Rendered by nebula-agent from the control plane's DNS tunnel settings.",
            "DOMAIN = [" + ", ".join(_quote(name) for name in domains) + "]",
            # One fixed target: this server's VLESS Encryption inbound. Its
            # default, SOCKS5, would reach anywhere with the key alone.
            'PROTOCOL_TYPE = "TCP"',
            'FORWARD_IP = "127.0.0.1"',
            f"FORWARD_PORT = {settings.xray_vlessenc_port}",
            f"UDP_HOST = {_quote(host)}",
            f"UDP_PORT = {port}",
            # AES-256-GCM.
            "DATA_ENCRYPTION_METHOD = 5",
            f"ENCRYPTION_KEY_FILE = {_quote(str(key_file))}",
            'LOG_LEVEL = "WARN"',
            "",
        ]
    )


def render_soar_env(settings: Settings, domains: list[str]) -> str:
    # Soar serves one zone: the first name.
    return "\n".join(
        [
            "# Rendered by nebula-agent from the control plane's DNS tunnel settings.",
            f"SOAR_ZONE={domains[0]}",
            f"SOAR_LISTEN={settings.soar_listen}",
            f"SOAR_TARGET=127.0.0.1:{settings.xray_vlessenc_port}",
            "",
        ]
    )


def render_router_config(settings: Settings, routes: dict[str, list[str]]) -> str:
    """CottenRouter's config: each engine's names to its loopback port.
    StormDNS and Soar answer UDP only; CottenDNS also TCP. Other names are
    dropped, so the server is never an open resolver."""

    backends = {
        "cottendns": (settings.cottendns_listen, settings.cottendns_listen),
        "stormdns": (settings.stormdns_listen, "disabled"),
        "soar": (settings.soar_listen, "disabled"),
    }
    return (
        json.dumps(
            {
                "listen_udp": settings.dns_router_listen,
                "listen_tcp": settings.dns_router_listen,
                "admin_listen": "",
                "query_timeout_ms": 10000,
                "max_packet_size": 16384,
                "max_tcp_message_size": 16384,
                "unmatched_action": "drop",
                "allow_remote_backends": False,
                "routes": [
                    {
                        "name": engine,
                        "domains": names,
                        "backend": backends[engine][0],
                        "tcp_backend": backends[engine][1],
                    }
                    for engine, names in routes.items()
                    if names
                ],
            },
            indent=2,
        )
        + "\n"
    )


async def _apply(unit: str, files: dict[Path, str]) -> bool:
    """Write these files (all, or none when `files` is empty: remove them) and
    restart or stop the unit when anything changed."""

    changed = False
    for path, rendered in files.items():
        changed |= await asyncio.to_thread(_write_if_changed, path, rendered)
    if changed:
        await _systemctl("restart", unit)
    return changed


async def _remove_all(unit: str, paths: list[Path]) -> bool:
    removed = False
    for path in paths:
        removed |= await asyncio.to_thread(_remove, path)
    if removed:
        await _systemctl("stop", unit)
    return removed


async def apply_stormdns(settings: Settings, domains: list[str], key: str) -> bool:
    config = Path(str(settings.stormdns_config_file))
    key_file = config.with_name("key")
    if not domains:
        return await _remove_all(STORMDNS_UNIT, [config, key_file])
    return await _apply(
        STORMDNS_UNIT,
        {key_file: key + "\n", config: render_stormdns_config(settings, domains)},
    )


async def apply_soar(settings: Settings, domains: list[str], key: str) -> bool:
    env = Path(str(settings.soar_env_file))
    key_file = env.with_name("key")
    if not domains:
        return await _remove_all(SOAR_UNIT, [env, key_file])
    return await _apply(SOAR_UNIT, {key_file: key + "\n", env: render_soar_env(settings, domains)})


async def apply_router(settings: Settings, routes: dict[str, list[str]]) -> bool:
    config = Path(str(settings.dns_router_config_file))
    if not settings.dns_router_listen or not any(routes.values()):
        return await _remove_all(ROUTER_UNIT, [config])
    return await _apply(ROUTER_UNIT, {config: render_router_config(settings, routes)})
