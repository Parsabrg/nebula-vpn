"""Builds the website: every page is a body plus one shared layout.

    python site/build.py           # write the pages
    python site/build.py --check   # fail if a page is out of date

Bodies are in site/content/<name>.html. The privacy policy and terms are
rendered from docs/privacy.md and docs/terms.md, so the website says what
the repository and the app say. Only the markdown those two files use:
`#`/`##` headings, paragraphs, `-` lists nested by indent, tables, and bold,
code and link marks.
"""

from __future__ import annotations

import html
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SITE = "https://parsabrg.github.io/nebula-vpn/"
BASE = "/nebula-vpn/"
REPO = "https://github.com/Parsabrg/nebula-vpn"
RELEASES = f"{REPO}/releases/latest"
LINKS = {"privacy.md": "privacy.html", "terms.md": "terms.html"}


class Page:
    def __init__(self, path: str, title: str, description: str, source: str, *, nav: str = "", index: bool = True):
        self.path = path  # URL path under the site, "" for the home page
        self.title = title
        self.description = description
        self.source = source  # content/<name>.html or a docs/*.md file
        self.nav = nav  # the menu entry this page belongs to
        self.index = index


PAGES = [
    Page("", "Nebula VPN – free, open-source VPN for censored networks",
         "Free, open-source, self-hosted VPN for filtered networks. Apps for Android, Windows and Linux "
         "with VLESS REALITY, XHTTP, Hysteria2, WireGuard and a DNS tunnel.",
         "content/home.html"),
    Page("install/", "Download Nebula VPN for Android, Windows and Linux",
         "How to download and install the Nebula VPN app on Android, Windows and Linux, and check "
         "the download against the signed release.",
         "content/install.html", nav="install/"),
    Page("server/", "Run your own Nebula VPN server",
         "Set up a self-hosted Nebula VPN server on Ubuntu or Debian with one command: VLESS REALITY, "
         "XHTTP, Hysteria2, WireGuard, an admin panel and encrypted backups.",
         "content/server.html", nav="server/"),
    Page("protocols/", "VPN protocols for censored networks",
         "Which VPN protocols get through censorship and why: VLESS REALITY, XHTTP, gRPC, "
         "WebSocket, Hysteria2, Shadowsocks-2022, WireGuard and a DNS tunnel.",
         "content/protocols.html", nav="protocols/"),
    Page("faq/", "Questions about Nebula VPN",
         "Answers about Nebula VPN: is it free, does it work on filtered networks, iPhone support, logs, "
         "Free mode and running your own server.",
         "content/faq.html", nav="faq/"),
    Page("help/", "VPN connected but no internet, or not connecting",
         "What to do when a VPN is connected but there is no internet, does not connect, is slow or "
         "stops in the background: steps for Nebula VPN on Android, Windows and Linux.",
         "content/help.html", nav="help/"),
    Page("privacy.html", "Privacy policy",
         "What Nebula VPN stores, for how long, and what its apps send where.", "docs/privacy.md"),
    Page("terms.html", "Terms of use",
         "Terms for using the Nebula VPN apps and the servers they reach.", "docs/terms.md"),
    Page("404.html", "Page not found", "This page does not exist on the Nebula VPN website.",
         "content/404.html", index=False),
]

MENU = [("install/", "Install"), ("server/", "Server"), ("protocols/", "Protocols"), ("faq/", "FAQ"), ("help/", "Help")]


def inline(text: str) -> str:
    out = html.escape(text, quote=False)
    out = re.sub(r"`([^`]+)`", r"<code>\1</code>", out)
    out = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", out)

    def link(match: re.Match[str]) -> str:
        target = LINKS.get(match.group(2), match.group(2))
        return f'<a href="{html.escape(target)}">{match.group(1)}</a>'

    return re.sub(r"\[([^\]]+)\]\(([^)]+)\)", link, out)


def render(markdown: str) -> tuple[str, str]:
    lines = markdown.replace("\r\n", "\n").split("\n")
    out: list[str] = []
    title = ""
    paragraph: list[str] = []
    depth = 0  # open <ul> levels
    bullet = re.compile(r"^(\s*)- (.*)$")

    def flush() -> None:
        if paragraph:
            out.append(f"<p>{inline(' '.join(paragraph))}</p>")
            paragraph.clear()

    def close_lists(to: int = 0) -> None:
        nonlocal depth
        while depth > to:
            out.append("</li></ul>")
            depth -= 1

    i = 0
    while i < len(lines):
        line = lines[i]
        item = bullet.match(line)
        if not line.strip():
            flush()
            if not (i + 1 < len(lines) and bullet.match(lines[i + 1])):
                close_lists()
        elif line.startswith("# "):
            flush()
            close_lists()
            title = line[2:].strip()
        elif line.startswith("## "):
            flush()
            close_lists()
            out.append(f"<h2>{inline(line[3:].strip())}</h2>")
        elif line.startswith("|"):
            flush()
            close_lists()
            rows = []
            while i < len(lines) and lines[i].startswith("|"):
                cells = [c.strip() for c in lines[i].strip()[1:-1].split("|")]
                if not all(re.fullmatch(r":?-+:?", c) for c in cells):
                    rows.append(cells)
                i += 1
            i -= 1
            head = "".join(f"<th>{inline(c)}</th>" for c in rows[0])
            body = "".join(
                "<tr>" + "".join(f"<td>{inline(c)}</td>" for c in row) + "</tr>"
                for row in rows[1:]
            )
            out.append(f"<table><thead><tr>{head}</tr></thead><tbody>{body}</tbody></table>")
        elif item:
            flush()
            level = len(item.group(1)) // 2 + 1
            words = [item.group(2)]
            while (
                i + 1 < len(lines)
                and lines[i + 1].startswith(" " * (len(item.group(1)) + 2))
                and not bullet.match(lines[i + 1])
            ):
                i += 1
                words.append(lines[i].strip())
            if level > depth:
                while depth < level:
                    out.append("<ul><li>")
                    depth += 1
            else:
                close_lists(level)
                out.append("</li><li>")
            out.append(inline(" ".join(words)))
        else:
            close_lists()
            paragraph.append(line.strip())
        i += 1
    flush()
    close_lists()
    return title, "\n".join(out)


def structured_data(page: Page, heading: str) -> list[dict[str, object]]:
    if page.path == "":
        return [{
            "@context": "https://schema.org",
            "@type": "SoftwareApplication",
            "name": "Nebula VPN",
            "applicationCategory": "SecurityApplication",
            "operatingSystem": "Android, Windows, Linux",
            "offers": {"@type": "Offer", "price": "0", "priceCurrency": "USD"},
            "license": f"{REPO}/blob/main/LICENSE",
            "url": SITE,
            "downloadUrl": RELEASES,
            "codeRepository": REPO,
            "image": f"{SITE}og.png",
            "screenshot": f"{SITE}img/connect.webp",
            "description": page.description,
        }]
    if not page.index:
        return []
    items = [{"@type": "ListItem", "position": 1, "name": "Nebula VPN", "item": SITE},
             {"@type": "ListItem", "position": 2, "name": heading, "item": SITE + page.path}]
    data: list[dict[str, object]] = [
        {"@context": "https://schema.org", "@type": "BreadcrumbList", "itemListElement": items}
    ]
    extra = ROOT / "site" / page.source.replace(".html", ".ld.json")
    if page.source.startswith("content/") and extra.exists():
        data.append(json.loads(extra.read_text(encoding="utf-8")))
    return data


def body_of(page: Page) -> tuple[str, str]:
    """The page's heading and its HTML body."""
    text = (ROOT / ("site/" + page.source if page.source.startswith("content/") else page.source)).read_text(
        encoding="utf-8"
    )
    if page.source.endswith(".md"):
        heading, body = render(text)
        assert heading == page.title, (page.source, heading)
        source = f'<p class="source">Also in the repository: <a href="{REPO}/blob/main/{page.source}">{page.source}</a>.</p>'
        return heading, f'<article class="doc">\n<h1>{html.escape(heading)}</h1>\n{body}\n{source}\n</article>'
    text = text.replace("\r\n", "\n").rstrip("\n")
    if page.path in ("", "404.html"):
        return page.title, text
    return page.title, f'<article class="doc">\n{text}\n</article>'


def layout(page: Page) -> str:
    heading, body = body_of(page)
    full_title = page.title if "Nebula VPN" in page.title else f"{page.title} – Nebula VPN"
    url = SITE + page.path
    menu = "".join(
        f'<a href="{BASE}{path}"{" aria-current=\"page\"" if page.nav == path else ""}>{label}</a>'
        for path, label in MENU
    )
    ld = "".join(
        f'\n<script type="application/ld+json">{json.dumps(d, ensure_ascii=False, separators=(",", ":"))}</script>'
        for d in structured_data(page, heading)
    )
    robots = "" if page.index else '\n<meta name="robots" content="noindex">'
    canonical = f'\n<link rel="canonical" href="{url}">' if page.index else ""
    verify = (
        '\n<meta name="google-site-verification" content="q9O2IGXPfmHMiGnCKN3QvY1-Nh2_bhHjhr3msBdaQSc">'
        if page.path == "" else ""
    )
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{html.escape(full_title)}</title>
<meta name="description" content="{html.escape(page.description)}">{canonical}{robots}{verify}
<meta name="theme-color" content="#050508">
<link rel="icon" type="image/png" href="{BASE}favicon.png">
<link rel="preload" href="{BASE}fonts/Geist-Regular.woff2" as="font" type="font/woff2" crossorigin>
<link rel="stylesheet" href="{BASE}style.css">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Nebula VPN">
<meta property="og:title" content="{html.escape(full_title)}">
<meta property="og:description" content="{html.escape(page.description)}">
<meta property="og:url" content="{url}">
<meta property="og:image" content="{SITE}og.png">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta property="og:image:alt" content="Nebula VPN app on a phone, connected">
<meta name="twitter:card" content="summary_large_image">{ld}
</head>
<body>
<a class="skip" href="#main">Skip to content</a>
<header class="top">
  <nav class="bar" aria-label="Main">
    <a class="brand" href="{BASE}"><img src="{BASE}favicon.png" alt="" width="28" height="28">Nebula VPN</a>
    <div class="menu">{menu}<a href="{REPO}">GitHub</a></div>
    <a class="button small primary" href="{RELEASES}">Download</a>
  </nav>
</header>
<main id="main">
{body}
</main>
<footer class="foot">
  <div class="cols">
    <div><b>Nebula VPN</b><p>A free, open-source VPN for networks that filter and throttle.</p></div>
    <div><b>Use it</b><a href="{BASE}install/">Install</a><a href="{BASE}server/">Run a server</a><a href="{BASE}protocols/">Protocols</a><a href="{BASE}faq/">FAQ</a><a href="{BASE}help/">Help</a></div>
    <div><b>Project</b><a href="{REPO}">Source code</a><a href="{REPO}/releases">Releases</a><a href="{REPO}/blob/main/CHANGELOG.md">Changelog</a><a href="{REPO}/blob/main/SECURITY.md">Security</a></div>
    <div><b>Legal</b><a href="{BASE}privacy.html">Privacy policy</a><a href="{BASE}terms.html">Terms of use</a><a href="{REPO}/blob/main/LICENSE">License (GPL-3.0)</a></div>
  </div>
</footer>
</body>
</html>
"""


def sitemap() -> str:
    urls = "".join(f"  <url><loc>{SITE}{p.path}</loc></url>\n" for p in PAGES if p.index)
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
        f"{urls}</urlset>\n"
    )


def outputs() -> dict[Path, str]:
    out: dict[Path, str] = {}
    for page in PAGES:
        name = page.path + "index.html" if page.path == "" or page.path.endswith("/") else page.path
        out[ROOT / "site" / name] = layout(page)
    out[ROOT / "site" / "sitemap.xml"] = sitemap()
    return out


def main() -> int:
    stale = []
    for target, text in outputs().items():
        if "--check" in sys.argv:
            # Line endings aside: a Windows checkout writes CRLF.
            if not target.exists() or target.read_text(encoding="utf-8").replace("\r\n", "\n") != text:
                stale.append(str(target.relative_to(ROOT)))
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text, encoding="utf-8", newline="\n")
    if stale:
        print(f"Out of date: {', '.join(stale)}. Run python site/build.py", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
