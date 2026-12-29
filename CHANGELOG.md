# Changelog

Releases of the apps are on the [releases page](https://github.com/Parsabrg/nebula-vpn/releases),
each with its full notes. A server updates to the same tags:
`sudo ./install.sh --update`. Server-side changes take effect when a server is
updated (`install.sh` rerun, or the deploy in `docs/runbooks/deployment.md`).

## Unreleased

### Servers
- **Plainer words in the app, panel, emails, installer and guides.** Persian now
  reads the way people talk, German says "du" everywhere, and all ten languages
  use the same word for the same thing.
- **Someone who registers during the regular key check keeps their access.** Their new key could be taken for
  an unknown one and removed, until the next check up to 15 minutes later.
- **Websites open on servers without IPv6 even when an app picks the site's IPv6 address,** as browsers
  with their own secure DNS do. The server connects by the site's name instead, and the app asks for
  that on servers that are not updated yet. Hysteria2, and WireGuard with Extra help on,
  need an updated app. On WireGuard without it, apps that also know the site's IPv4 address use that one.
- **The admin panel is evenly spaced and lined up on every page,** on a phone, a tablet and a big
  monitor. DNS records is a proper table, account requests fit a tablet's screen, and a user's
  sessions show the device's name instead of its id.
- **The panel uses the width of a big monitor and is shorter on a phone.** Lists take two or three short
  lines per entry there, filters fold behind a button, and Settings has a picker for its sections.
- **The panel opens lighter and steadier.** Its fonts are less than half the size, text no longer jumps when
  they arrive, and the glass look turns solid when the system asks for less transparency or more contrast.
- **Add a user from the panel:** the Users page has an Add user button, so a person no longer has to ask in the
  app first. They set their own password, from an emailed link or from a code the admin passes on.
- **The panel's Users list says who is online,** when each account was last used, how much traffic it has left
  and when its access ends. One search box finds a name or an email, and quick filters show who is online,
  whose access ends within a week, and who has run out.
- **A traffic allowance can renew itself every month.** On a user's Traffic page an admin picks the day; on it,
  at 00:00 UTC, the count starts again with the same allowance. It is off until an admin turns it on.
- **The panel's Overview says how many people are online now,** and can show how much each server carried on
  each of the last 90 days. The daily totals are off by default (Settings, Traffic per day, or
  `NEBULA_DAILY_TRAFFIC=on` for the installer), never say whose traffic it was, and are deleted when turned off.
- **Plainer words in the panel:** "Key check" for reconciliation, "Export the log" for the hash chain.
- **Installing, updating and changing protocols takes about a minute less.** The installer hands its
  protocol commands over together instead of one by one.
- **The installer names servers that are out of service.** After restoring such a server it
  said everything was fine, and nobody could connect.
- **The installer says at once when a system is too old.** It needs Ubuntu 24.04 or Debian 12, or newer;
  on older ones it stopped halfway. It also installs `polkit` itself, which some small images lack.
- **When another program uses a port Nebula needs, the installer says so,** and the next run repairs it.
- **Switching VMess or REALITY off closes both of its ports** in the firewall. The second one stayed open,
  with nothing listening.
- **The audit log says "VPN key changed"** for every protocol's key; it called them all WireGuard.
- **Updating a server leaves it without new keys for at most 10 seconds,** not 30.
- **An account without the app.** On an iPhone, iPad or Mac the pairing link now opens a page to ask for
  an account, activate it, set a new password and make the link for other apps. The activation email
  names it too. Not on a server without a domain name: browsers do not trust its certificate.
- **Faster uploads over VLESS (XHTTP+TLS).** nginx takes larger pieces of an upload at a time, which
  counts most on lines with a long delay.
- **A server behind a CDN is reached both ways.** The app gets the server's own address together with
  the CDN's, and the link for other apps lists both, the second marked "(CDN)". Older apps go on
  using the CDN.
- **The installer works on servers with a strict `umask`.** It took over the caller's file permissions,
  and with `077` the VPN agent could not read its own code. It also said "agent running" for an agent
  that kept failing; now it waits for it to answer, or stops and says so.
- **Every added server can have the CDN as its backup too.** With a Cloudflare token saved, a server
  that joins gets a name of its own there; one that is already added gets it from its Protocols page
  ("Cloudflare route"). Apps get the route once the server has answered through it. Its own address
  stays the main one, also for apps that do not know the new route.
- **The administrator chooses which route apps try first:** the server's own address (the default) or
  the CDN. On the panel's CDN page, or `NEBULA_ROUTE_ORDER=cdn` for the installer. The other one is
  the backup.
- **Web hosts are no longer a route.** `NEBULA_FRONT_HOSTS` and its field on the CDN page are gone; a
  web host carried one protocol only and had a traffic allowance. Names saved there are deleted by the
  update; a CDN's names stay.
- **A new password ends the link for other apps.** Before, whoever had the link kept access after the
  password was changed or reset. Apps that use it need a new link.
- **A server set to "Out of service" keeps no keys.** Before, every key on it went on working, also
  of a phone that was signed out later. Whoever is connected there is cut off; when the server is
  back, the app gets a new key by itself.
- **Signing out of a device frees its place.** A signed-out device counted against the device limit
  for good, so signing out everywhere could leave no way to sign in again.
- **A service that keeps failing is mailed about once an hour,** not at every failed start, which
  could use up the mail plan that invitations and password resets need.
- **People can be invited without a mail service.** The admin panel shows a new account's activation
  code to pass on by hand, and no longer says an email was sent when it was only queued.
- **A newly approved person can connect right away.** Approving gives access to all servers and
  protocols, unless the box for it is unticked. Before, they had none until it was given on another
  page, which nothing mentioned.
- **Faster downloads on weak connections.** The installer turns on BBR, which keeps its speed where
  packets get lost, such as mobile data. Off with `NEBULA_BBR=off`, or per server in the admin panel.
- **Signing out, blocking or reaching the data limit ends a connection that is already open, with
  every protocol.** With REALITY Vision a running download went on until it finished. Removing one
  person no longer drops everyone else on the server for a moment either. Both come with Xray 26.12.22.
- **REALITY works on servers with a local or private DNS address,** Ubuntu's default among them. The
  protocols connected and then carried nothing, because the firewall kept Xray from that DNS.
- **Adding or removing a device no longer drops everyone** on a server where Shadowsocks-2022 is on
  but nobody uses it yet. Xray restarted for every such change.
- **The servers' logs no longer hold people's addresses.** Hysteria2 wrote the address of each device
  that connected and the sites that failed to open; Xray and nginx wrote some addresses too. Updating
  stops this and prints the command that deletes the old lines.
- A rebuilt server's DNS tunnels work at once. Their DNS records kept pointing at the old address
  until somebody corrected them under Server health, DNS records.
- Changing a protocol in the admin panel no longer needs the image registry. The change rebuilt the
  server's images, so it failed while the registry was out of reach, and always on a server installed
  from the offline bundle. It is quicker too.
- A joined server that hangs or goes offline no longer holds up the regular check of the others.
  The check waited for it once per key, ran out of time, and the steps after it (removing leftover
  keys, sending DNS tunnels and relays again) did not run for any server. Cutting off a spent data
  allowance could wait the same way.
- **A pairing link can be tapped.** It opens a page on the server with a button that opens the app,
  one that copies the link, and where to get the app. The app shows the server's address and asks
  before it connects. Without a whole link the page reads as missing.
- A device that is signed out loses its VPN access with it. Changing or resetting the password, or
  ending a session from the panel, used to leave the device's VPN keys working. The device the
  password is changed on stays connected; the others need to sign in again.
- A command that hangs on a server (a slow restart of Xray, Hysteria2 or WireGuard) is handled like
  one that fails: the previous settings are put back and the control plane is told. Before, the
  half-applied change stayed. One slow reading also no longer ends the watch that disconnects
  removed users.
- **A rebuilt server gets its users back by itself.** After **Rebuild** in Add
  server, its Xray and Hysteria2 connections stayed off until somebody
  connected with a new one: the agent took its missing first config for an
  unreadable one, and the control plane then sent it nothing.
- An alert the mail provider refused is sent by the next check, 20 minutes later. Before, it was
  recorded as sent and held back for a day.
- A DNS tunnel engine that failed to start is started again by the control plane's next push.
  Before, it stayed down until the tunnel's settings were changed.
- The server list gives each protocol the port its server really uses. With a CDN in front of one
  server, the others were listed at the CDN's port too, so every protocol test fetched new credentials
  and the speed shown for a server could be a wrong "no answer".
- Changing a password while another device of the account renews its sign-in no longer fails one of
  the two. The same goes for an admin's change to an account, a device or a session.
- The VPN is back sooner after a restart on servers whose image runs a network service it does not
  use. Each start waited two minutes for it. The installer now turns that wait off.
- After too many wrong codes, an admin sign-in that had already passed the password step is refused
  too, not only new ones.
- WireGuard traffic is counted once. A device connected to more than one server had the whole of its
  WireGuard traffic added again at every reading, so an account could show terabytes it never used,
  and a data allowance could run out by it. Totals already added up stay as they are; granting an
  allowance again starts its count from zero.
- Traffic recorded while someone connects is no longer lost to a clash with the regular reading.
- WireGuard changes on a server are applied one at a time. Before, people connecting or
  disconnecting at the same moment could fail each other's change, drop a device that had just
  connected, or bring back one that had just been removed.
- The account's usage figure, which the apps ask for every 30 seconds, is read in one database
  query instead of one for each connection credential the account has held. On an account with
  over a thousand it took about a second; the query now takes a few milliseconds.
- Running the installer again no longer undoes what was changed since: XHTTP's port moved with
  `--configure` stays (nginx went back to the old one while apps were sent to the new one), and
  gRPC, WebSocket, TCP or Hysteria2 turned off on the main server is no longer offered again.
- A DNS tunnel engine the installer updates is restarted. Before, the old version kept running.
- The installer opens the firewall for every port SSH listens on, not only the last one.
- The installer says at which command it stopped. Before, most failures ended it without a word.
  The admin panel shows the reason a protocol change failed; it always pointed to the log.
- Renewing the certificate of another site on the same server no longer disconnects everyone.
- For a domain such as `example.co.uk`, the installer suggests names under it, not under `co.uk`.
- An account request nobody decided within its 7 days leaves the panel's list, and the person can ask
  again. Before, it stayed there with an Approve button that was refused, and a new request from the
  same address was dropped without a word.
- Adding a server: a join key is refused when the name it gives belongs to another server, in capitals
  or not. Before, only the exact spelling was refused, and the key's holder could get a certificate
  for that server's name. A second key made for the same new server is refused too, instead of
  ending in an error.
- The main server's port 8444 answers only the panel's and the API's names. Any other name, or
  none, has its TLS handshake refused. Before, a scan of the server's address got the panel's
  sign-in page and a certificate listing the server's names.
- Admin panel: the Security page says when the last backup was made, not that it was uploaded; a
  backup can be kept on the server only.
- Access that was taken away always reaches the server. Signing out while a connection was being set
  up could leave its key working, and with more than 500 keys in use a removal could wait for good
  behind them.
- A protocol's ad-blocking copy keeps working for an account that has the protocol itself. Before,
  the upkeep sweep took the copy's keys away minutes after connecting.
- The 15-minute upkeep sweep runs every step even when one server is out of reach. Before, the
  first failing step ended it: with one server down, the DNS tunnel and relay pushes, the usage
  poll and the orphaned-credential cleanup stopped on every other server too. The sweep still
  fails, and alerts, at the end.
- Admin panel: a change that gets no answer (a dropped connection) says so in its dialog, which
  stays open. Before, an error replaced the whole page. A session that ended while a check ran goes
  to the sign-in page, and refused values are named as such, not as "Something went wrong".
- Admin panel: the Servers page asks each server for its DNS tunnel only when its Manage dialog is
  open, and refreshes only while the page is in view.
- Admin panel: granting an empty allowance is refused. Before, it granted 0 bytes and cut the
  account off.
- Admin panel: the overview says when one of its checks could not be read, "Grant all" leaves out
  withdrawn protocols, and an erased account can no longer be edited or reactivated.
- Admin panel: a crafted sign-in link can no longer lead to another site after the sign-in.
- Admin panel: text fields show the same focus ring as every other control, and an empty list no
  longer says "Not connected" beside its title.
- Admin panel: on a big screen, picking a user opens the details beside the list, which keeps its
  place and filters. On a phone or laptop the details take the page, as before.
- A deleted account no longer stays in the Users list as an empty "Erased account": once every server
  has confirmed its keys are gone, usually within a minute, the account and its devices are removed too.
  Audit entries and traffic totals stay.
- A relay whose own name lookup fails still checks in when the control plane is on port 8444. Before,
  the fallback only worked on 443, and the relay showed as under maintenance. The relay's token no
  longer appears in the server's process list.
- Admin panel: a page opened after the sign-in expired goes to the sign-in page and back, instead
  of showing "could not be loaded".
- When an email cannot be sent, the worker's log and the installer's test email say why: a sender
  domain that is not verified, a wrong key or password, a refused recipient. The test email is sent
  with the settings saved in the panel, when there are any.
- The activation email shows when its code expires the way the reset email does
  ("2026-10-13 12:00 UTC"), not as a machine-readable time.
- Admin panel: a very long email address wraps inside its table instead of widening the page, and on
  a phone the Approve button and the notes under a value line up with the value, not the label.
- Admin panel: a user's Devices table no longer runs out of its card beside the list, and the Disable
  dialog says what happens to the devices: they stay listed, without access, until you reactivate.
- Website: every menu entry fits the narrowest phones; "FAQ" was cut off.
- Admin panel build tools: Vite 8.4.4, past a flaw in its development server (only reachable
  while developing, never in the shipped panel).
- Updated engines: Hysteria2 2.14.1, dnsproxy 0.87.1, and the DNS tunnel's CottenDNS
  2026.11.04. Base images: Python 3.14.11, Node.js 24.24.0, PostgreSQL 17.12, Redis 8.12.2.
- When nginx cannot start because another program holds port 80 or 443, the installer names that
  program instead of stopping with "Job for nginx.service failed".
- `install.sh --update` works in a clone made with `--depth`. Before, it could not tell that the
  clone was newer than the latest release, so the daily update on a joined server failed.
- Running the installer again brings an older Hysteria2 up to the pinned release, as it already
  did for Xray. Before, only a new install got the pinned release, so a server that already
  had Hysteria2 kept its old one.
- Updated server libraries, among them FastAPI 0.168, Uvicorn 0.58, webauthn 3.1 and Next.js
  16.5.3, and their indirect dependencies.

### Apps
- **Windows and Linux, kill switch on:** the internet stays blocked while the app connects again: after Reconnect, after
  picking another server or protocol, and on Connect while the screen says "Blocked". A connect that fails or is
  cancelled ends at "Blocked" too. A connection that needs the internet first (a server never used on this computer,
  WARP the first time, a local proxy, WireGuard on Windows) says so there, next to "Unblock the internet".
- **Windows and Linux, kill switch on:** if the app crashes or is killed while connected, the internet stays blocked until
  you open the app again or restart the computer. Opened again, it says "Blocked" and lets you connect or unblock the
  internet. Quitting, updating and uninstalling the app leave nothing blocked.
- **Windows and Linux:** if the program that runs the connection stops, the app starts it again with the same server,
  protocol and route, without asking for permission. It tries three times, says "Reconnecting" meanwhile, and keeps the
  kill switch on. If that does not work, it says why it is off. WireGuard, a local proxy, and the helper programs of WARP
  and the DNS tunnel are not started again.
- **Windows:** the kill switch works with Cloudflare WARP left on automatic. It stayed off without saying so when WARP
  did not start inside Xray. With it on, WARP uses IPv4 addresses only.
- **Android, a larger home-screen widget:** 4x2, with the server, the protocol and a connect button; resize it to the
  small one. With app lock on it shows only on or off.
- **WireGuard connections you add** now have a keepalive setting (All options), read from a config file or a link.
- **Windows and Linux, kill switch on:** the app no longer ends a connection by itself. A setting that needs a reconnect
  waits for a "Reconnect" button on the Connect page; ended access is said while the connection stays up.
  Switching the kill switch on while connected asks for the same reconnect, since it starts with the next connection.
- **A connection made while the server could not be reached** is kept when it works, where it used to be replaced.
- **When WireGuard cannot get through,** the message now has a button that turns on "Extra help" and connects again.
- **Rules work with WireGuard.** Block ads, sites that skip the VPN, sanctioned services only and your own
  rules did nothing on a server's WireGuard. With any of them on, it now runs on a client that follows them;
  `ping` gets no answer there. With none on, nothing changes.
- **Android, home-screen widget:** shows whether the VPN is on; a tap connects or disconnects. Holding the app's icon
  offers the same.
- **Android, control from other apps (Settings, off by default):** automation apps can connect and
  disconnect. The app asks before turning it on.
- **Android, app lock (Settings):** opening the app asks for a fingerprint or the phone's PIN, again after a minute away.
  The phone checks it; the app stores no PIN. The VPN, its tile and its notification work as before.
- **Android, share the app (Settings, About):** sends the app's own installer to a phone nearby, over Bluetooth or
  nearby sharing, without internet.
- **Windows:** a routing change while connected to a server applies without ending the connection, as on Linux. The kill switch stays on throughout.
- **Cancel stops a WARP or DNS tunnel connect at once.** The search for a way through went on for up to a few minutes,
  and the next connect waited behind it.
- **Hide from screenshots**, a new choice in Settings on Android, keeps the app out of screenshots, screen recordings and the recent-apps preview. Off by default.
- **VLESS links without TLS, REALITY or encryption** can be added. The app marks them "Not encrypted", does not call them
  protected while connected, and Fastest never picks them.
- **Many more added links connect.** The app refused most VMess links from other apps, REALITY over gRPC,
  VLESS Encryption inside TLS or REALITY, and links whose host name differs from their TLS name. It also reads the
  fingerprint, ALPN, XHTTP and HTTP header settings a link carries; the link editor shows them for VLESS and Trojan.
- **Connection history (Settings, Help):** past connections, why each one ended, and the data used per day.
  Off by default, kept on the device only, without sites or addresses. Turning it off deletes it.
- **Linux:** a routing change while connected (a rule, ad blocking and the like) applies without ending the connection. The kill switch stays on throughout, and no password is asked for.
- **Changing several rules or switches in a row while connected** no longer restarts the VPN once for each of them.
- **Your own rules** take an ending such as `.org`: every website under it.
- **WARP** looks for another gateway after 12 seconds instead of 30 when one stops answering while connecting.
- **Connecting over WARP** no longer drops a route that works because one request was lost or one site did not answer.
- **Rules for a whole service**: choose YouTube, Telegram, Netflix or another from a list, and it skips the VPN, uses it or is blocked.
- **The chosen option can be seen** on the light Liquid glass look, where it was white on white.
- **Share your own rules**: copy them as text and paste them on another device. The app says what a pasted list does before adding it.
- **Screen readers name the button that shows a password** as one thing, not two.
- **Linux keeps your own DNS file.** Where `/etc/resolv.conf` is a file of your own, a power cut while connected, or one
  that already named the VPN's resolver, left it empty after the next disconnect, and no site could be found.
- **What opens here,** a new test under Connection check: which popular sites answer over your connection, and which refuse
  its location.
- **Long lists of your own connections can be searched,** and a star keeps the good ones on top.
- **Connect says when your access is about to end,** from three days before.
- **Subscriptions can be filtered and turned off.** Tap one under Your links to list only the connections with a word
  in their name, or to turn it off without removing it.
- **DNS servers are checked when you type them.** A typo was kept without a word, and then nothing loaded or, on
  Windows and Linux, nothing connected.
- **Test WARP on this network:** WARP's settings can now connect each way in turn, show which ones really carry data
  down and up, and use the one you tap. Automatic stays as it was.
- **Windows:** when the system refuses the VPN adapter its address for a moment, the app tries again instead of failing
  the connect.
- **Subscriptions show the data left and when they end,** where the provider says so. They also take the
  provider's name for the list until you name it, and are refreshed as often as it asks.
- **"Prefer IPv6",** a new setting, off by default: servers are reached over IPv6 where they and your network have it,
  and over IPv4 when that carries nothing.
- **Servers with only an IPv6 address connect on Windows and Linux,** with the kill switch on too. Hysteria2 links
  written with an IPv6 address now work on every system. On networks with IPv6, the backup
  route through Cloudflare's IPv6 is really taken now.
- **Hysteria2 links with a single password connect.** The app sent the password twice, as our own servers
  expect, and other servers refused it.
- **"Block ads" stops most known phishing sites too, on WARP as well,** and Settings says so. On the other
  protocols it already did.
- **Iranian sites that only Iran's DNS knows open with the VPN on.** With "Iranian sites skip the VPN", sites on
  the list are looked up on your own network, and no other site is. Two public resolvers were asked before,
  and they did not always know them.
- **The list of Iranian sites updates inside the app,** once a week while that setting is on, through the VPN.
  Settings shows its date and updates it at a tap. A list that is damaged or holds a site that belongs in the
  VPN is refused, and the one in use stays.
- **WireGuard on Android refuses IPv6 at once.** The tunnel carries IPv4 only, and an app that used a site's
  IPv6 address waited for its own timeout. Now it can go on to the IPv4 address right away.
- **Iranian sites skip the VPN knows 16,000 more sites,** among them well-known ones that answer only inside
  the country and were left out of the list for that reason.
- **Block torrents and block QUIC,** two switches under Your own rules. Blocking QUIC makes sites use an
  ordinary connection, which helps when videos stall. Your own rules come first.
- **Settings is one page.** Every switch is on it, in groups, instead of behind tiles and submenus. The search
  shows the settings themselves, so one can be changed from the results, and finds them by the names other
  apps use. Resetting the connection tweaks no longer clears the DNS servers or the log level.
- **The protocol is chosen on the Connect screen,** in its own row under the server, instead of under "Advanced"
  at the end of the server list. With Fastest the row is not there: it picks the protocol itself.
- **A place in the server list no longer names a protocol the app will not use.** It named the quickest to
  answer; the name now appears only after a speed test, whose quickest Automatic uses too.
- **Plainer words in Settings,** in every language: each line says what the setting does, and off, on and
  automatic are written the same way everywhere.
- **Backup and restore.** Settings, added connections and subscriptions go into one file that only opens
  with its password, for a new phone or computer. The account is not in it. Settings > Backup.
- **Your own rules.** "Websites that skip the VPN" now also takes ports, and each entry can skip the VPN,
  use it or be blocked, in your order. Not for WireGuard, which has no rules.
- **Websites that skip the VPN open on networks without IPv6.** They were given an IPv6 address that such
  a network cannot reach.
- **With "Sanctioned services only", the app's own connection check goes through the VPN.** It went out
  directly, so a dead connection could look protected.
- **Share a connection you added as a QR code,** and add connections from a file: links, a WireGuard
  file or an Xray configuration. Both are on "Your links".
- **The decoy handshake is more reliable,** with fixes for Windows, for the first connection to a site and
  for connections that stay silent after the decoy. The apps' Xray is still v26.11.9.
- **Screen readers can press every button.** The connect button, the tabs, sign-in and most other
  buttons were read out, but offered no way to press them.
- **Plainer words:** "Release peer" is now "Remove this device's key", and Android's settings call the
  notification "VPN connection". The leak test no longer lists the resolver's address, which told nobody
  anything; the DNS line above it gives the answer, and the copied report still has the address.
- **Calls, games and DNS work over pasted Trojan links again** when the server runs a recent Xray.
- **WireGuard's delay test works on servers that use a preshared key,** as every Nebula server does.
- **A server behind a CDN is dialled at its own address first, and through the CDN when that carries
  nothing.** Before, WebSocket, gRPC and XHTTP over TLS only went through the CDN, so they failed where
  the CDN is blocked. The app remembers which way worked, per server and per network. Someone who chose
  a clean address of the CDN still starts with it.
- **Linux: changing network no longer interrupts XHTTP and gRPC** for half a minute, as on Android.
- **Android: moving between Wi-Fi and mobile data no longer interrupts XHTTP and gRPC.** They keep
  everything on one connection, which stayed on the old network: for up to half a minute nothing got
  through. The app now opens a new one as soon as the network changes, with the VPN on throughout.
- **Android: connecting works when the screen is switched off right after the tap.** The app was not told
  that the VPN had started while the screen was off, so it gave up on a connection that worked.
- **Android: reconnecting right after disconnecting no longer crashes the VPN.** It could happen when a
  setting such as Block ads was changed while connected, and the next connection then failed too.
- **Fastest picks the fastest protocol, not the nearest server.** On Wi-Fi it asks every protocol on
  every server, then times a real half-megabyte download through the best of them, your own added links
  included. The result is kept for six hours on that network; on mobile data nothing is downloaded.
  Near-equal speeds go to the quicker answer, a server that blocked sites do not open through goes last,
  and what stopped answering or turned out slow in use is not picked again.
- **Connecting is quicker.** The check that data really moves waited for the test site to hang up, a second
  or two after everything had arrived.
- **"Block ads" stops more ads on Cloudflare WARP,** where it works from a built-in list of ad networks:
  24 more of them.
- **Pages open sooner over Shadowsocks on weak networks (Android).** A lost DNS question left a page
  waiting about 5 seconds. DNS is now asked over TCP there, as the desktop apps do.
- **Extra help on difficult networks,** a new switch in Settings, Advanced, off by default. Some networks
  slow a connection's uploads to a crawl once it is about 20 seconds old. With the switch on, XHTTP
  moves to a new connection before then, also in the middle of an upload. WireGuard, a server's
  own and links you added yourself, starts with two short random packets, which gets it through where
  WireGuard is blocked.
- **Change your own connections.** Tap a link under Your links to edit it, copy it, duplicate it or remove it. Every setting the app reads can be changed, in fields or as text.
- **Add a connection by hand.** Choose a protocol and fill in the details, for when you have the settings but no link.
- **"Next" on the keyboard goes to the next field.** With the keyboard open it could jump to the button at the bottom instead.
- **Automatic connects sooner the first time.** It goes on shortly after the first protocol answers
  its test, instead of waiting up to eight seconds for one the network blocks.
- **The app reads "Connecting" from the first moment** and can be cancelled there. While Automatic
  tested the protocols it read "Off", then connected as if by itself.
- Automatic moves on at once from a protocol that only half works. It asked the server for the same
  key again first, which took eight seconds for each one.
- **Fastest puts a server last when sites such as YouTube do not open through it**, however quick it
  answers. It is used only when nothing better gets through, and Connect then says so.
  The app remembers this for a week on each network, instead of finding it out at every connect.
- **Automatic does not test again what it already knows.** Its results are kept for six hours on each
  network, over a restart too, and tested again sooner when its first choice stops getting through.
- **The way through the CDN, WARP's route and server name, and the SNI spoof's site are remembered for
  each network.** One answer for all of them was looked for again at every move between Wi-Fi and
  mobile data. When nothing gets through, Automatic now also looks for another site for the spoof.
- WARP's obfuscation reads "Default" where it read "Automatic": it is one fixed level, not a choice
  made by testing.
- **Automatic remembers what works on each network separately.** What is blocked on mobile data no
  longer counts against a protocol on Wi-Fi, and its test before connecting uses next to no mobile
  data.
- On a server where part of the check after connecting never passes, whichever way it is reached,
  Automatic settles sooner, and after one protocol the next time.
- The Devices tab no longer shows a country flag. It was the country of a server the device had used,
  and read as where the device is.
- Windows: the window opened from the tray icon could stay white until it was resized. It no longer
  does.
- **WARP comes back in seconds after a change between Wi-Fi and mobile data.** On Android the
  connection stayed on the network the phone had left, and the gateway that had been working was
  then set aside for five minutes as if it had failed. The app now follows the phone to its new
  network and goes back to the same gateway.
- WARP leaves a gateway that connects and then goes silent after about 13 seconds, for one that has
  worked before, instead of trying the silent one again. A gateway it gave up on is no longer the
  first one tried at the next start.
- **Test under Servers works for your own links.** A group of pasted links or a subscription always
  said "no answer". It now shows the fastest link that answers, and a grey "--" where nothing could
  be measured.
- **A corrected link is used as pasted.** After deleting a link and pasting a new one for the same
  server and key, the first connection still used the old one's DNS servers, obfuscation or ECH.
- **Android phones with a 32-bit processor: WireGuard no longer stops the app.** Connecting with
  a pasted WireGuard file or link crashed the engine there.
- Android: the local port a protocol test uses asks for a password, as the VPN's own does. Another
  app on the phone could use the server through it while a test ran.
- **Android 8: the VPN no longer stops five minutes after connecting on some phones.** The phone's own
  web client crashed while it closed the connection Nebula had measured with, and took the VPN along.
- **Android: an app left out of the VPN stays out.** With Split tunneling, such an app could still
  push its traffic into the VPN on purpose and learn the server's address. Nebula now asks Android
  whose connection it is and refuses those. It works on Android 10 and later, for every protocol but
  WireGuard, and does nothing while no app is left out.
- Windows and Linux: the DNS tunnel no longer sends part of its own resolver checks into the VPN, which slowed it while
  its resolvers had not been tested yet.
- Paste a DNS tunnel link (`cottendns://`, `stormdns://`, `masterdns://` or `soar://`) under Your links.
  It is slow and carries no UDP, so nothing chooses it by itself: pick it when nothing else gets through.
- **Automatic and Fastest try everything they can choose from.** Automatic stopped after four
  protocols, and Fastest after three servers with two protocols each. Now every protocol gets a try,
  and Fastest reaches every server before it tries a second protocol on any, for up to three minutes.
  When nothing gets through, the app says what it tried and what it had no time for.
- Windows and Linux: the local port a protocol test uses asks for a password, as the VPN's own does.
  Another program on the computer could use the server through it while a test ran.
- **Paste a WireGuard connection.** The file a server or a VPN provider gives you, a
  `wireguard://` link, or an Xray config with a WireGuard server is added like any other link and
  runs inside the app. A file that asks for something the app cannot do is refused.
- **Sanctioned services only** now says that sites blocked on your own network stay blocked in that mode.
- **A VPN that nothing gets through stays on.** It used to turn itself off after a minute, and every
  app went out without it. Now Connect says that nothing is getting through and offers another
  protocol or turning it off, and Nebula keeps trying until it works again. It still turns off
  when the VPN engine itself stops. If the account's data or time ran out, it says so once the VPN is
  turned off.
- Windows: when nothing gets through, Connect also names other programs on the PC that filter its
  traffic, such as antivirus or a "network booster". One of them can hold everything back and make it
  look as if the VPN had failed.
- Android: when nothing gets through, Connect also names the phone settings that can hold a VPN back
  and are on: Battery Saver, Data Saver, or background limits for Nebula.
- Windows: moving to another network no longer cuts the VPN off from its server until the next
  connection, and the kill switch covers a network adapter that appears while the VPN is on.
- Block ads, a DNS server of your own and pasted servers: sites with an IPv6 address open again when the
  server has no IPv6. The app now asks those DNS servers for IPv4 addresses only.
- WARP no longer fails to connect now and then with the Chrome fingerprint, the default. The start of
  its connection takes two packets, and about half the time the server name was in the second. Some
  networks drop those, and each one cost a 30-second wait.
- Windows: Cancel stops a connection that is still starting. Before, the window said Off while the
  tunnel came up behind it, on a slow PC a minute later.
- Windows: the first connection after an install sets every route it should. The new network adapter
  refuses them for a moment, and two were left out.
- Windows: a slow PC gets the time it needs to start and stop the VPN.
- StormDNS connects 10 seconds sooner. The engine asked a question in a terminal nobody sees and
  waited that long for an answer.
- Android: an engine that stops while it starts (WARP finding no way through, a DNS tunnel that
  exits) ends that try at once, and Automatic goes on to the next way. The app used to wait up to
  160 seconds for it.
- WARP no longer fails now and then with a port "already in use". The app checked one local port
  and used the ones after it too.
- **A warning before the data limit.** Connect says how much is left once 80% of an account's data is
  used, and says so when it is used up. Accounts with no limit see nothing.
- DNS tunnel resolvers are tested through the server you chose. The test always used the first
  server with a DNS tunnel, so while that one was down no resolver seemed to work for any server.
  Stopping the test no longer says that no resolver works.
- The settings search finds SNI spoofing and Check for updates. Windows and Linux no longer
  offer "Speed in notification", which did nothing there.
- Reset in Tunnel options resets the tuning only. It also erased the websites that skip the VPN,
  turned off Block ads and Iranian sites skip the VPN, and forgot the chosen clean IP.
- Forgot password and Request access open with an empty form. After one request they showed the
  last answer until the app was restarted.
- **Connect from the tray.** The tray menu on Windows shows the connection's state and has Connect,
  Disconnect and Cancel. The window opens by itself when a connection fails. Linux has the tray icon
  too: closing the window there now keeps the VPN on in the tray, on desktops that show one.
- Your links names each connection by its protocol instead of repeating its name, and VMess links
  are no longer called VLESS.
- The list of apps for split tunneling includes apps installed since it was last opened.
- In right-to-left languages the back button on the sign-in pages is no longer pushed against the
  edge of the screen.
- The protocol test dials exactly as a connection does: a chosen clean IP and the other ways of
  reaching a server through Cloudflare now count in the test too. Before, a protocol could fail
  the test and still connect, or pass it and not connect.
- **A tile in Android's Quick Settings.** Edit the pull-down's tiles and add Nebula VPN: it shows
  whether the VPN is on, and a tap opens the app and connects or disconnects.
- The tunnel stops whenever the session has ended, also when the app finds out as it starts or while
  another page covers Home. The sign-in screen then says that the session ended.
- The DNS tunnel is no longer turned off for not answering. It is slow by nature and often the last
  way out, so the app says it is not answering and leaves it on until you turn it off. On Android
  its DNS check also gets the same long wait as its other check, where a slow tunnel failed it.
- Windows: the kill switch works on PCs with a network adapter that has no IP address of its own,
  such as a card assigned to a Hyper-V switch. Windows refused the kill switch's firewall rules
  there, and the app connected without them and without saying so. Rules Windows refuses for any
  other reason now stop the connection with a message.
- Linux: opening Nebula while it is already running brings its window forward. Before, it started a
  second copy, and both controlled the same connection.
- Windows: when the app's helper process is ended from outside (Task Manager, an antivirus), the
  next connect, or a disconnect, undoes what it left: the VPN engine, the DNS rule, the kill
  switch and the routes. Before, the PC could stay without internet until a restart.
- Windows: with the kill switch on and the VPN stopped, an adapter plugged in later is blocked too.
- Cancel, pressed just as a try that failed is being undone, stays Off. Before, the screen went back
  to Connecting for some seconds and then showed an error.
- Disconnect in the notification ends a connect that is still under way. Before, Automatic went on to
  the next protocol and connected again.
- Your links: one link that cannot be read no longer makes a whole subscription look out of reach;
  the rest are listed.
- Your links: two links to one server that connect differently (encryption, obfuscation, ECH) are
  both listed. Before, only the first was.
- Your links: a subscription server that never finishes its answer is given up on. Before, it held
  up every later refresh until the app was restarted.
- Account no longer shows the previous person's email, usage and devices after someone else signs in.
- Signing out while the app renews its sign-in in the background stays signed out.
- When the system's password storage cannot be read at start, the app opens the sign-in screen.
  Before, it stayed on the loading screen. Signing out no longer depends on that storage either.
- Updates: a download that cannot be read, for example while an antivirus holds it, offers "Try
  again" instead of turning for ever. Close, pressed while the download is checked, no longer opens
  the installer afterwards.
- Your links: a name given to a subscription while it refreshes is kept.
- Your links are not written over when the phone's secure storage could not be read.
- Servers and Your links: leaving the screen while a link is added, removed or refreshed still
  updates the list.
- Opening the app while the server is restarting shows the servers it last knew, as it does without
  a connection.
- Deleting the account ends the connection and signs out even when its screen is left before the
  server answers.
- Cancelling a connect keeps the keys the device already had, as Disconnect does. The next connect
  needs no answer from the server, which may be out of reach. The same goes for a saved WireGuard key
  that gets no answer while the server cannot be asked for another.
- Windows: Disconnect answered with No at the permission prompt no longer shows Off while WireGuard
  is still on.
- A saved protocol whose keys changed on the server (REALITY's, the obfuscation's, the encryption's)
  connects at the first try instead of the second.
- A connect that got nothing through is tried over the API's next address only when that hands out
  something different. Before, the same connection was tried again, once per address.
- Windows and Linux: with the kill switch on, the internet stays blocked when the VPN stops by
  itself, until you connect again or press "Unblock the internet". Before, the app lifted the
  block a few seconds after the VPN stopped, and traffic went out directly.
- Android: stopping a connection that is still starting and connecting again at once no longer ends
  the new one a moment later. With Hysteria2, the notification's speed is right when the screen
  comes back on.
- Android: with "Reconnect after restart" on, the app no longer crashes when the phone starts and
  Android refuses to say which VPN is up. The list of apps for split tunnelling loads without
  holding up the screen.
- Windows: Settings > Advanced > "SNI spoofing", as on Android and Linux. The Windows engine is
  now Xray v26.11.9 with the decoy handshake; elevated, as the Windows tunnel runs it, it sends
  the decoy through a packet driver it carries (WinDivert 2.2.2, signed, unmodified).
- The apps write each server into the Xray config in the form newer Xray releases require.
  The next Xray release refuses the old form and would have failed every connection; the
  current one reads both.
- Updated Aether, the WARP engine, to 2.5.4 on every platform: a longer list of HTTP/3 addresses to try, and Psiphon starts inside the WARP carrier when the app runs Aether behind its own proxy.
- Windows: Nebula leaves Windows' own proxy setting alone. Before, every connect and disconnect
  switched off a proxy you had set there, and "Local proxy instead of VPN" replaced it with one that
  browsers and most apps cannot use, as it asks for a password: they had no internet while it was
  on. Enter the address, username and password from Connection details in the apps that should use
  it. A setting left by an earlier version is put back.
- Linux: the VPN engines no longer run as root. A root helper still sets up the routes; the engine
  runs as you, allowed only to manage the network.
- Windows: the elevated step starts a VPN engine, or installs a WireGuard tunnel, only with the exact
  configuration the app wrote.
- Windows: the DNS tunnel connects with the kill switch on and more than about 50 resolvers. Before,
  the command that started it was too long for Windows.
- Windows and Linux: a configuration left behind by an app that was closed suddenly is removed at the
  next start. Before, one less than ten minutes old stayed.
- Windows and Linux: when the DNS tunnel's engine stops, the app notices within seconds and
  reconnects, instead of waiting for the next traffic check.
- Updated engines in the apps: Hysteria2 2.14.1 on every platform (fewer needless reconnects,
  no leak when port hopping closes a connection), and on Android hev-socks5-tunnel 2.21.0
  (less memory for idle connections, unanswered UDP released sooner).
- Picking a server or protocol no longer connects by itself: the app goes back to Connect with the new choice, and you tap Connect. A protocol picked under Advanced is kept the same way; before, it needed a separate "Use" button and was lost if you went back and tapped Connect. A pick while connected or connecting stops that connection; before, a connect under way went on and came up as Protected on the old choice. A DNS tunnel that carries nothing now stops with a message instead of trying again over each of the app's routes, which kept the screen at Connecting for many minutes.
- The DNS tunnel's CottenDNS client is 2026.11.04 on every platform, the release the servers
  run. It fixes client connection regressions in the release before.
- The DNS tunnel's Soar engine sends every query from a new port, on every platform. Some networks let
  only a handful of answers through to one port, whichever resolver they come from, and Soar kept one
  port for the whole connection: it came up and then carried nothing.
- Windows and Linux: the DNS tunnel has StormDNS and Soar beside CottenDNS, as on Android.
  The server picker offers each engine the app carries.
- Windows and Linux: the app keeps a small log of its connections (when it connected, its checks,
  errors), so a connection that keeps dropping leaves something to look at. Never a site visited
  or a credential; at most 2 MB, in `%LOCALAPPDATA%\NebulaVPN\logs` or `~/.local/state/nebula-vpn`.
- Windows: a connected PC no longer starts helper programs every second. The app read the tunnel's
  traffic and checked its engines by running netsh and tasklist, one to several times a second,
  which made older PCs lag for as long as the VPN was on. It now asks Windows directly.
- With Iranian sites skipping the VPN, sites whose names exist only in Iran's DNS (such as
  www.varzesh3.com) now open: a name the usual resolver says does not exist is asked of an
  Iranian resolver over the device's own connection, which answers only with Iranian addresses
  and only for IPv4. Android, Windows and Linux, every protocol.
- Android: updating the app and opening it could leave two copies running, each with its own
  connection. The app now runs as a single window.
- Windows and Linux: new versions are offered again. The app read its own version through a call
  only Android answers, so on the desktop it never knew a release was newer. Settings > About >
  Version now checks on a tap and offers the update, or says there is none.
- Windows: the installer always asks where to install. It skipped that page whenever an earlier
  install was found.
- Android and Linux: Settings > Advanced > "SNI spoofing". Before each
  connection a short fake TLS handshake naming an allowed site goes out and expires on the way,
  before the server; a filter that judges a connection by its first handshake lets it through. No
  root; a device with a Linux kernel older than 4.19 is told it may not work. Off by default; for
  VLESS with TLS over TCP the app opens itself (not through a relay or WARP), and not together
  with splitting the handshake; links and subscriptions added by hand get it too. The site is
  automatic (when it stops getting through, the protocol test tries a few other large sites and
  keeps the first that works) or typed in; the decoy's hop count is auto or 1-255. While it is
  on, Servers > Advanced marks which protocols it applies to. Both platforms' engine is now Xray
  v26.11.9 with this one addition.
- Changing a setting that changes how protocols are dialled forgets the protocols that failed
  the last test and lets protocols that failed recently be tried again; the ones that answered
  keep their results.
- Automatic WARP also tries WireGuard, after MASQUE over HTTP/3 and HTTP/2: some networks hold
  back MASQUE and let WireGuard through. The server names it tries include www.chess.com, which
  gets MASQUE over HTTP/2 on IPv6 through where others are cut.
- Android: after a password change, the sign-in screen fills in the new password. The app saved
  it through a second path that, on a phone with two Google accounts, could store it in the
  account the phone does not fill from. Saving is now left to autofill alone, which also asks
  only when a password is new or changed instead of at every sign-in.
- Android: a VPN that came up after the app was closed in the middle of connecting is stopped
  when the app is opened again. The app showed "Off" while that VPN carried all traffic.
- Android: Psiphon ("Leave outside Iran") is built for phones with 16 KB memory pages, which
  Android 15 devices can use and which refuse a library built only for 4 KB pages.
- Cloudflare WARP uses Cloudflare's resolver, 1.1.1.1, unless DNS servers are set. AdGuard's
  stop answering WARP's shared addresses for minutes at a time: new sites did not open and the
  connection was turned off.
- WARP over HTTP/3 notices a connection that went silent in about 35 seconds instead of two
  minutes, and reconnects.
- A working connection is no longer turned off on returning to the app. One unanswered check
  before leaving and one on return counted as a whole minute without an answer.
- Android: Back on the first screen keeps the app running in the background. It used to close
  it: during a connect the VPN still came up, and the reopened app said "Off" over it.
- Android: the keyboard no longer closes after the first letter when a password the password
  manager filled in is cleared and typed again.
- Android: the keyboard stays open while you type when the password manager's suggestion
  box opens and closes, also with a phone's secure password keyboard. The apps build with
  Flutter 3.52, which tells Android its text fields are text editors.
- Changing the password saves it under the name you signed in with, a username or an email,
  so the password manager updates that entry instead of adding a second one.
- Changing the password in the app tells the password manager whose password it is. Without
  the account's name it had nothing to update.
- Hysteria2 now follows the routing settings: websites that skip the VPN, Iranian sites going
  direct, sanctioned services and the ad block. Its client has no routing of its own, so with
  any of these on, Xray runs in front of it on Android, Windows and Linux.
- Iranian sites going direct uses a much longer list (Chocolate4U/Iran-v2ray-rules: thousands of
  Iranian sites and the country's CDNs, refreshed from its release before each app release).
- The password manager offers to update a saved password after signing in with a different
  one, and after changing the password in the app. Before, the sign-in screen closed before
  it was told, so a changed password was never offered.
- When Automatic WARP finds no way through, it says which ways it tried: HTTP/2, HTTP/3, WireGuard.
- WARP connects by itself: "Setup" in WARP settings is Automatic by default. Each connect
  tries Xray over HTTP/2, then Aether over HTTP/3 (its opening packets look like a call's
  start), then Aether over HTTP/2, and keeps the first that carries data; on Wi-Fi, and on
  the same mobile operator, that one is tried first next time. A route that answers and then
  stalls on data tries the next MASQUE server name before another route, so a first connect
  no longer ends Off where only one route gets through; when no route
  carries data, the other names get one HTTP/2 try each. MASQUE over HTTP/2 on IPv4 carried
  nothing on some networks while HTTP/3 got through. Manual keeps every setting as before.
  Leaving through Psiphon and its exit country apply either way. Settings from an earlier
  version stay Manual where something about how WARP connects was changed, and a server
  name typed in is kept in both.
- When Cloudflare WARP gets nothing through, the connect screen says so in WARP's own words
  and offers WARP settings, instead of speaking of a server's protocols.
- WARP's local proxy, and Psiphon's behind it, now require a password that only Nebula has.
  Before, any app on the device could reach them on 127.0.0.1, send traffic through WARP and
  see that a tunnel was running. Aether is updated to 2.5.2, built with this lock.
- A connection that had stalled no longer hands "Reconnecting" to the next one: the stall ended
  with its tunnel only when a later check passed, so a new connection could open on that word.
  Off is now one definition in the app, and every change of the connection state is checked
  against rules no state may break (a tunnel with no credential, a stall with no tunnel).
- Windows and Linux: rules that match by website name now work: websites that skip the VPN,
  Iranian sites going direct, sanctioned services, and the ad block. The desktop tunnel did not
  read hostnames, so those rules matched nothing there. Switching "Allow local network" while
  connected now takes effect at once instead of at the next connect.
- A new layout replaces the old one on every platform. Connect has a round power control, and a tap
  on a location in the server picker connects to it. Panels use sheen-and-edge glass, and Account
  and Settings open on tiles that show each value. Liquid glass with the violet accent is the
  default; the other looks and accents stay as choices. Language sits on the first Settings page,
  and the Paste hint in Your links names Xray JSON.
- Android DNS tunnel:
  - The full resolver scan checks the network your traffic actually leaves on. A joined
    Wi-Fi with no working internet no longer counts as Wi-Fi, so the scan doesn't run on
    mobile data by mistake.
  - A resolver the engine reports twice counts once, so the progress count never passes
    the total.
  - A failed read of the address list is tried again instead of being kept until restart.
  - The address-list reader refuses damaged data, and addresses and ports are parsed
    strictly.
  - A stopped scan's engine process is waited for and cleaned up.
- Your links keeps a link's own Xray mask (`fm`, as v2rayNG shares `finalmask`, and the
  `finalmask` of an Xray JSON config); before this the app connected without the mask, so the
  link looked connected and carried nothing. A mask that Xray, or Hysteria2's client, cannot run
  is refused. Hysteria2 links take Gecko obfuscation (`obfs=gecko`) and Salamander or port
  hopping given as a mask. A link that fragments its own hello is not fragmented a second time.
- Your links reads Xray JSON configs too: paste a config, a list of configs or bare outbounds,
  or add a subscription that serves them. Each proxy outbound becomes a link and passes the same
  checks as a pasted link; an outbound chained through another one is left out.
- Android: the DNS tunnel has two more engines, StormDNS and Soar, beside CottenDNS. The server
  picker groups them under one "DNS tunnel" row that you open to choose an engine. On a network
  where one engine fails, another may get through. The engine list says so: if one does not connect,
  try another.
- Two screens opening together (Connect and Servers, Account and Devices) share one load of the
  server list or the account instead of each sending the same requests.
- Automatic tests the server's protocols before the first connect on a fresh install too, so it
  connects the quickest one rather than the first listed (XHTTP). A test refused for the account
  stops asking for the other protocols. That test measures round trips only: it no longer downloads
  through each protocol on every connect, which used up the account's data allowance.
- Server picker: two tests beside the protocols, as in v2rayN. Delay uses almost no data; Speed
  says first that it downloads through each protocol and counts toward the allowance. A server
  with one protocol (WARP) no longer offers Automatic beside it.
- Android: the protocol test measures download speed too, as on Windows and Linux, so Automatic
  can pick the fastest protocol on the phone.
- Your links accepts Nebula's own subscription links: VLESS REALITY over XHTTP and Hysteria2 with
  port hopping were refused. Several links pasted at once are added together, and a subscription
  address pasted into the link field is added as a subscription. A link that a subscription also
  lists stays under Your links.
- The subscription link dialog shows the link already made instead of making a new one, which
  stopped the old link in every app that used it. New link makes another, after a warning.
- Devices: each device row names the servers it is set up on as places (the country, not
  the server's code), leaves relays out, and no longer says "peer". Linux registers as Linux.
- Server flags come from the country the server list sends, and for a relay the country it is
  entered in; the name is read only when there is none.
- WireGuard connections use a preshared key, so traffic recorded today stays
  sealed even if a quantum computer later breaks the key exchange. The app
  asks for a new peer once after the update.
- Automatic protocol: after a protocol test, the protocol that moved data fastest is used first
  (among those not failing now), instead of XHTTP every time. Where the test times only the round
  trip (Android), the quickest is used first. After a restart, on a server it has connected to
  before, Automatic runs the test itself (up to 8 s) instead of going back to the one that worked last.
- WARP over MASQUE: the server name (SNI) is automatic by default. Each connect tries the last
  one that worked and a short list of others, and uses the first that gets through; some names,
  such as www.cloudflare.com, are now blocked for MASQUE over IPv4. WARP settings show the name in
  use, and a name typed in by hand turns automatic off.
- Automatic protocol: a test result now outweighs how often a protocol connected before (past
  connects still count against one that failed or dropped), so the most-used protocol no longer
  wins over one the test found quicker.
- Android: screenshots and the recent-apps preview are blocked while the subscription link or a
  connection's configuration is on screen.
- Errors no screen handled are logged in test builds instead of ending the app, and a screen that
  fails to draw shows an icon in releases instead of a red error page.
- Android release APKs are obfuscated. A release build with no release key now stops with an
  error instead of quietly signing with the debug key; CI opts in to debug signing for its
  to-be-signed APKs.
- New server picker: Fastest at the top picks the best server and protocol when you connect,
  from a quick test of every server and what has worked on this device; it stays on that server
  until you connect again. Every location shows its country's flag and one name in your language
  (servers named after a country and after its city both show the country; relays show both ends),
  with signal bars and the round trip. Long lists get a search field; protocols sit under Advanced.
- Home says Off once, without the amber dot, and shows the place it will connect to in the middle
  of the screen.
- Advanced settings: Tests at once sets how many servers or configs a test checks together
  (1-32, 8 by default), as in v2rayNG.
- Appearance: a colour wheel beside the accent presets. Any colour can be picked; it is adjusted
  just enough to keep text readable in light and dark themes. Lime is the new default accent.
- WARP: Connection details show the exit country and address while connected through WARP, and
  Leave outside Iran can pick Psiphon's exit country (Automatic by default).
- Windows and Linux: after sleep the app could show Off over a VPN that was still connected, and
  could not pick it back up. A moment's adapter reading no longer ends a tunnel whose engine still
  runs, a failed check is not read as the tunnel gone, and a tunnel the app does end is stopped,
  never left running under Off.
- Windows: the tray icon opens the window again after the computer has slept; it brings the
  window forward the way opening the app from its icon does.
- The server list names each server once: the line under its name says how many protocols it
  has, not its internal code.
- Asking for an account on a server that has closed requests says so, in every language, instead
  of a generic refusal.
- Picking another protocol or server while connected now switches to it: the app disconnects
  and connects with the new choice. It used to keep the old connection running.
- Android: server and protocol tests run while connected (Xray and Hysteria2), as in v2rayNG: the
  app's own traffic stays out of its tunnel, so the figures are still the direct ones. Over
  WireGuard, and on Windows and Linux, the test still asks to disconnect first.
- Automatic connects to a server whose own exit cannot reach YouTube (one inside Iran) instead of
  trying every protocol and saying the network blocks them: it settles on a protocol that moves data.
- Windows: clicking the tray icon, or Open in its menu, opens the window again; after the
  window was closed to the tray it did nothing. The tray menu follows the app's language, and
  the app always ends when its window is gone (one was found idle with no window, so every
  later launch did nothing).
- Connecting to a server far from the control plane no longer fails with "An Xray operation is
  already in progress": when the server is still setting the connection up, the app waits for it.
- Test builds (`NEBULA_DEBUG_LOGS=true`) log every API call, each connect step and all engines
  (Xray, Hysteria2, tun2socks) at their most verbose.
- The DNS tunnel is offered on every server that has one, not only on one server.
- Connecting to a server far from the control plane no longer fails with "An Xray
  operation is already in progress": the app's second route got that answer while the first was
  still being served, took it, and dropped the one that worked. It now waits for the first.
- Connect with no server chosen yet opens the server list; the button looked ready and did
  nothing.
- Linux: when no administrator password window can appear (no polkit agent, as on some minimal
  desktops and WSL), connecting stops after two minutes and says so, instead of waiting for good
  and leaving a `pkexec` behind on every try.
- The server address can be typed as a plain name (`vpn.example.org`): the app adds `https://`
  and, with no port typed, tries 443 and then the installer's API ports (8444, 8445).
- The line under a sign-in screen's title is a plain sentence in every look; in the minimal look
  it was small capitals in mono and hard to read.
- The DNS tunnel connects in about half the time: a connect tests its resolvers once each
  with a short timeout, as the resolver scan does, instead of waiting ~45 s on slow ones.
- "Block ads" in Settings (Routing) blocks ads and trackers on every server and protocol;
  the servers' separate "(Ad-block)" profiles are no longer listed. Someone who had picked
  one finds the switch already on.
- In-app updates (Android and Windows): tapping the update row downloads the release,
  checks `SHA256SUMS.txt.sig` against the release key built into the app and the
  file's hash against that list, then opens the system installer. A file that does
  not check is deleted and never installed. Linux still opens the release page.
- A saved credential the server has revoked no longer keeps a protocol from connecting:
  when it fails the start itself (Hysteria2 logs in as it starts), the app asks the server
  for a fresh one and tries again once.
- WireGuard connects from the peer the phone already holds, as an Xray connect starts
  from its saved credential: no request to the server first. A saved peer that does
  not answer is dropped and a fresh one asked for, once. Disconnect no longer gives
  the peer back; sign-out, an admin, or the account running out removes it.
- A protocol that did not answer its test reads "no answer" in the server list, instead of
  "-1 ms".
- Linux: when the VPN's root helper is ended outright, the tunnel is undone at once, and the
  kill switch's block stays until the app disconnects or closes. Before, the engine kept
  running with the tunnel's routes in place: the computer lost its connection, a restarted app
  showed "Protected", and connecting again failed.

### Admin panel
- Settings shows one section at a time, picked from a list that stays in reach: beside the section on a wide screen, in a row under the header on a phone or laptop.
- Each server has one health badge, the worst of its agent, Xray and WireGuard checks, which opens to show each; the three columns side by side made the Servers table too wide for a laptop.
- The menu is in groups (People, Servers, Activity, Settings) and lists the Servers pages (Relays, DNS records, Subscription links, CDN and web hosts) that were reached only from a row of buttons on the Servers page; "Server health" is called Servers everywhere.
- Tables fit their page at every width: a table too wide for its box shows each row as a block of labelled lines instead of running past the edge (as the Servers, audit-log and email tables did on laptops). The Overview numbers sit two across on a phone and four on a laptop; on touch screens menu links and buttons are at least 44 px tall, and a tapped row or button no longer stays highlighted.
- The Servers page loads again: since the DNS tunnel gained StormDNS and Soar, it showed "Server health could not be loaded" whenever a server existed.
- The panel opens in Liquid glass with the violet accent, as the website does. Its background
  glows now take their colour from the chosen accent, as in the app. A look picked under
  Appearance is kept.
- Servers > Manage > DNS tunnel has a name field and a status check for each engine
  (CottenDNS, StormDNS, Soar).
- Pages that show the pending account requests ask the API once per page, not twice (the menu
  badge and the page now share the answer).
- Servers, Manage: a Country field (two letters, such as DE) sets the flag the apps show for the
  server; empty lets the apps read the place from its name again.
- A server's Protocols page sets post-quantum key exchange for HTTPS (Auto,
  On, Off) and shows whether it is in use.
- The admin email (`NEBULA_ADMIN_EMAIL`) can be changed under Settings > Admin email, owners
  only. Every running server gives it to certbot for certificate notices and keeps it for the
  next installer run; the page names any server that was busy, unreachable or too old. The
  address administrators sign in with is not changed by it.
- Who may open the admin panel and admin API (`NEBULA_ADMIN_ALLOW`) can be changed under
  Settings > Panel access, owners only. A list that leaves out the address asking is refused, so
  the change cannot lock its own admin out; `sudo NEBULA_ADMIN_ALLOW=any ./install.sh --configure`
  still reopens it on the server.
- A joined server's DNS upstreams (where its resolver asks, `NEBULA_DNS_UPSTREAMS`) can be
  changed on its Protocols page, owners only. Upstreams go by IP address (`https://1.1.1.1/dns-query`,
  `tcp://1.1.1.1:53`); the server restarts its resolver with them and puts the old ones back if it
  does not start.
- Each server's protocols can be changed in the admin panel (Server health, Protocols), owners
  only: which are on, their ports, the WireGuard port and Hysteria2's hop range. The server
  applies the change itself with its installer and the page says whether it worked; protocols
  turned on or off are offered or withdrawn within a minute, on joined servers too. XHTTP's port, the
  first server's gRPC port and the ports of relayed protocols stay as they are.
- Settings: every setting is one card with the same intro, one form column and its buttons
  below; links at the top jump to each section; checkboxes sit beside their labels.
- Save stays pressable while a form is incomplete and says what is missing beside each field;
  a disabled button looks neutral in every theme instead of a faded accent.
- Form fields announce their errors to screen readers and link their hints to the input. The
  admin lint runs the full accessibility rule set (`eslint-plugin-jsx-a11y`).
- On a phone, tables (Users, Servers, Security, DNS records and the rest) show each row as
  labelled lines instead of cutting off columns; DNS records and CDN and web hosts no longer
  run wider than the screen.
- Overview's "Needs attention" counts servers of one kind on one line ("56 servers
  unreachable") with their names behind it.
- Overview and Security show at once; the server checks fill in when they arrive instead of
  holding the whole page.
- The Cloudflare token can be saved and replaced in the admin panel (Server health > DNS
  records), owners only. It is tried at Cloudflare first, which names the domains it can manage,
  then stored encrypted and used instead of the one given to the installer.
- Off-site backups can be set under Settings > Backups: any S3-compatible bucket (Backblaze B2,
  AWS S3, Cloudflare R2, ...) or none, with the last backup and the last copy that reached the
  bucket. It overrides the installer's choice; the secret key is stored encrypted. The installer
  now always installs the uploader, so a bucket can be chosen later.
- Alerts can be set under Settings > Alerts: where they are emailed (or off) and the daily
  traffic limit per server. Alerts go out with the email settings saved in the panel.
- Joined servers' security checks (an open door for strangers, traffic over the limit) now
  reach the alert email: the control plane collects them on its 20-minute check, with a
  warning when a server's check has stopped running. Before, only failed services and
  unreachable servers were reported for them, and their security checks never ran: joined
  servers now run them every 20 minutes (`nebula-security-check.timer`).
- The health check can read the Xray config again, so its open-door check runs: the unit's empty
  capability set kept even root out of the agent's files. It now keeps read-only access
  (`CAP_DAC_READ_SEARCH`).
- Email can be set up and changed under Settings > Email: SMTP or Resend, the sender, and a
  test email whose result the page shows. Saved there, it replaces the installer's choice; the
  password or API key is stored encrypted (AES-256-GCM under a new key file,
  `settings_encryption_key`, which `install.sh` creates) and never shown again. Owners only.
- Relays no longer carry REALITY unless it is turned on for the relay (Server health > Relays,
  with a warning): through a relay, every stranger who finds a REALITY port costs the relay
  server traffic. Existing relays lose their REALITY ports when upgraded.
- Settings: "DNS tunnel for new servers", on by default.
- New Settings page (owners): close or reopen account requests, and set the device limit new
  accounts get. Both used to need the server's environment file, and requests could not be closed
  at all. Each change asks for a fresh code and is in the audit log.
- Permissions no longer lists each protocol's "(Ad-block)" copy as a protocol of its own: the
  apps block ads with their own "Block ads" setting, and a copy is allowed wherever its protocol
  is, so older apps that still ask for one keep working.
- Server health → DNS records (and `nebula-api dns-records`) lists every DNS record the deployment
  needs (panel and API, each server's name, the CDN names, the DNS tunnels) and whether the public
  DNS has it right. A DNS tunnel's delegation is now read from the parent zone, so a working one
  no longer shows "no NS record yet".
- With a Cloudflare API token, DNS records has "Fix them at Cloudflare": it creates or corrects
  each missing or wrong record (asks for a fresh sign-in code; each change is in the audit log).
  `nebula-api dns-records --apply` does the same from the server.
- Servers → Manage → DNS tunnel: give a server DNS tunnel names; the dialog lists the
  DNS records to add (with a copy button) and checks that they work. Also
  `nebula-api set-dns-tunnel`.
- Admins page (owners only): add an admin with a one-time password, change a role
  (owner, operator, auditor), disable or re-enable, and see or end their sessions.
  Each change needs a fresh code and is audited. You cannot change or disable
  yourself there, so a deployment always keeps an owner.
- Passkeys: add one on the Security page (fingerprint, face or a security key), then
  sign in with it in place of the 6-digit code. Changes that need a fresh code still
  ask for the code. Needs a current browser.

### Servers
- A server that joins gets its DNS tunnels as soon as its agent answers, instead of at the next
  sweep up to fifteen minutes later.
- `install.sh --update` names the installed version by its release tag; it could name a
  component's tag (such as the Soar bridge) instead.
- The weekly history prune no longer times out. Deleting an old agent operation made
  PostgreSQL scan every reconciliation record for a reference to it. The column now has an
  index, built without locking the table.
- The DNS tunnel has three engines: CottenDNS, StormDNS and Soar. Each has its own name and
  key. A router (CottenRouter) on port 53 passes each query unchanged to the engine that owns
  the name. The engines listen on loopback and reach only the VLESS Encryption inbound. Soar
  runs through Nebula's own bridge, because upstream's server would dial any address a client
  asks for. `install.sh` installs and pins all of them, and an existing CottenDNS on port 53
  moves behind the router. `nebula-api set-dns-tunnel --engine`. Migration `20261213_0037`.
- `install.sh`, `backup.sh` and the relay scripts: checks that piped a command into
  `grep -q` or `grep -m1` could fail at random under `pipefail`, when grep stopped reading
  early. A reinstall could then skip seeding the direct and Shadowsocks-2022 protocols, or fetch
  dnsproxy and a certificate again when they were current; a relay could misread whether ufw is
  on.
- REALITY ports block a connection without a user's key: it reaches the camouflage
  site at 1 byte a second from its first byte, where it used to get 32 KB first.
  The health check now reports a fallback that lets bytes through.
- A new subscription link starts building its connections when it is made, and fetches meanwhile
  wait on that one build rather than starting their own. The first build of a new link applies a
  credential per protocol on every server and took a minute or more, past the 15 s v2rayNG waits,
  so the first refresh of a new link failed; a fetch that gives up leaves the build running.
- A fetch of a link whose build is still under way waits at most 10 s, then answers with the
  links ready so far (not cached), so an app's first refresh has servers and the next one has all.
- Servers have a country (migration 0036), sent with the server list as `country`, and for a relay
  the country it is entered in as `via_country`. A server enrolling sends it: `NEBULA_COUNTRY`, or
  where Cloudflare places the server's address. Existing servers have none until it is set in the
  panel.
- Devices can register as `linux`; Linux desktops registered as `windows` before, and the ones
  named so are moved over (migration 0036).
- nginx offers the hybrid post-quantum group X25519MLKEM768 where its OpenSSL
  supports it (`NEBULA_TLS_PQ`, default auto). WireGuard peers carry a
  preshared key (migration 0035); reconciliation repairs a missing one.
- Ubuntu 26.04: `install.sh` allows `wg` to read its configs under AppArmor
  and rebuilds the agent's environment when the system Python changes.
- The API writes an access log: one JSON line per request with method, route template, status,
  duration and request id (also sent back as `X-Request-ID`). Paths appear only as their route
  template, so a subscription secret never reaches a log; no bodies, headers or addresses.
  `NEBULA_LOG_LEVEL` now applies (it was read and ignored); health probes log at DEBUG. An
  unhandled error's log line no longer carries the raw path.
- Every admin route needs a signed-in admin at the router, before its own role and step-up
  checks, so a new route that forgets its check is still closed; a test calls each one without
  a session and expects 401.
- Audit log and email delivery pages keep one order for rows with the same time, so paging
  neither repeats nor skips one.
- The API's database tests run in a throwaway database instead of the configured one.
- Subscription links answer in seconds. A link listed every protocol on every server and applied
  each credential on its server again, one after another; a fetch took minutes and apps gave up.
  Credentials already active are now read back as they are, and only missing ones go to a server,
  all servers at once. Migration 0034 keeps what each server last told clients of a protocol.
- CDN routes are set in the panel (Server health, CDN and web hosts) instead of by editing the
  server's settings file: Cloudflare names, any other CDN's names, web hosts such as Vercel or
  Netlify, Cloudflare's ECH and which servers the names reach. The page shows the origin to point
  them at, with a ready `vercel.json` and Netlify `_redirects`. Saved values apply at once, and
  every name reaches installed apps as a route on their next request. The installer takes the same
  values (`NEBULA_OTHER_CDN_HOSTS`, `NEBULA_FRONT_HOSTS`, `NEBULA_CDN_ECH`).
- Cloudflare's ECH is no longer handed out with another CDN's names, where it cannot work.
- The panel's Subscription links choice can be saved: the database refused every value.
- Security: nobody without a user's key can spend a server's traffic any more.
  - REALITY handed every connection without a key to its camouflage site with no limit, so
    the server worked as an open relay to that site's CDN (scanners publish such servers as
    "clean IPs"). Such a connection now gets the site's handshake and then 1 byte a second.
  - Hysteria2's masquerade proxied a real website to anyone without a password; it is now a
    fixed "Not Found" page served by the server itself. `NEBULA_XRAY_HYSTERIA_MASQUERADE_URL`
    is ignored.
  - The installer asks whether to turn SSH password login off (default no; `NEBULA_SSH_KEY_ONLY`
    answers ahead). It does so only when the login running it used a key, or after making a new
    key, showing it once and waiting until the operator has saved it, so nobody is locked out.
  - The health check mails a problem when a REALITY inbound has no fallback limit or a
    Hysteria2 masquerade proxies a site (in Nebula's configs or a hand-made Xray or Hysteria
    on the same server), when SSH accepts passwords, and when the server moves more than
    `NEBULA_ALERT_TRAFFIC_GB_PER_DAY` (300 by default, 0 is off) in and out over a day.
- A server without IPv6 no longer hands its clients IPv6 addresses: they tried those first through
  the tunnel and failed (curl at once, browsers after a slow fallback). The installer checks on
  every run and turns IPv6 answers off where the server cannot reach IPv6.
- A server inside Iran has a working resolver again: DNS over HTTPS to 1.1.1.1, 8.8.8.8 and
  9.9.9.9 is reset there, so every lookup failed. Its resolver now also asks them over TCP, which
  answers truthfully (plain UDP answers are forged). The installer updates the old default;
  `NEBULA_DNS_UPSTREAMS` sets another list.
- A new server's DNS tunnel is named `t1`, `t2`... (the first free one) beside the API's name.
  The longer `t-<server>` names left the client no room in a query, and it failed to connect.
- Every new server, joined or first, gets a DNS tunnel of its own (`t-<code>` beside the API's
  name) and so offers every protocol from the start; with a Cloudflare token its records are made
  too. Off with `NEBULA_DNS_TUNNEL=off` or in the panel's Settings. Existing servers keep what they
  have (`nebula-api set-dns-tunnel --default` gives one the default). A joined server's name in the
  apps starts with a capital letter. Needs the database migration (`migrate`).
- The reconciliation sweep no longer fails when a device connects to a server while the sweep
  is repairing the same device (common right after a server joins): it leaves that device to
  the connect and reports it as busy, so no alert is mailed for it.
- Problems on any server are mailed without setup: `install.sh` turns alerts on for the first
  server (to the admin email, through Resend or the deployment's own SMTP server;
  `NEBULA_ALERT_EMAIL` for another address or `off`) and installs the health check. Joined servers,
  which hold no mail credentials, are covered from the first: it asks the control plane which of
  them do not answer or have failed units (`nebula-api server-problems`).
- With a Cloudflare token the whole CDN route is made for you: a first install gets `cdn-<name>.<zone>`
  (on the certificate, in nginx, in the routes apps learn; `NEBULA_CDN_NAME` for another or `off`),
  and the panel, `nebula-api dns-records --apply` and the installer set up its Origin Rules, the
  SSL Strict rule and WebSocket at Cloudflare. The mail domain's DMARC record is added when missing.
- A reinstall on a server whose firewall is already on no longer fails at the certificate: port 80
  is opened before the check.
- The health check no longer reports "has never fired" for timers on a fresh install, and reads
  timers right on servers not set to UTC (every timer read as "not understood" there).
- `install.sh` refuses an option it does not know (a typo used to run a full install) and
  lists its options with `--help`. Uninstalling a joined server reminds you to set it Out of
  service in the panel.
- `install.sh --restore` no longer leaves a typed backup key, or the decrypted backup, on the
  server when the key does not fit or a later step fails.
- `install.sh` takes `NEBULA_CLOUDFLARE_DNS_TOKEN` (Zone:Read and DNS:Edit): the token is kept in
  the secrets folder and the first server's install creates its own DNS records with it, instead of
  waiting for them to be made by hand. See `docs/runbooks/dns-records.md`.
- With that token, a server added with Add server gets its name made too: the join command
  names it, and its install asks the control plane for its A record with the join token (only
  that name, only at the address it calls from).
- An administrator's authenticator secret that cannot be decrypted (a replaced or missing MFA key
  file) is now logged as such, instead of every code just being refused.
- Hysteria2 port hopping is an `install.sh` answer on any run:
  `NEBULA_XRAY_HYSTERIA_HOP_PORTS=20000-50000` turns it on for an existing server, an empty value
  turns it off; no more editing `agent.env` and `before.rules` by hand.
- `install.sh` makes the relay report token itself (`NEBULA_RELAY_REPORT_TOKEN`, kept on later
  runs), so relays report that they are up without any hand setup; the relay runbook's manual
  steps are gone.
- Apps that cannot reach GitHub learn about new releases from the control plane without any
  server step: it asks GitHub which release is marked Latest (at most once an hour). A version in
  `NEBULA_CLIENT_LATEST_VERSION` still overrides it; remove that line to use the lookup.
- A relay forwards Shadowsocks-2022 over UDP as well as TCP, so UDP apps (calls, games, QUIC)
  work through it.
- `install.sh --update` on a server already past the newest release (a checkout of main) says
  there is nothing newer instead of failing, so the daily update no longer shows as failed.
- Firewall reloads no longer stack copies of Nebula's NAT rules, and an old Hysteria2 port-hop
  rule left by an earlier install no longer stays live beside the new one (it sent Hysteria2 to a
  port nothing listened on until a reboot). The hop rule now follows a moved Hysteria2 port.
- The installer's DNS check gives up on DNS over HTTPS after 8 seconds and uses the system
  resolver; where DoH is filtered it could hang for up to 40 minutes.
- A joined server rebuilt with `NEBULA_XRAY_PUBLIC_PORT=8445` also keeps Hysteria2 off UDP 443
  (on 8450), so a relay on it that forwards 443 is applied again.
- A relay server rebuilt from scratch gets its relays back at the next reconcile sweep
  (`nebula-api push-relays`, every 15 minutes) instead of waiting for someone to add them
  again; a relay that has not changed is not applied again.
- Every server gets the DNS tunnel's server; it runs once the server has names, on port 53
  when nothing else uses it. A tunnel set up before moves to the control plane with its
  key on the next installer run.
- Turning a protocol off now revokes its clients at the next reconcile sweep, instead of
  leaving them to fail the sweep (and alert) every 15 minutes.
- A relay's server can be disabled as an exit and keep relaying: the usage poll still
  asks a disabled relay server for its relay check (and nothing else), and Server health
  shows it as "Disabled (relay only)".
- The DNS tunnel's server side (plan 10): `install.sh` sets up a pinned CottenDNS behind
  the port-53 router when given `NEBULA_COTTENDNS_DOMAIN`, forwarding only to the VLESS
  Encryption inbound with AES-256-GCM; the agent renders its config; signed-in apps read
  the name, key and server from `GET /v1/dns-tunnel/`. Off until the operator adds the
  router rule and DNS records (`docs/runbooks/dns-tunnel.md`). The app side follows.
- An offline server bundle for each release (`nebula-vpn-vX-server-linux-amd64.tar.gz`):
  the source, every image, the pinned Xray, Hysteria2 and dnsproxy, and the agent's
  wheels, signed with the other release files. `install.sh --bundle <file>` checks the
  signature and installs without Docker Hub, GitHub or PyPI
  (`docs/runbooks/offline-bundle.md`).
- Hysteria2 clients use the server's resolver too (their lookups had left the server in
  plain text, forged in Iran): the API hands them the DNS address, Hysteria2 lets it
  through, and the host sends it to the resolver.
- Hysteria2 looks names up through the server's own resolver where it has one, not plain
  8.8.8.8: on some networks that was forged, and Hysteria2 carried nothing.
- WireGuard clients of a joined server ask its own resolver (the tunnel's gateway, port
  53 redirected to it, wg0 only) instead of plain 1.1.1.1, which inside Iran is forged.
- Every server gets its own resolver for the tunnels' DNS: `install.sh --join` sets up
  `dnsproxy` (DNS over HTTPS by address, no query log), and the API hands out the
  resolver address only for servers whose agent reports it answering. Joined servers
  had every lookup through them blackholed.
- A relay lists its protocols in the order `NEBULA_RELAYS` gives them, so the fastest
  through it comes first.
- DNS inside tunnels works again on servers with Xray 26.10: its default policy blocked
  the redirect to the server's own resolver, so pages did not load and the app kept
  reconnecting. The agent now allows exactly that target.
- A device's server list names the relays of the servers it holds a credential on, so the
  app no longer ends a relay tunnel with "Your access to this server has ended".
- Relays: a joined server can forward chosen ports to another server, and the app
  lists it as a server of its own ("Main server via relay") with the device's existing
  credential on the exit. Forwarded by the kernel, never logged; listed as under
  maintenance while the relay cannot reach the exit. Off until the operator sets it up
  (`docs/runbooks/relay.md`).
- New installs also answer on port 443: the panel, API and XHTTP on TCP 443 (nginx picks
  the site by name, so rate limits and the admin allowlist still see real addresses),
  Hysteria2 on UDP 443. The old ports stay open and listed after the 443 ones. Existing
  servers keep their ports until the operator turns it on (`docs/runbooks/port-443.md`).
- VLESS + REALITY (Vision on raw TCP, and XHTTP): no domain or certificate needed; a
  probe without the key sees another site's TLS. Off until the operator turns it on with
  `install.sh --configure` (`docs/runbooks/vless-reality.md`). The apps read it from the
  server as they already read REALITY links.
- Backup routes per account: with `NEBULA_API_ROUTES_PER_ACCOUNT=k` each account is told
  only k of the API's routes (a stable share that keeps the route it asked through), so
  one leaked account does not give away every route. Unset, everyone gets all, as before.
- Hysteria2 port hopping: new installs also answer Hysteria2 on UDP 20000-50000,
  and the apps move between those ports every 30 s, so one blocked port does not end
  the connection. Existing servers are unchanged until the operator turns it on
  (`docs/runbooks/hysteria-port-hopping.md`).

## 0.1.34 — 2026-11-03

### Apps
- Disconnect is instant: Off as soon as the tunnel is down, the server told after. The
  checks after a connect run together ("Protected" in about half the time), and the
  main button presses in, ticks and ignores an accidental second tap.
- Your links and subscriptions read `vmess://` links (WebSocket, XHTTP, gRPC or raw TCP,
  with or without TLS, and raw TCP dressed as HTTP), and VLESS Encryption links. A
  subscription that skipped 9 of its links now skips none of the kinds Xray can run.
- Account: change your password, or delete your account. Deletion removes everything
  that names you, and your VPN access on every server; see docs/privacy.md.
- Releases are built on GitHub from the release tag, with build attestations
  (`gh attestation verify <file> -R Parsabrg/nebula-vpn`); APKs and the manifest are still
  signed by the maintainer.
- Signing in tells the phone's password manager it worked, so it offers to save the
  password, or to update a saved one that changed; a refused password is never saved.
- A refused token refresh (rate limit, server busy) no longer disconnects the VPN (#20).

### Servers
- Admin panel: buttons and tiles press in under the pointer, and a menu link marks itself
  at once while its page loads, so no click looks lost.
- Admin panel: Server health and Security no longer wait for the servers' agents before
  showing; Server health fills each card in when its agent answers, and again every
  30 seconds.
- Faster control plane: calls to a server's agent reuse one kept-alive connection instead
  of a new TLS handshake each (about a second each to a distant server), and the panel and API
  are served over HTTP/2. Update the agents before the API (the agent keeps idle
  connections 120 s, the API 60 s).
- Admin panel: "All 20 protocols" instead of twenty chips, deleted accounts named as such in
  the audit log, and the user page's Grant all / Assign all show that they are working.
- Admin panel polish: one protocol picker on Permissions, protocols as chips, a user's
  actions in one row, and a tidier account summary.
- Admins change their own password (every other session of theirs is signed out) and
  move to a new authenticator (the old one works until the new one is confirmed) from
  Security. Needs migration 0020, applied by the deploy.
- Security no longer says reconciliation is clean while a server's agent cannot be
  reached; it names the server instead.
- Admin panel: Permissions shows one row per user, with the protocols they can use.
- Server health reloads its reconciliation history by itself after "Run reconciliation
  now" or "Check again".
- Admin panel: give every user a server (from its card on Server health) or a protocol
  (from Permissions) in one step.
- Admin panel: a pending request whose email or username an existing account already has
  is marked in the list, before Approve would refuse it.
- Admin panel: correct a user's email or username from their page. A refusal after the
  authenticator code is asked for now shows its reason instead of vanishing.
- Admin panel: after approving or rejecting, a note above the list says what was done
  (the row itself leaves the list).
- Admin panel: delete a user (the same strict deletion as the app's own) and send an
  account's activation email again, from the user's page.
- Audit log names who and what: the admin's or user's email, the server's or device's
  name, instead of an id.
- Admin authenticator setup shows a QR code to scan, beside the key.
- Admin panel: signing in again returns to the page you were opening; expiry has
  +1 month, +3 months and +1 year; the pairing link has a Copy button; refusing or
  removing confirms with a red button; the reject note is labelled as admin-only.
- Admin panel speaks plainly: states, audit events, email templates and every filter
  show words instead of codes; audit rows link to the user or server they are about.
- Admin panel redesign to match the app: its dark palette and Geist type, a menu that
  marks the page you are on, and tables that turn into cards on a phone.
- Admin panel fixes from a full sweep: times show in your own time zone (labelled) with
  no browser error; the user page's one-click fixes ask for the authenticator code;
  Security flags a missing backup and an old agent certificate and lists the
  control-plane CA; "All in sync" no longer shows beside an unreachable agent; a
  proper not-found page.
- The agent's Xray config sets the outbound's IPv4-only resolving in `sockopt`, where
  Xray 26.10 wants it (no deprecation warning; same behaviour).
- `infrastructure/check-protocols.py` proves every protocol a server offers carries
  traffic; the install test runs it after every fresh install.
- Enrolment sends the server's WireGuard range: before, no enrolled server had one,
  and WireGuard on it could give no device an address.
- Admin panel: an action refused because the session is no longer accepted signs out and
  opens the sign-in page, instead of leaving pages whose buttons all fail.
- Approving an account request whose email or username is taken says so (409) instead of
  failing, and a server error no longer leaves the admin panel refusing every later
  action as "session ended".
- Agents trust a CA of the control plane's own, which signs nothing else: no server's
  certificate, old ones included, can call another server's agent. New installs use it
  from the start; existing ones move over with `docs/runbooks/agent-certificates.md`.
- Prometheus metrics for the API and the agent on the server's loopback, and a Grafana
  dashboard (`docs/runbooks/metrics.md`).
- Audit log export as a hash chain (panel: Audit log → Export); `nebula-api audit-verify`
  checks an export, and that a later one still contains an earlier one unchanged.
- `NEBULA_ADMIN_ALLOW` limits the admin panel and admin API to listed addresses.
- `sudo ./install.sh --update` moves a server to the newest release tag, never
  backwards, and shows what changed.
- Login and password-reset limits fit many users behind one shared address (#21).
- Fresh installs: WireGuard clients reach the internet (#22); paths, gRPC name and
  Hysteria2 decoy differ per install (#24); fail2ban, automatic security updates
  and swap (#25); the backup key leaves the server and off-site backups are
  offered (#26).
- Agent certificates are for server use only, the control plane's for client use (#23).
- Admin panel: Content-Security-Policy and Permissions-Policy (#27).
- Xray 26.10.21 on servers (26.9.30 was a pre-release); a rerun of `install.sh` upgrades
  an older Xray and never replaces a newer one. WireGuard range set at install, /20 by
  default (#29).

## 0.1.33 — 2026-10-30

The first release from this repository.

- Stalled connections are caught in about 20 seconds by a small real download.
- Protocol test with download speed on Windows and Linux.
- Several servers on one account work side by side.

Releases up to 0.1.32 came from the private development repository.
