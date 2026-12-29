"""Builds the website: every page is a body plus one shared layout.

    python site/build.py           # write the pages
    python site/build.py --check   # fail if a page is out of date

Bodies are in site/content/<name>.html, translations in site/content/<language>/.
A translated page needs its entry in PAGES and its words in TEXT. The privacy policy and terms are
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
    def __init__(self, path: str, title: str, description: str, source: str, *, nav: str = "", index: bool = True,
                 lang: str = "en"):
        self.path = path  # URL path under the site, "" for the home page
        self.title = title
        self.description = description
        self.source = source  # content/<name>.html or a docs/*.md file
        self.nav = nav  # the menu entry this page belongs to
        self.index = index
        self.lang = lang

    @property
    def key(self) -> str:
        """The page this is, whatever its language: its English path."""
        return self.path if self.lang == "en" else self.path.removeprefix(f"{self.lang}/")


PAGES = [
    Page("", "Nebula VPN – open-source VPN for censored networks",
         "Open-source, self-hosted VPN for filtered networks. Apps for Android, Windows and Linux "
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
         "Answers about Nebula VPN: what it costs, does it work on filtered networks, iPhone support, logs, "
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
    Page("fa/", "دانلود نبولا وی‌پی‌ان (Nebula VPN)، وی‌پی‌ان متن‌باز",
         "نبولا وی‌پی‌ان (Nebula VPN) یک وی‌پی‌ان متن‌بازه و روی اندروید، ویندوز و لینوکس کار می‌کنه. VLESS REALITY، XHTTP، "
         "Hysteria2، WireGuard و تونل DNS داره.",
         "content/fa/home.html", lang="fa"),
    Page("fa/install/", "دانلود و نصب نبولا وی‌پی‌ان (Nebula VPN)",
         "چطور نبولا وی‌پی‌ان (Nebula VPN) رو روی اندروید، ویندوز و لینوکس دانلود و نصب کنید.",
         "content/fa/install.html", nav="install/", lang="fa"),
    Page("ru/", "Скачать Nebula VPN, VPN с открытым кодом",
         "Nebula VPN: VPN с открытым кодом для Android, Windows и Linux. VLESS REALITY, XHTTP, Hysteria2, WireGuard и DNS-туннель.",
         "content/ru/home.html", lang="ru"),
    Page("ru/install/", "Скачать и установить Nebula VPN на Android, Windows, Linux",
         "Как скачать и установить Nebula VPN на Android, Windows и Linux и проверить, что файл настоящий.",
         "content/ru/install.html", nav="install/", lang="ru"),
    Page("zh/", "Nebula VPN 下载：开源 VPN",
         "Nebula VPN 是开源 VPN，支持 Android、Windows 和 Linux，提供 VLESS REALITY、XHTTP、Hysteria2、WireGuard 和 DNS 隧道。",
         "content/zh/home.html", lang="zh"),
    Page("zh/install/", "下载并安装 Nebula VPN（Android、Windows、Linux）",
         "如何在 Android、Windows 和 Linux 上下载并安装 Nebula VPN，以及怎么检查下载的文件。",
         "content/zh/install.html", nav="install/", lang="zh"),
    Page("ar/", "تنزيل Nebula VPN، تطبيق VPN مفتوح المصدر",
         "تطبيق Nebula VPN مفتوح المصدر ويعمل على أندرويد وويندوز ولينكس، مع VLESS REALITY وXHTTP وHysteria2 وWireGuard ونفق DNS.",
         "content/ar/home.html", lang="ar"),
    Page("ar/install/", "تنزيل Nebula VPN وتثبيته على أندرويد وويندوز ولينكس",
         "كيف تنزّل Nebula VPN وتثبّته على أندرويد وويندوز ولينكس، وكيف تتأكد من الملف.",
         "content/ar/install.html", nav="install/", lang="ar"),
    Page("404.html", "Page not found", "This page does not exist on the Nebula VPN website.",
         "content/404.html", index=False),
]

MENU = ["install/", "server/", "protocols/", "faq/", "help/"]

# The words around a page's body.
TEXT = {
    "en": {
        "name": "English", "install/": "Install", "server/": "Server", "protocols/": "Protocols", "faq/": "FAQ",
        "help/": "Help", "skip": "Skip to content", "main": "Main", "download": "Download",
        "about": "An open-source VPN for filtered networks.", "use": "Use it",
        "run": "Run a server", "project": "Project", "source": "Source code", "releases": "Releases",
        "changelog": "Changelog", "security": "Security", "legal": "Legal", "privacy": "Privacy policy",
        "terms": "Terms of use", "license": "License (GPL-3.0)", "language": "Language",
    },
    "fa": {
        "name": "فارسی", "install/": "نصب", "server/": "سرور", "protocols/": "پروتکل‌ها", "faq/": "سؤال‌ها",
        "help/": "راهنما", "skip": "رفتن به متن", "main": "اصلی", "download": "دانلود",
        "about": "وی‌پی‌ان متن‌باز برای اینترنت فیلترشده.", "use": "استفاده",
        "run": "ساخت سرور", "project": "پروژه", "source": "کد منبع", "releases": "نسخه‌ها",
        "changelog": "تغییرات", "security": "امنیت", "legal": "حقوقی", "privacy": "حریم خصوصی",
        "terms": "شرایط استفاده", "license": "مجوز (GPL-3.0)", "language": "زبان",
    },
    "ru": {
        "name": "Русский", "install/": "Установка", "server/": "Сервер", "protocols/": "Протоколы",
        "faq/": "Вопросы", "help/": "Помощь", "skip": "К содержанию", "main": "Главное меню",
        "download": "Скачать", "about": "VPN с открытым кодом для сетей с блокировками.", "use": "Приложение", "run": "Свой сервер",
        "project": "Проект", "source": "Исходный код", "releases": "Выпуски", "changelog": "Изменения",
        "security": "Безопасность", "legal": "Документы", "privacy": "Конфиденциальность", "terms": "Условия использования",
        "license": "Лицензия (GPL-3.0)", "language": "Язык",
    },
    "zh": {
        "name": "中文", "install/": "安装", "server/": "服务器", "protocols/": "协议",
        "faq/": "常见问题", "help/": "帮助", "skip": "跳到正文", "main": "主菜单",
        "download": "下载", "about": "用于受限网络的开源 VPN。", "use": "使用", "run": "搭建服务器",
        "project": "项目", "source": "源代码", "releases": "版本", "changelog": "更新日志",
        "security": "安全", "legal": "法律", "privacy": "隐私政策", "terms": "使用条款",
        "license": "许可证（GPL-3.0）", "language": "语言",
    },
    "ar": {
        "name": "العربية", "install/": "التثبيت", "server/": "الخادم", "protocols/": "البروتوكولات",
        "faq/": "الأسئلة", "help/": "المساعدة", "skip": "انتقل إلى المحتوى", "main": "القائمة الرئيسية",
        "download": "تنزيل", "about": "تطبيق VPN مفتوح المصدر للشبكات المحجوبة.", "use": "الاستخدام", "run": "أنشئ خادمك",
        "project": "المشروع", "source": "الشيفرة المصدرية", "releases": "الإصدارات", "changelog": "التغييرات",
        "security": "الأمان", "legal": "قانوني", "privacy": "سياسة الخصوصية", "terms": "شروط الاستخدام",
        "license": "الرخصة (GPL-3.0)", "language": "اللغة",
    },
}
RTL = {"fa", "ar"}


def same_page(page: Page) -> list[Page]:
    """This page in every language it is in, English first."""
    return [p for p in PAGES if p.key == page.key and p.index]


def link(key: str, lang: str) -> str:
    """Attributes of a link to a page, in the language when it is translated."""
    if any(p.lang == lang and p.key == key for p in PAGES):
        return f'href="{BASE}{"" if lang == "en" else lang + "/"}{key}"'
    return f'href="{BASE}{key}" hreflang="en"'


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
    if page.key == "":
        return [{
            "@context": "https://schema.org",
            "@type": "SoftwareApplication",
            "name": "Nebula VPN",
            "applicationCategory": "SecurityApplication",
            "operatingSystem": "Android, Windows, Linux",
            "offers": {"@type": "Offer", "price": "0", "priceCurrency": "USD"},
            "license": f"{REPO}/blob/main/LICENSE",
            "url": SITE + page.path,
            "inLanguage": page.lang,
            "downloadUrl": RELEASES,
            "codeRepository": REPO,
            "image": f"{SITE}og.png",
            "screenshot": f"{SITE}img/connect.webp",
            "description": page.description,
        }]
    if not page.index:
        return []
    items = [{"@type": "ListItem", "position": 1, "name": "Nebula VPN",
              "item": SITE if page.lang == "en" else f"{SITE}{page.lang}/"},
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
    if page.key in ("", "404.html"):
        return page.title, text
    return page.title, f'<article class="doc">\n{text}\n</article>'


def layout(page: Page) -> str:
    heading, body = body_of(page)
    full_title = page.title if "Nebula VPN" in page.title else f"{page.title} – Nebula VPN"
    url = SITE + page.path
    t = TEXT[page.lang]
    menu = "".join(
        f'<a {link(path, page.lang)}{" aria-current=\"page\"" if page.nav == path else ""}>{t[path]}</a>'
        for path in MENU
    )
    versions = same_page(page)
    alternates = "" if len(versions) < 2 else "".join(
        f'\n<link rel="alternate" hreflang="{lang}" href="{SITE}{path}">'
        for lang, path in [(p.lang, p.path) for p in versions] + [("x-default", page.key)]
    )
    # Every page leads to the other languages, at least to their home page.
    languages = "".join(
        f'<a href="{BASE}{next((p.path for p in versions if p.lang == lang), "" if lang == "en" else lang + "/")}" '
        f'lang="{lang}" hreflang="{lang}">{TEXT[lang]["name"]}</a>'
        for lang in TEXT if lang != page.lang
    )
    direction = ' dir="rtl"' if page.lang in RTL else ""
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
<html lang="{page.lang}"{direction}>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{html.escape(full_title)}</title>
<meta name="description" content="{html.escape(page.description)}">{canonical}{alternates}{robots}{verify}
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
<a class="skip" href="#main">{t["skip"]}</a>
<header class="top">
  <nav class="bar" aria-label="{t["main"]}">
    <a class="brand" {link("", page.lang)}><img src="{BASE}favicon.png" alt="" width="28" height="28">Nebula VPN</a>
    <div class="menu">{menu}<a href="{REPO}">GitHub</a></div>
    <a class="button small primary" href="{RELEASES}">{t["download"]}</a>
  </nav>
</header>
<main id="main">
{body}
</main>
<footer class="foot">
  <div class="cols">
    <div><b>Nebula VPN</b><p>{t["about"]}</p></div>
    <div><b>{t["use"]}</b><a {link("install/", page.lang)}>{t["install/"]}</a><a {link("server/", page.lang)}>{t["run"]}</a><a {link("protocols/", page.lang)}>{t["protocols/"]}</a><a {link("faq/", page.lang)}>{t["faq/"]}</a><a {link("help/", page.lang)}>{t["help/"]}</a></div>
    <div><b>{t["project"]}</b><a href="{REPO}">{t["source"]}</a><a href="{REPO}/releases">{t["releases"]}</a><a href="{REPO}/blob/main/CHANGELOG.md">{t["changelog"]}</a><a href="{REPO}/blob/main/SECURITY.md">{t["security"]}</a></div>
    <div><b>{t["legal"]}</b><a {link("privacy.html", page.lang)}>{t["privacy"]}</a><a {link("terms.html", page.lang)}>{t["terms"]}</a><a href="{REPO}/blob/main/LICENSE">{t["license"]}</a></div>
    <div><b>{t["language"]}</b>{languages}</div>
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
