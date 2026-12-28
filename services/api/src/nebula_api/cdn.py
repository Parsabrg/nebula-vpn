"""The Cloudflare route, for when the server's own address is blocked.

A client that cannot reach the server directly reaches the API through a
CDN name instead: Cloudflare-proxied names (`NEBULA_CDN_HOST`, which get
Cloudflare's ECH) and any other CDN's (`NEBULA_OTHER_CDN_HOSTS`, which get
nothing Cloudflare-specific). A network that throttles one provider's names
often leaves another's alone, and the tunnel is pointed back through
whichever one the client arrived by. All of them are set on the panel's CDN
page (cdn_choices.py), compose.env giving the defaults; nothing about any one
deployment is built in.

A tunnel through Cloudflare is handed `NEBULA_CDN_ECH` too: from Iran, on
home lines and Hamrah-e-Avval mobile data, WebSocket, XHTTP and gRPC
through Cloudflare carried nothing over HTTPS without Encrypted Client Hello
and everything with it. The value is Xray's `echConfigList`, a setting rather
than code so the resolver it is fetched through can change without a release. Arriving that way is
itself the evidence that the direct route does not work for this client, so
the tunnel endpoints it is handed go through Cloudflare too.

The server's own address goes along with them (`XrayClientResponse.direct`).
Which of the two a network lets through differs from network to network and
changes over time, so the app tries one first, falls back to the other, and
remembers per network which one carried traffic. The direct one comes first
unless the administrator says otherwise (`NEBULA_ROUTE_ORDER`, or the panel).

WebSocket, XHTTP and gRPC cross it. Hysteria2 is QUIC over UDP and raw
TCP+TLS is not HTTP at all, so neither can.

gRPC was briefly withdrawn. Routed Cloudflare -> nginx -> xray it carried
5.3 KB up and 0 B down while the app showed "Protected". The same xray gRPC
shape, reached by Cloudflare *directly*, carried traffic end to end. So
gRPC now skips nginx: a second Cloudflare Origin Rule sends the CDN
hostname's /grpc/ paths straight to the inbound's own port (8447), whose
certificate covers the CDN name. See
infrastructure/nginx/README.md, "The Cloudflare backup route".

On the server, the CDN hostname's /ws and /xhttp go through nginx and /grpc/
goes straight to xray, in every case to the same inbounds the direct route
uses, so credentials, paths and service names are unchanged; only the host,
port and TLS name differ.
"""

from typing import NamedTuple

from fastapi import Request

from nebula_api.settings import Settings

CDN_TRANSPORTS = frozenset({"websocket", "grpc", "xhttp"})
CDN_PORT = 443


class CdnRoute(NamedTuple):
    host: str
    transports: frozenset[str]
    # Xray's echConfigList for a tunnel through this route, or None.
    ech: str | None = None
    # Whether the app tries the server's own address before this route.
    direct_first: bool = True

    def tunnel(self, transport: str | None) -> tuple[str, str | None] | None:
        """Where a tunnel of [transport] goes on this route: (host, ECH), or
        None for the direct address."""

        return (self.host, self.ech) if transport in self.transports else None


def cdn_route_for(request: Request) -> CdnRoute | None:
    """The CDN name this request arrived through; the first one for a direct
    arrival when one is configured; else None.

    A CDN keeps its own name in `Host`, or sends this server's name there and
    its own in `X-Forwarded-Host`, so both are read. Believing a forged header
    costs nothing: only configured names match, and all the sender gets is a
    tunnel pointed at one of them.
    """

    settings: Settings = request.app.state.settings
    ordered = settings.cdn_names()
    if not ordered:
        return None

    def through(name: str) -> CdnRoute:
        # Cloudflare's ECH key means nothing to another CDN.
        ech = settings.cdn_ech.strip() if name in settings.cloudflare_names() else ""
        return CdnRoute(name, CDN_TRANSPORTS, ech or None, settings.route_order == "direct")

    arrived = [
        request.headers.get("host", ""),
        *request.headers.get("x-forwarded-host", "").split(","),
    ]
    for name in (entry.rsplit(":", 1)[0].strip().lower() for entry in arrived):
        if name in ordered:
            return through(name)
    # Arriving directly proves only that the API answers there. The direct
    # address carried the API's small requests while every tunnel through it
    # stalled after its first exchange: Xray logged `api...:8448` for a
    # phone showing "Protected" over nothing, where the same credential
    # through Cloudflare loaded every page. So with a CDN
    # configured, every tunnel that can cross it is given that route, and the
    # direct one beside it for the app to try with real traffic.
    return through(ordered[0])
