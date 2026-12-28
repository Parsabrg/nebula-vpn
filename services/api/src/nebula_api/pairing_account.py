"""The pairing page's second half: an account without the app.

For somebody whose devices have no Nebula app (an iPhone, an iPad, a Mac):
ask for an account, activate it, recover the password, and make the link
other apps read. It only calls the API's own public endpoints and keeps
nothing in the browser.
"""
# ruff: noqa: RUF001 -- the words are in ten languages; their letters are meant.

_KEYS = (
    "title",
    "intro",
    "ask",
    "email",
    "send",
    "sent",
    "have",
    "code",
    "newpw",
    "activate",
    "activated",
    "link",
    "who",
    "pw",
    "warn",
    "make",
    "made",
    "forgot",
    "mailed",
    "rcode",
    "save",
    "saved",
    "bad",
    "closed",
    "limit",
    "expired",
    "many",
    "net",
    "ownca",
)
_TEXT: dict[str, tuple[str, ...]] = {
    "en": (
        "No app for this device?",
        "On an iPhone, iPad or Mac, use your account in another app: "
        "Streisand, V2Box, Hiddify or FoXray.",
        "Ask for an account",
        "Email",
        "Send",
        "Request sent. Once it is approved you get an activation code. Then open this page again.",
        "I have an activation code",
        "Activation code",
        "New password (at least 12 characters)",
        "Activate",
        "Your account is ready. Now make your link.",
        "Get my link",
        "Email or username",
        "Password",
        "A new link stops the one you had before.",
        "Make link",
        "Add this link as a subscription in the other app. "
        "Keep it private: anyone with it can use your account.",
        "Forgot password?",
        "If this account exists, a reset code is on its way.",
        "Reset code",
        "Save password",
        "Password changed. Your old link has stopped: make a new one.",
        "That did not work. Check what you entered.",
        "This server is not taking new requests. Ask the person who runs it for an account.",
        "Your account has no room for another device. Sign out of one first.",
        "This account has expired. Ask the person who runs the server.",
        "Too many tries. Wait a few minutes.",
        "No answer from the server. Try again.",
        "This server has a certificate of its own, which browsers and other apps do not trust. "
        "Use the Nebula app on Android, Windows or Linux.",
    ),
    "ar": (
        "لا يوجد تطبيق لهذا الجهاز؟",
        "على iPhone أو iPad أو Mac، استخدم حسابك في تطبيق آخر: "
        "Streisand أو V2Box أو Hiddify أو FoXray.",
        "طلب حساب",
        "البريد الإلكتروني",
        "إرسال",
        "تم إرسال الطلب. بعد الموافقة عليه تحصل على رمز تفعيل. عندها افتح هذه الصفحة مجددًا.",
        "لديّ رمز تفعيل",
        "رمز التفعيل",
        "كلمة مرور جديدة (12 حرفًا على الأقل)",
        "تفعيل",
        "حسابك جاهز. أنشئ رابطك الآن.",
        "الحصول على رابطي",
        "البريد الإلكتروني أو اسم المستخدم",
        "كلمة المرور",
        "الرابط الجديد يوقف الرابط السابق.",
        "إنشاء الرابط",
        "أضف هذا الرابط كاشتراك في التطبيق الآخر. احتفظ به لنفسك: من يملكه يستطيع استخدام حسابك.",
        "نسيت كلمة المرور؟",
        "إذا كان هذا الحساب موجودًا فسيصلك رمز إعادة التعيين.",
        "رمز إعادة التعيين",
        "حفظ كلمة المرور",
        "تم تغيير كلمة المرور. توقف رابطك القديم: أنشئ رابطًا جديدًا.",
        "لم ينجح ذلك. تحقق مما أدخلته.",
        "هذا الخادم لا يقبل طلبات جديدة. اطلب حسابًا من الشخص الذي يديره.",
        "لا مكان لجهاز آخر في حسابك. سجّل الخروج من جهاز أولًا.",
        "انتهت صلاحية هذا الحساب. اسأل الشخص الذي يدير الخادم.",
        "محاولات كثيرة. انتظر بضع دقائق.",
        "لا رد من الخادم. حاول مرة أخرى.",
        "لهذا الخادم شهادة خاصة به لا تثق بها المتصفحات والتطبيقات الأخرى. "
        "استخدم تطبيق Nebula على Android أو Windows أو Linux.",
    ),
    "de": (
        "Keine App für dieses Gerät?",
        "Auf iPhone, iPad oder Mac nutzt du dein Konto in einer anderen App: "
        "Streisand, V2Box, Hiddify oder FoXray.",
        "Konto anfragen",
        "E-Mail",
        "Senden",
        "Anfrage gesendet. Nach der Freigabe bekommst du einen Aktivierungscode. "
        "Öffne dann diese Seite noch einmal.",
        "Ich habe einen Aktivierungscode",
        "Aktivierungscode",
        "Neues Passwort (mindestens 12 Zeichen)",
        "Aktivieren",
        "Dein Konto ist bereit. Erstelle jetzt deinen Link.",
        "Meinen Link holen",
        "E-Mail oder Benutzername",
        "Passwort",
        "Ein neuer Link beendet den bisherigen.",
        "Link erstellen",
        "Füge diesen Link in der anderen App als Abo hinzu. "
        "Halte ihn geheim: Wer ihn hat, kann dein Konto nutzen.",
        "Passwort vergessen?",
        "Falls es dieses Konto gibt, ist ein Code zum Zurücksetzen unterwegs.",
        "Code zum Zurücksetzen",
        "Passwort speichern",
        "Passwort geändert. Dein alter Link gilt nicht mehr: Erstelle einen neuen.",
        "Das hat nicht geklappt. Prüfe deine Eingaben.",
        "Dieser Server nimmt keine neuen Anfragen an. "
        "Bitte die Person, die ihn betreibt, um ein Konto.",
        "In deinem Konto ist kein Platz für ein weiteres Gerät. Melde zuerst eines ab.",
        "Dieses Konto ist abgelaufen. Frage die Person, die den Server betreibt.",
        "Zu viele Versuche. Warte ein paar Minuten.",
        "Keine Antwort vom Server. Versuche es noch einmal.",
        "Dieser Server hat ein eigenes Zertifikat, dem Browser und andere Apps nicht vertrauen. "
        "Nutze die Nebula-App auf Android, Windows oder Linux.",
    ),
    "es": (
        "¿No hay app para este dispositivo?",
        "En iPhone, iPad o Mac, usa tu cuenta en otra app: Streisand, V2Box, Hiddify o FoXray.",
        "Pedir una cuenta",
        "Correo electrónico",
        "Enviar",
        "Solicitud enviada. Cuando se apruebe recibirás un código de activación. "
        "Entonces vuelve a abrir esta página.",
        "Tengo un código de activación",
        "Código de activación",
        "Contraseña nueva (mínimo 12 caracteres)",
        "Activar",
        "Tu cuenta está lista. Ahora crea tu enlace.",
        "Obtener mi enlace",
        "Correo o nombre de usuario",
        "Contraseña",
        "Un enlace nuevo anula el anterior.",
        "Crear enlace",
        "Añade este enlace como suscripción en la otra app. "
        "No lo compartas: quien lo tenga puede usar tu cuenta.",
        "¿Olvidaste la contraseña?",
        "Si esta cuenta existe, recibirás un código para restablecerla.",
        "Código para restablecer",
        "Guardar contraseña",
        "Contraseña cambiada. Tu enlace anterior ya no funciona: crea uno nuevo.",
        "No ha funcionado. Revisa lo que has escrito.",
        "Este servidor no acepta solicitudes nuevas. Pide una cuenta a quien lo administra.",
        "Tu cuenta no admite otro dispositivo. Cierra sesión en uno primero.",
        "Esta cuenta ha caducado. Pregunta a quien administra el servidor.",
        "Demasiados intentos. Espera unos minutos.",
        "El servidor no responde. Inténtalo de nuevo.",
        "Este servidor tiene un certificado propio en el que los navegadores y otras apps "
        "no confían. Usa la app Nebula en Android, Windows o Linux.",
    ),
    "fa": (
        "برای این دستگاه برنامه‌ای نیست؟",
        "در iPhone، iPad یا Mac حسابتان را در برنامهٔ دیگری استفاده کنید: "
        "Streisand، V2Box، Hiddify یا FoXray.",
        "درخواست حساب",
        "ایمیل",
        "ارسال",
        "درخواست فرستاده شد. پس از تأیید، یک کد فعال‌سازی می‌گیرید. "
        "آن وقت دوباره این صفحه را باز کنید.",
        "کد فعال‌سازی دارم",
        "کد فعال‌سازی",
        "رمز عبور جدید (دست‌کم ۱۲ نویسه)",
        "فعال‌سازی",
        "حساب شما آماده است. حالا لینک خود را بسازید.",
        "گرفتن لینک من",
        "ایمیل یا نام کاربری",
        "رمز عبور",
        "لینک جدید، لینک قبلی را از کار می‌اندازد.",
        "ساختن لینک",
        "این لینک را در برنامهٔ دیگر به عنوان اشتراک اضافه کنید. "
        "آن را به کسی ندهید: هر کس آن را داشته باشد می‌تواند از حساب شما استفاده کند.",
        "رمز عبور را فراموش کرده‌اید؟",
        "اگر این حساب وجود داشته باشد، کد بازنشانی برایتان فرستاده می‌شود.",
        "کد بازنشانی",
        "ذخیرهٔ رمز عبور",
        "رمز عبور عوض شد. لینک قبلی دیگر کار نمی‌کند: یک لینک جدید بسازید.",
        "انجام نشد. آنچه وارد کرده‌اید را بررسی کنید.",
        "این سرور درخواست جدید نمی‌پذیرد. از کسی که آن را اداره می‌کند حساب بخواهید.",
        "حساب شما جای دستگاه دیگری ندارد. اول از یکی خارج شوید.",
        "این حساب منقضی شده است. از کسی که سرور را اداره می‌کند بپرسید.",
        "تلاش‌ها زیاد بود. چند دقیقه صبر کنید.",
        "سرور پاسخ نداد. دوباره تلاش کنید.",
        "این سرور گواهی مخصوص خودش را دارد که مرورگرها و برنامه‌های دیگر به آن اعتماد ندارند. "
        "از برنامهٔ Nebula در Android، Windows یا Linux استفاده کنید.",
    ),
    "fr": (
        "Pas d'application pour cet appareil ?",
        "Sur iPhone, iPad ou Mac, utilisez votre compte dans une autre application : "
        "Streisand, V2Box, Hiddify ou FoXray.",
        "Demander un compte",
        "E-mail",
        "Envoyer",
        "Demande envoyée. Une fois approuvée, vous recevrez un code d'activation. "
        "Rouvrez alors cette page.",
        "J'ai un code d'activation",
        "Code d'activation",
        "Nouveau mot de passe (12 caractères minimum)",
        "Activer",
        "Votre compte est prêt. Créez maintenant votre lien.",
        "Obtenir mon lien",
        "E-mail ou nom d'utilisateur",
        "Mot de passe",
        "Un nouveau lien arrête le précédent.",
        "Créer le lien",
        "Ajoutez ce lien comme abonnement dans l'autre application. "
        "Gardez-le pour vous : quiconque l'a peut utiliser votre compte.",
        "Mot de passe oublié ?",
        "Si ce compte existe, un code de réinitialisation est en route.",
        "Code de réinitialisation",
        "Enregistrer le mot de passe",
        "Mot de passe modifié. Votre ancien lien ne marche plus : créez-en un nouveau.",
        "Cela n'a pas marché. Vérifiez votre saisie.",
        "Ce serveur n'accepte pas de nouvelles demandes. "
        "Demandez un compte à la personne qui le gère.",
        "Votre compte n'a plus de place pour un appareil. Déconnectez-en un d'abord.",
        "Ce compte a expiré. Adressez-vous à la personne qui gère le serveur.",
        "Trop d'essais. Attendez quelques minutes.",
        "Le serveur ne répond pas. Réessayez.",
        "Ce serveur a son propre certificat, que les navigateurs et les autres applications "
        "n'acceptent pas. Utilisez l'application Nebula sur Android, Windows ou Linux.",
    ),
    "nl": (
        "Geen app voor dit apparaat?",
        "Op een iPhone, iPad of Mac gebruik je je account in een andere app: "
        "Streisand, V2Box, Hiddify of FoXray.",
        "Account aanvragen",
        "E-mail",
        "Versturen",
        "Aanvraag verstuurd. Na goedkeuring krijg je een activeringscode. "
        "Open deze pagina dan opnieuw.",
        "Ik heb een activeringscode",
        "Activeringscode",
        "Nieuw wachtwoord (minstens 12 tekens)",
        "Activeren",
        "Je account is klaar. Maak nu je link.",
        "Mijn link ophalen",
        "E-mail of gebruikersnaam",
        "Wachtwoord",
        "Een nieuwe link stopt de vorige.",
        "Link maken",
        "Voeg deze link als abonnement toe in de andere app. "
        "Houd hem voor jezelf: wie hem heeft, kan je account gebruiken.",
        "Wachtwoord vergeten?",
        "Als dit account bestaat, is er een herstelcode onderweg.",
        "Herstelcode",
        "Wachtwoord opslaan",
        "Wachtwoord gewijzigd. Je oude link werkt niet meer: maak een nieuwe.",
        "Dat lukte niet. Controleer wat je hebt ingevuld.",
        "Deze server neemt geen nieuwe aanvragen aan. Vraag de beheerder om een account.",
        "Je account heeft geen plaats voor nog een apparaat. Meld er eerst een af.",
        "Dit account is verlopen. Vraag het de beheerder van de server.",
        "Te veel pogingen. Wacht een paar minuten.",
        "Geen antwoord van de server. Probeer het opnieuw.",
        "Deze server heeft een eigen certificaat, dat browsers en andere apps niet vertrouwen. "
        "Gebruik de Nebula-app op Android, Windows of Linux.",
    ),
    "ru": (
        "Нет приложения для этого устройства?",
        "На iPhone, iPad или Mac используйте аккаунт в другом приложении: "
        "Streisand, V2Box, Hiddify или FoXray.",
        "Запросить аккаунт",
        "Эл. почта",
        "Отправить",
        "Запрос отправлен. После одобрения вы получите код активации. "
        "Тогда откройте эту страницу снова.",
        "У меня есть код активации",
        "Код активации",
        "Новый пароль (не менее 12 символов)",
        "Активировать",
        "Аккаунт готов. Теперь создайте ссылку.",
        "Получить мою ссылку",
        "Эл. почта или имя пользователя",
        "Пароль",
        "Новая ссылка отключает прежнюю.",
        "Создать ссылку",
        "Добавьте эту ссылку как подписку в другом приложении. "
        "Никому её не давайте: с ней любой может пользоваться вашим аккаунтом.",
        "Забыли пароль?",
        "Если такой аккаунт есть, код для сброса уже отправлен.",
        "Код для сброса",
        "Сохранить пароль",
        "Пароль изменён. Старая ссылка больше не работает: создайте новую.",
        "Не получилось. Проверьте введённые данные.",
        "Этот сервер не принимает новые запросы. Попросите аккаунт у того, кто им управляет.",
        "В аккаунте нет места для ещё одного устройства. Сначала выйдите на одном из них.",
        "Срок действия аккаунта истёк. Обратитесь к тому, кто управляет сервером.",
        "Слишком много попыток. Подождите несколько минут.",
        "Сервер не ответил. Попробуйте ещё раз.",
        "У этого сервера собственный сертификат, которому браузеры и другие приложения "
        "не доверяют. Используйте приложение Nebula на Android, Windows или Linux.",
    ),
    "tr": (
        "Bu cihaz için uygulama yok mu?",
        "iPhone, iPad veya Mac'te hesabınızı başka bir uygulamada kullanın: "
        "Streisand, V2Box, Hiddify veya FoXray.",
        "Hesap iste",
        "E-posta",
        "Gönder",
        "İstek gönderildi. Onaylanınca bir etkinleştirme kodu alırsınız. "
        "O zaman bu sayfayı yeniden açın.",
        "Etkinleştirme kodum var",
        "Etkinleştirme kodu",
        "Yeni parola (en az 12 karakter)",
        "Etkinleştir",
        "Hesabınız hazır. Şimdi bağlantınızı oluşturun.",
        "Bağlantımı al",
        "E-posta veya kullanıcı adı",
        "Parola",
        "Yeni bağlantı öncekini durdurur.",
        "Bağlantı oluştur",
        "Bu bağlantıyı diğer uygulamaya abonelik olarak ekleyin. "
        "Kimseyle paylaşmayın: ona sahip olan herkes hesabınızı kullanabilir.",
        "Parolanızı mı unuttunuz?",
        "Bu hesap varsa sıfırlama kodu yolda.",
        "Sıfırlama kodu",
        "Parolayı kaydet",
        "Parola değişti. Eski bağlantınız artık çalışmıyor: yenisini oluşturun.",
        "Olmadı. Yazdıklarınızı kontrol edin.",
        "Bu sunucu yeni istek kabul etmiyor. Yöneten kişiden hesap isteyin.",
        "Hesabınızda başka cihaza yer yok. Önce birinden çıkış yapın.",
        "Bu hesabın süresi doldu. Sunucuyu yöneten kişiye sorun.",
        "Çok fazla deneme. Birkaç dakika bekleyin.",
        "Sunucu yanıt vermedi. Yeniden deneyin.",
        "Bu sunucunun kendi sertifikası var; tarayıcılar ve diğer uygulamalar ona güvenmez. "
        "Android, Windows veya Linux'ta Nebula uygulamasını kullanın.",
    ),
    "zh": (
        "此设备没有应用？",
        "在 iPhone、iPad 或 Mac 上，可在其他应用中使用您的账户："
        "Streisand、V2Box、Hiddify 或 FoXray。",
        "申请账户",
        "电子邮箱",
        "发送",
        "申请已发送。批准后您会收到激活码，届时请再次打开此页面。",
        "我有激活码",
        "激活码",
        "新密码（至少 12 个字符）",
        "激活",
        "您的账户已就绪。现在创建您的链接。",
        "获取我的链接",
        "电子邮箱或用户名",
        "密码",
        "新链接会使之前的链接失效。",
        "创建链接",
        "请在其他应用中将此链接添加为订阅。请勿外传：任何拥有它的人都能使用您的账户。",
        "忘记密码？",
        "如果此账户存在，重置码已发出。",
        "重置码",
        "保存密码",
        "密码已更改。旧链接已失效：请创建新链接。",
        "操作未成功。请检查您输入的内容。",
        "此服务器不接受新的申请。请向管理者索取账户。",
        "您的账户无法再添加设备。请先退出一台设备。",
        "此账户已过期。请联系服务器管理者。",
        "尝试次数过多。请等待几分钟。",
        "服务器没有响应。请重试。",
        "此服务器使用自己的证书，浏览器和其他应用不信任它。"
        "请使用 Android、Windows 或 Linux 上的 Nebula 应用。",
    ),
}
WORDS = {lang: dict(zip(_KEYS, text, strict=True)) for lang, text in _TEXT.items()}


def _field(word: str, name: str, kind: str, complete: str, more: str = "") -> str:
    return (
        f'<label><span data-w="{word}"></span><input name="{name}" type="{kind}" '
        f'autocomplete="{complete}" autocapitalize="none" spellcheck="false" dir="ltr" '
        f"required{more}></label>"
    )


def _form(form: str, title: str, fields: str, button: str) -> str:
    return (
        f'<details id="{form}-part"><summary data-w="{title}"></summary><form id="{form}">'
        f'{fields}<button type="submit" data-w="{button}"></button>'
        '<p role="status"></p></form></details>'
    )


_NEW_PASSWORD = _field(
    "newpw", "new_password", "password", "new-password", ' minlength="12" maxlength="1024"'
)

HTML = (
    '<details id="account"><summary data-w="title"></summary>'
    '<p id="ownca" data-w="ownca" hidden></p><div id="forms"><p data-w="intro"></p>'
    + _form("ask", "ask", _field("email", "email", "email", "email"), "send")
    + _form(
        "activate",
        "have",
        _field("code", "token", "text", "one-time-code") + _NEW_PASSWORD,
        "activate",
    )
    + _form(
        "link",
        "link",
        _field("who", "identifier", "text", "username")
        + _field("pw", "password", "password", "current-password")
        + '<p data-w="warn"></p>',
        "make",
    )
    + '<div id="made" hidden><p data-w="made"></p><output id="url" dir="ltr"></output>'
    '<button id="copy-url" type="button"></button><img id="qr" alt="QR"></div>'
    + _form("forgot", "forgot", _field("who", "identifier", "text", "username"), "send")
    + _form(
        "reset", "rcode", _field("rcode", "token", "text", "one-time-code") + _NEW_PASSWORD, "save"
    )
    + "</div></details>"
)

STYLE = """
details{margin:.75rem 0;text-align:start}
summary{padding:.7rem 0;min-height:1.6rem;cursor:pointer;font-weight:600}
#forms details{border-top:1px solid #8886}
label{display:block;margin:.75rem 0}
input{display:block;box-sizing:border-box;width:100%;min-height:3rem;margin-top:.25rem;
padding:.6rem .8rem;border:1px solid #888;border-radius:.75rem;background:none;
color:inherit;font:inherit}
form button{background:#5b49c0;color:#fff;font-weight:600}
button:disabled{opacity:.6}
output{display:block;overflow-wrap:anywhere;font:.85rem/1.5 ui-monospace,monospace}
#qr{display:block;width:12rem;height:12rem;margin:1rem auto}
"""

# Runs inside the pairing page's script, after it found a whole link: `$` finds
# an element, `l` is the language, `ca` the link's own-certificate mark, `w`
# the page's other words. A server with a certificate of its own gets no
# forms: a password must not be typed past a browser's warning.
SCRIPT = r"""
var A=__ACCOUNT__[l],apple=/iPhone|iPad|iPod|Macintosh/.test(navigator.userAgent);
document.querySelectorAll('[data-w]').forEach(function(e){e.textContent=A[e.dataset.w]});
$('ownca').hidden=!ca;$('forms').hidden=!!ca;
if(apple){$('account').open=true;['open','get','copy','hint'].forEach(function(i){
if($(i))$(i).hidden=true})}
$('copy-url').textContent=w[1];
$('copy-url').onclick=function(){navigator.clipboard.writeText($('url').textContent)
.then(function(){$('copy-url').textContent=w[2]})};
function failed(s,d){return d==='account_requests_closed'?A.closed:
d==='device_limit_reached'?A.limit:d==='account_expired'?A.expired:s===429?A.many:s>=500?A.net:A.bad}
function on(id,path,done){var f=$(id),
b=f.querySelector('button'),p=f.querySelector('p[role]');
f.onsubmit=function(e){e.preventDefault();b.disabled=true;p.textContent='';
var o={};new FormData(f).forEach(function(v,k){o[k]=/password/.test(k)?v:v.trim()});
fetch(path,{method:'POST',credentials:'omit',headers:{'Content-Type':'application/json'},
body:JSON.stringify(o)}).then(function(r){return r.text().then(function(t){
var j={};try{j=JSON.parse(t)}catch(x){}
if(!r.ok){p.textContent=failed(r.status,j.detail);return}
f.reset();p.textContent=done(j)||''})}).catch(function(){p.textContent=A.net})
.then(function(){b.disabled=false})}}
function show(id){$(id+'-part').open=true}
on('ask','/v1/account-requests/',function(){return A.sent});
on('activate','/v1/account-requests/activate',function(){show('link');return A.activated});
on('link','/v1/auth/subscription',function(j){$('url').textContent=j.url;
$('qr').src='data:image/svg+xml,'+encodeURIComponent(j.qr_svg);
$('copy-url').textContent=w[1];$('made').hidden=false});
on('forgot','/v1/auth/password-reset/request',function(){show('reset');return A.mailed});
on('reset','/v1/auth/password-reset/confirm',function(){$('made').hidden=true;show('link');
return A.saved});
"""
