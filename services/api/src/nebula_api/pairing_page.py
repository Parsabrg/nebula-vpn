"""The page a tapped pairing link opens: one button that opens the app.

The link's values sit in its fragment, which browsers never send, so this
page is the same for everybody and the script reads them in the browser.
Without a whole link it says what a missing page says: somebody who only
tries the address is shown nothing about the server behind it.
"""
# ruff: noqa: RUF001 -- the words are in ten languages; their letters are meant.

import base64
import hashlib
import json
from functools import lru_cache
from html import escape

from nebula_api import pairing_account as account

# open, copy, copied, get the app, hint
_WORDS: dict[str, tuple[str, str, str, str, str]] = {
    "en": (
        "Open in Nebula VPN",
        "Copy link",
        "Copied",
        "Get the app",
        "Nothing happened? Install the app and tap the button again, "
        "or copy the link and paste it in the app.",
    ),
    "ar": (
        "افتح في Nebula VPN",
        "نسخ الرابط",
        "تم النسخ",
        "احصل على التطبيق",
        "لم يحدث شيء؟ ثبّت التطبيق واضغط الزر مرة أخرى، أو انسخ الرابط والصقه في التطبيق.",
    ),
    "de": (
        "In Nebula VPN öffnen",
        "Link kopieren",
        "Kopiert",
        "App herunterladen",
        "Nichts passiert? Installiere die App und tippe noch einmal auf die Schaltfläche, "
        "oder kopiere den Link und füge ihn in der App ein.",
    ),
    "es": (
        "Abrir en Nebula VPN",
        "Copiar enlace",
        "Copiado",
        "Obtener la app",
        "¿No pasó nada? Instala la app y toca el botón otra vez, "
        "o copia el enlace y pégalo en la app.",
    ),
    "fa": (
        "باز کردن در Nebula VPN",
        "کپی لینک",
        "کپی شد",
        "دریافت برنامه",
        "اتفاقی نیفتاد؟ برنامه را نصب کنید و دوباره دکمه را بزنید، "
        "یا لینک را کپی کنید و در برنامه بچسبانید.",
    ),
    "fr": (
        "Ouvrir dans Nebula VPN",
        "Copier le lien",
        "Copié",
        "Obtenir l'application",
        "Rien ne s'est passé ? Installez l'application et touchez à nouveau le bouton, "
        "ou copiez le lien et collez-le dans l'application.",
    ),
    "nl": (
        "Openen in Nebula VPN",
        "Link kopiëren",
        "Gekopieerd",
        "App downloaden",
        "Gebeurt er niets? Installeer de app en tik opnieuw op de knop, "
        "of kopieer de link en plak die in de app.",
    ),
    "ru": (
        "Открыть в Nebula VPN",
        "Скопировать ссылку",
        "Скопировано",
        "Скачать приложение",
        "Ничего не произошло? Установите приложение и нажмите кнопку ещё раз "
        "или скопируйте ссылку и вставьте её в приложение.",
    ),
    "tr": (
        "Nebula VPN'de aç",
        "Bağlantıyı kopyala",
        "Kopyalandı",
        "Uygulamayı indir",
        "Bir şey olmadı mı? Uygulamayı yükleyip düğmeye yeniden dokunun "
        "veya bağlantıyı kopyalayıp uygulamaya yapıştırın.",
    ),
    "zh": (
        "在 Nebula VPN 中打开",
        "复制链接",
        "已复制",
        "获取应用",
        "没有反应？请安装应用后再次点按按钮，或复制链接并粘贴到应用中。",
    ),
}

_STYLE = """
:root{color-scheme:light dark}
body{margin:0;min-height:100vh;display:grid;place-items:center;
font:1rem/1.5 system-ui,sans-serif;background:Canvas;color:CanvasText}
main{box-sizing:border-box;width:100%;max-width:24rem;padding:1.5rem;text-align:center}
[hidden]{display:none}
a,button{display:block;box-sizing:border-box;width:100%;min-height:3rem;margin:.75rem 0;
padding:.7rem 1rem;border:1px solid #6d5bd0;border-radius:.75rem;background:none;
color:inherit;font:inherit;text-decoration:none;cursor:pointer}
#open{background:#5b49c0;color:#fff;font-weight:600}
:focus-visible{outline:3px solid #9b8cf0;outline-offset:2px}
#server{overflow-wrap:anywhere;font-weight:600}
"""

# Only a link with a deployment in it is acted on, and only its known values
# are passed on. textContent throughout: nothing from the address is markup.
_SCRIPT = r"""
(function(){
var W=__WORDS__,p=new URLSearchParams(location.hash.slice(1)),
d=p.get('d')||'',v=p.get('v')||'1',ca=p.get('ca')||'',
$=function(i){return document.getElementById(i)};
if(!/^[0-9a-f-]{36}$/i.test(d)||!/^\d{1,3}$/.test(v)||(ca&&!/^[0-9a-f]{64}$/i.test(ca)))return;
var l=(navigator.languages||[navigator.language||'en']).map(function(x){
return x.slice(0,2).toLowerCase()}).filter(function(x){return W[x]})[0]||'en',w=W[l];
document.documentElement.lang=l;
document.documentElement.dir=l==='fa'||l==='ar'?'rtl':'ltr';
document.title='Nebula VPN';
$('server').textContent=location.host;
$('open').textContent=w[0];$('copy').textContent=w[1];$('hint').textContent=w[4];
if($('get'))$('get').textContent=w[3];
$('open').href='nebula://pair?u='+encodeURIComponent(location.origin)+'&d='+d+'&v='+v+(ca?'&ca='+ca:'');
$('copy').onclick=function(){navigator.clipboard.writeText(location.href).then(function(){
$('copy').textContent=w[2]})};
__ACCOUNT_SCRIPT__
$('missing').hidden=true;$('pair').hidden=false;
})();
"""


@lru_cache(maxsize=4)
def pairing_page(releases_repository: str | None) -> tuple[str, str]:
    """The page and the Content-Security-Policy that lets only it run."""

    words = json.dumps(_WORDS, ensure_ascii=False, separators=(",", ":"))
    more = json.dumps(account.WORDS, ensure_ascii=False, separators=(",", ":"))
    script = _SCRIPT.replace("__WORDS__", words).replace(
        "__ACCOUNT_SCRIPT__", account.SCRIPT.replace("__ACCOUNT__", more)
    )
    style = _STYLE + account.STYLE
    get_app = (
        f'<a id="get" href="https://github.com/{escape(releases_repository, quote=True)}'
        '/releases/latest"></a>'
        if releases_repository
        else ""
    )
    page = (
        '<!doctype html><html lang="en"><head><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width,initial-scale=1">'
        '<meta name="robots" content="noindex"><title>404 Not Found</title>'
        f"<style>{style}</style></head><body><main>"
        '<h1 id="missing">404 Not Found</h1>'
        '<div id="pair" hidden><p id="server" dir="ltr"></p><a id="open" href="#"></a>'
        f'<button id="copy" type="button"></button>{get_app}<p id="hint"></p>{account.HTML}</div>'
        f"</main><script>{script}</script></body></html>"
    )

    def digest(text: str) -> str:
        return base64.b64encode(hashlib.sha256(text.encode()).digest()).decode()

    policy = (
        f"default-src 'none'; script-src 'sha256-{digest(script)}'; "
        f"style-src 'sha256-{digest(style)}'; connect-src 'self'; img-src data:; "
        "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    )
    return page, policy
