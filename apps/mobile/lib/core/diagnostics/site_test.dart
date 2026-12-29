import 'dart:async';
import 'dart:convert';
import 'dart:io';

enum SiteAnswer {
  opens,

  /// It answered, and does not serve the country the connection leaves from.
  refusesLocation,

  /// No answer, or one whose certificate is not the site's.
  closed,
}

/// A site to ask, and how its answer reads when it refuses the location. The
/// answers were compared between an address it serves and one it does not.
class SiteCheck {
  const SiteCheck(this.name, this.url, {this.refused});

  final String name;
  final String url;
  final bool Function(int status, String body)? refused;
}

bool _refusedByGemini(int status, String _) => status == 403;

// Without a key the answer is 401 where it is served. A 403 alone may be a
// passing check of the address.
bool _refusedByClaude(int status, String body) =>
    status == 403 && body.contains('"forbidden"');

// The page is the same everywhere and only signing in is refused, so this
// goes by the country it sees.
// ponytail: a short fixed list; a country missing here reads as open.
bool _refusedByChatGpt(int _, String body) =>
    RegExp(r'^loc=(CN|CU|HK|IR|KP|RU)\s*$', multiLine: true).hasMatch(body);

const List<SiteCheck> kSiteChecks = <SiteCheck>[
  SiteCheck('YouTube', 'https://www.youtube.com/generate_204'),
  SiteCheck('Telegram Web', 'https://web.telegram.org/'),
  SiteCheck('Instagram', 'https://www.instagram.com/'),
  SiteCheck('WhatsApp Web', 'https://web.whatsapp.com/'),
  SiteCheck('X', 'https://x.com/'),
  SiteCheck(
    'ChatGPT',
    'https://chatgpt.com/cdn-cgi/trace',
    refused: _refusedByChatGpt,
  ),
  SiteCheck(
    'Claude',
    'https://api.anthropic.com/v1/models',
    refused: _refusedByClaude,
  ),
  SiteCheck('Gemini', 'https://gemini.google.com/', refused: _refusedByGemini),
];

/// Which of [sites] answer over the connection as it is, VPN on or off.
class SiteTest {
  const SiteTest({
    this.sites = kSiteChecks,
    this.limit = const Duration(seconds: 8),
    this.proxy,
  });

  final List<SiteCheck> sites;
  final Duration limit;

  /// See SpeedTest.proxy.
  final String? proxy;

  /// All at once: one that never answers does not hold up the others.
  Future<Map<String, SiteAnswer>> run() async =>
      Map<String, SiteAnswer>.fromEntries(
        await Future.wait(<Future<MapEntry<String, SiteAnswer>>>[
          for (final SiteCheck site in sites)
            () async {
              // A second try: one lost packet is not a blocked site.
              final SiteAnswer answer =
                  await _ask(site) ?? await _ask(site) ?? SiteAnswer.closed;
              return MapEntry<String, SiteAnswer>(site.name, answer);
            }(),
        ]),
      );

  Future<SiteAnswer?> _ask(SiteCheck site) async {
    final HttpClient client = HttpClient()..connectionTimeout = limit;
    final String? through = proxy;
    if (through != null) {
      client.findProxy = (Uri _) => through;
    }
    try {
      return await () async {
        final HttpClientRequest request = await client.getUrl(
          Uri.parse(site.url),
        );
        request.followRedirects = false;
        final HttpClientResponse response = await request.close();
        if (response.statusCode >= 500) {
          return null;
        }
        final bool Function(int, String)? refused = site.refused;
        if (refused == null) {
          return SiteAnswer.opens;
        }
        // The start says enough, and a page can be megabytes.
        final List<int> start = <int>[];
        await for (final List<int> chunk in response) {
          start.addAll(chunk);
          if (start.length >= 4096) {
            break;
          }
        }
        return refused(
              response.statusCode,
              utf8.decode(start, allowMalformed: true),
            )
            ? SiteAnswer.refusesLocation
            : SiteAnswer.opens;
      }().timeout(limit);
    } on Object {
      return null;
    } finally {
      client.close(force: true);
    }
  }
}
