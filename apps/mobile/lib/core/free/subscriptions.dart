import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../servers/profile_link.dart';
import '../servers/xray_json.dart';

/// Subscriptions somebody added in free mode: an HTTPS address that serves a
/// list of connection links, as v2rayNG and its kind read them. Only ones the
/// person chose -- the app ships none -- and nothing about them is sent
/// anywhere but to the address itself.
///
/// The list is untrusted input. It is read within limits, each link goes
/// through the same strict reader as one pasted by hand, and a fetch that
/// fails or comes back unreadable never replaces the last good copy.

/// Raised when the app learns to read links it left out before. A list kept
/// by an older reader is then asked for whole and at once: told "not
/// modified", it would stay without them.
const int _linkReader = 2;

/// What a provider says about a subscription beside its list, in the headers
/// most of them send: the data used and allowed in bytes, when it ends, a
/// name for it, and how many hours to leave between refreshes. Null for what
/// it does not say, or says without end.
typedef SubscriptionInfo = ({
  int? used,
  int? total,
  DateTime? ends,
  String? title,
  int? hours,
});

/// Reads those headers through [header], or null when there are none.
SubscriptionInfo? subscriptionInfo(String? Function(String name) header) {
  final Map<String, int> numbers = <String, int>{
    for (final RegExpMatch m in RegExp(
      r'(\w+)\s*=\s*(\d{1,18})',
    ).allMatches(header('subscription-userinfo') ?? ''))
      m[1]!.toLowerCase(): int.parse(m[2]!),
  };
  final int? up = numbers['upload'];
  final int? down = numbers['download'];
  final int total = numbers['total'] ?? 0;
  final int ends = numbers['expire'] ?? 0;
  String title = header('profile-title') ?? '';
  if (title.startsWith('base64:')) {
    title = _base64(title.substring(7)) ?? '';
  }
  // A stranger's text beside the app's own: one short line of it.
  title = title.replaceAll(RegExp(r'\p{C}', unicode: true), '').trim();
  title = String.fromCharCodes(title.runes.take(40));
  final int? hours = int.tryParse(
    (header('profile-update-interval') ?? '').trim(),
  );
  final SubscriptionInfo info = (
    used: up == null && down == null ? null : (up ?? 0) + (down ?? 0),
    total: total == 0 ? null : total,
    // Past the year 9999 it is a way to say never.
    ends: ends == 0 || ends > 253402300799
        ? null
        : DateTime.fromMillisecondsSinceEpoch(ends * 1000, isUtc: true),
    title: title.isEmpty ? null : title,
    hours: hours == null || hours < 1 ? null : min(hours, 7 * 24),
  );
  return info == (used: null, total: null, ends: null, title: null, hours: null)
      ? null
      : info;
}

/// What one subscription last gave, and how its fetching is going.
class Subscription {
  const Subscription({
    required this.url,
    this.links = const <String>[],
    this.skipped = const <String, int>{},
    this.fetchedAt,
    this.checkedAt,
    this.etag,
    this.lastModified,
    this.error,
    this.failures = 0,
    this.nextAt,
    this.label,
    this.info,
    this.off = false,
    this.filter,
  });

  factory Subscription.fromJson(Map<String, dynamic> json) {
    DateTime? at(String key) =>
        json[key] == null ? null : DateTime.tryParse(json[key] as String);
    final bool current = json['reader'] == _linkReader;
    return Subscription(
      url: json['url'] as String,
      links: (json['links'] as List<Object?>? ?? const <Object?>[])
          .whereType<String>()
          .toList(),
      skipped: (json['skipped'] as Map<String, dynamic>? ?? const {}).map(
        (String scheme, dynamic count) =>
            MapEntry<String, int>(scheme, count as int),
      ),
      fetchedAt: at('fetchedAt'),
      checkedAt: at('checkedAt'),
      etag: current ? json['etag'] as String? : null,
      lastModified: current ? json['lastModified'] as String? : null,
      error: json['error'] as String?,
      failures: json['failures'] as int? ?? 0,
      nextAt: current ? at('nextAt') : null,
      label: json['label'] as String?,
      off: json['off'] == true,
      filter: json['filter'] as String?,
      info: switch (json['info']) {
        final Map<String, dynamic> i => (
          used: i['used'] as int?,
          total: i['total'] as int?,
          ends: i['ends'] == null
              ? null
              : DateTime.tryParse(i['ends'] as String),
          title: i['title'] as String?,
          hours: i['hours'] as int?,
        ),
        _ => null,
      },
    );
  }

  final String url;

  /// The name the person gave it, or null for the host.
  final String? label;

  /// What its provider last said about it.
  final SubscriptionInfo? info;

  /// Kept, but neither listed nor fetched.
  final bool off;

  /// Words a connection's name must have to be listed, separated by commas;
  /// one with a minus leaves out the names that have it. Null for all.
  final String? filter;

  /// Whether [filter] lists a connection called [name].
  bool lists(String name) {
    final Iterable<String> words = (filter ?? '')
        .toLowerCase()
        .split(RegExp('[,;\u060C\u061B\u3001\uFF0C]'))
        .map((String word) => word.trim())
        .where((String word) => word.isNotEmpty && word != '-');
    final String inName = name.toLowerCase();
    final Iterable<String> wanted = words.where(
      (String word) => !word.startsWith('-'),
    );
    return (wanted.isEmpty || wanted.any(inName.contains)) &&
        !words.any(
          (String word) =>
              word.startsWith('-') && inName.contains(word.substring(1).trim()),
        );
  }

  /// The same, under [label] -- empty for none.
  Subscription withLabel(String? label) =>
      withChoices(label: label, filter: filter, off: off);

  /// The same list with what the person chose about it; empty text for none.
  Subscription withChoices({
    required String? label,
    required String? filter,
    required bool off,
  }) {
    String? given(String? text) =>
        text == null || text.trim().isEmpty ? null : text.trim();
    return Subscription(
      url: url,
      links: links,
      skipped: skipped,
      fetchedAt: fetchedAt,
      checkedAt: checkedAt,
      etag: etag,
      lastModified: lastModified,
      error: error,
      failures: failures,
      nextAt: nextAt,
      label: given(label),
      info: info,
      off: off,
      filter: given(filter),
    );
  }

  /// The last good list: links this app can connect with, as published.
  final List<String> links;

  /// Links left out, by scheme (`vmess`, `ss`, ...) or `unreadable`.
  final Map<String, int> skipped;

  /// When [links] last changed from a successful fetch.
  final DateTime? fetchedAt;

  /// When the address last answered, changed or not.
  final DateTime? checkedAt;
  final String? etag;
  final String? lastModified;

  /// The last attempt's failure, or null when it worked.
  SubscriptionError? get failure =>
      error == null ? null : SubscriptionError.values.asNameMap()[error];
  final String? error;

  /// Failures in a row, which space the retries out.
  final int failures;

  /// Not fetched again on its own before this.
  final DateTime? nextAt;

  /// What the person called it, else its provider, else the host.
  String get name => label ?? info?.title ?? Uri.tryParse(url)?.host ?? url;

  bool due(DateTime now) => nextAt == null || !now.isBefore(nextAt!);

  Map<String, dynamic> toJson() => <String, dynamic>{
    'url': url,
    'reader': _linkReader,
    'links': links,
    'skipped': skipped,
    if (fetchedAt != null) 'fetchedAt': fetchedAt!.toIso8601String(),
    if (checkedAt != null) 'checkedAt': checkedAt!.toIso8601String(),
    'etag': ?etag,
    'lastModified': ?lastModified,
    'error': ?error,
    'failures': failures,
    if (nextAt != null) 'nextAt': nextAt!.toIso8601String(),
    'label': ?label,
    if (off) 'off': true,
    'filter': ?filter,
    if (info case final SubscriptionInfo i)
      'info': <String, dynamic>{
        'used': ?i.used,
        'total': ?i.total,
        'ends': ?i.ends?.toIso8601String(),
        'title': ?i.title,
        'hours': ?i.hours,
      },
  };
}

enum SubscriptionError {
  /// Could not connect, or no answer in time.
  unreachable,

  /// Answered with an error status.
  refused,

  /// More than [maxDownloadBytes], or more than [maxDecodedBytes] decoded.
  tooLarge,

  /// Answered, but held no link this app can use.
  empty,
}

/// Lists in use run from a few kilobytes to a few hundred; past this it is
/// not a list a person can mean to use.
const int maxDownloadBytes = 2 * 1024 * 1024;
const int maxDecodedBytes = 4 * 1024 * 1024;

/// Usable links kept per subscription. A list longer than this is cut, not
/// refused: the rest of it still works.
const int maxLinksKept = 300;

/// Where a redirect from [at] to [location] leads, or null when it must not
/// be followed: after three hops, or anywhere but https when [requireHttps].
@visibleForTesting
Uri? redirectTarget(Uri at, String location, int hop, bool requireHttps) {
  final Uri next = at.resolve(location);
  if (hop >= 3 || (requireHttps && next.scheme != 'https')) {
    return null;
  }
  return next;
}

/// A few times a day: the lists change about that often, and their hosts
/// (GitHub's raw files, mostly) ask that they are not polled harder.
const Duration refreshInterval = Duration(hours: 6);
const Duration _maxBackoff = Duration(hours: 12);

/// Whether [text] is an address this app will fetch from: HTTPS only.
bool isSubscriptionAddress(String text) {
  final Uri? uri = Uri.tryParse(text.trim());
  return uri != null &&
      uri.scheme == 'https' &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty;
}

/// The links in a subscription body: plain lines, or the whole body (or
/// each line) in Base64 -- standard or URL-safe, padded or not, wrapped or
/// not. Anything else reads as no links.
List<String> decodeSubscription(String body) {
  final String text = body.trim();
  if (text.isEmpty) {
    return const <String>[];
  }
  // Some providers serve Xray JSON configs rather than links.
  if (looksLikeXrayJson(text)) {
    return linksFromXrayJson(text);
  }
  if (text.contains('://')) {
    return <String>[
      for (final String line in const LineSplitter().convert(text))
        if (line.trim().isNotEmpty)
          line.trim().contains('://')
              ? line.trim()
              : (_base64(line.trim()) ?? line.trim()),
    ];
  }
  final String? decoded = _base64(text);
  if (decoded == null || !decoded.contains('://')) {
    return const <String>[];
  }
  return decodeSubscription(decoded);
}

String? _base64(String text) {
  String compact = text.replaceAll(RegExp(r'\s'), '');
  compact = compact.replaceAll('-', '+').replaceAll('_', '/');
  compact = compact.padRight((compact.length + 3) ~/ 4 * 4, '=');
  try {
    return utf8.decode(base64.decode(compact), allowMalformed: true);
  } on FormatException {
    return null;
  }
}

/// The usable links in [lines] -- distinct, at most [maxLinksKept] -- and a
/// count of the rest by scheme.
({List<String> links, Map<String, int> skipped}) sortLinks(List<String> lines) {
  final List<String> links = <String>[];
  final Set<String> seen = <String>{};
  final Map<String, int> skipped = <String, int>{};
  for (final String line in lines) {
    if (parseLink(line) != null) {
      if (links.length < maxLinksKept && seen.add(line)) {
        links.add(line);
      }
      continue;
    }
    final int at = line.indexOf('://');
    final String scheme = at > 0 && at < 16
        ? line.substring(0, at).toLowerCase()
        : 'unreadable';
    skipped[scheme] = (skipped[scheme] ?? 0) + 1;
  }
  return (links: links, skipped: skipped);
}

/// Fetches one subscription. [requireHttps] is off only in tests, whose
/// stand-in server is plain HTTP on loopback.
class SubscriptionFetcher {
  SubscriptionFetcher({
    this.timeout = const Duration(seconds: 15),
    this.requireHttps = true,
    Random? random,
  }) : _random = random ?? Random();

  final Duration timeout;
  final bool requireHttps;
  final Random _random;

  /// [current] refreshed: new links when the list changed, the same ones
  /// when it did not or could not be read, and the next time to try.
  Future<Subscription> refresh(Subscription current, DateTime now) async {
    final Uri uri = Uri.parse(current.url);
    if (requireHttps && uri.scheme != 'https') {
      return _failed(current, SubscriptionError.refused, now);
    }
    final HttpClient client = HttpClient()..connectionTimeout = timeout;
    try {
      // Redirects followed here rather than by the client, which would
      // follow one to plain http: the list would then arrive unencrypted,
      // and anyone on the path could hand over servers of their choosing.
      Uri at = uri;
      HttpClientResponse response;
      for (int hop = 0; ; hop++) {
        final HttpClientRequest request = await client
            .getUrl(at)
            .timeout(timeout);
        request.followRedirects = false;
        if (current.links.isNotEmpty) {
          if (current.etag != null) {
            request.headers.set(HttpHeaders.ifNoneMatchHeader, current.etag!);
          }
          if (current.lastModified != null) {
            request.headers.set(
              HttpHeaders.ifModifiedSinceHeader,
              current.lastModified!,
            );
          }
        }
        response = await request.close().timeout(timeout);
        final String? location = response.headers.value(
          HttpHeaders.locationHeader,
        );
        if (!response.isRedirect || location == null) {
          break;
        }
        final Uri? next = redirectTarget(at, location, hop, requireHttps);
        if (next == null) {
          return _failed(current, SubscriptionError.refused, now);
        }
        at = next;
      }
      // The bodies left unread go with the client, closed below: waiting for
      // one that never ends held up every later refresh.
      final SubscriptionInfo? info = subscriptionInfo(
        (String name) => response.headers[name]?.first,
      );
      if (response.statusCode == HttpStatus.notModified) {
        return _succeeded(current, now, info: info);
      }
      if (response.statusCode == HttpStatus.noContent) {
        // It answered, with nothing in it: empty, not refused.
        return _failed(current, SubscriptionError.empty, now, info: info);
      }
      if (response.statusCode != HttpStatus.ok) {
        return _failed(current, SubscriptionError.refused, now);
      }
      // A limit on the whole body, not only on each piece of it.
      final List<int>? bytes = await _read(response).timeout(timeout * 4);
      if (bytes == null) {
        return _failed(current, SubscriptionError.tooLarge, now);
      }
      final String body = utf8.decode(bytes, allowMalformed: true);
      final List<String> lines = decodeSubscription(body);
      if (lines.fold<int>(0, (int sum, String l) => sum + l.length) >
          maxDecodedBytes) {
        return _failed(current, SubscriptionError.tooLarge, now);
      }
      final ({List<String> links, Map<String, int> skipped}) sorted = sortLinks(
        lines,
      );
      if (sorted.links.isEmpty) {
        // Kept apart from a fetch that failed: the address works, it just
        // has nothing this app can use -- and the last good list stays.
        return _failed(
          current,
          SubscriptionError.empty,
          now,
          skipped: sorted.skipped,
          info: info,
        );
      }
      return _succeeded(
        Subscription(
          url: current.url,
          label: current.label,
          links: sorted.links,
          skipped: sorted.skipped,
          fetchedAt: now,
          etag: response.headers.value(HttpHeaders.etagHeader),
          lastModified: response.headers.value(HttpHeaders.lastModifiedHeader),
        ),
        now,
        info: info,
      );
    } on Object {
      return _failed(current, SubscriptionError.unreachable, now);
    } finally {
      client.close(force: true);
    }
  }

  Future<List<int>?> _read(HttpClientResponse response) async {
    if (response.contentLength > maxDownloadBytes) {
      return null;
    }
    final BytesBuilder bytes = BytesBuilder(copy: false);
    await for (final List<int> chunk in response.timeout(timeout)) {
      bytes.add(chunk);
      if (bytes.length > maxDownloadBytes) {
        return null;
      }
    }
    return bytes.takeBytes();
  }

  /// A spread of up to a tenth either side, so many devices that added the
  /// same list do not all ask for it at once.
  Duration _jittered(Duration base) {
    final int spread = base.inSeconds ~/ 10;
    return base + Duration(seconds: _random.nextInt(2 * spread + 1) - spread);
  }

  Subscription _succeeded(
    Subscription s,
    DateTime now, {
    SubscriptionInfo? info,
  }) => Subscription(
    url: s.url,
    label: s.label,
    links: s.links,
    skipped: s.skipped,
    fetchedAt: s.fetchedAt ?? now,
    checkedAt: now,
    etag: s.etag,
    lastModified: s.lastModified,
    nextAt: now.add(
      _jittered(switch ((info ?? s.info)?.hours) {
        null => refreshInterval,
        final int hours => Duration(hours: hours),
      }),
    ),
    // "Not modified" may come without them.
    info: info ?? s.info,
  );

  Subscription _failed(
    Subscription s,
    SubscriptionError error,
    DateTime now, {
    Map<String, int>? skipped,
    SubscriptionInfo? info,
  }) {
    final int failures = s.failures + 1;
    // 15 min, 30, 60, ... up to 12 h. The exponent stays small: 2^64 is 0,
    // and a list down for a month was then asked for every time.
    final Duration wait = Duration(
      minutes: min(15 << min(failures - 1, 10), _maxBackoff.inMinutes),
    );
    return Subscription(
      url: s.url,
      label: s.label,
      links: s.links,
      skipped: skipped ?? s.skipped,
      fetchedAt: s.fetchedAt,
      checkedAt: s.checkedAt,
      etag: s.etag,
      lastModified: s.lastModified,
      error: error.name,
      failures: failures,
      nextAt: now.add(_jittered(wait)),
      info: info ?? s.info,
    );
  }
}

/// Every free-mode user starts with this subscription: links collected from
/// public lists and verified through Xray by the free_sub project
/// (github.com/Parsabrg/free_sub), so somebody with nothing of their own
/// still has something to connect with. Added once; removing it is final.
const String defaultSubscriptionUrl =
    'https://parsabrg.github.io/free_sub/sub.b64';

/// The subscriptions and their last good lists. Secure storage: a list's
/// links carry the credentials that admit to their servers.
abstract interface class SubscriptionStore {
  Future<List<Subscription>> read();
  Future<void> write(List<Subscription> subscriptions);

  /// True the first time it is asked on this device, false ever after: the
  /// default subscription is offered once, and stays removed if removed.
  Future<bool> firstDefaultOffer();
}

/// Bumped by every write of the links or the subscriptions, so a reader
/// that keeps them can tell it must read again.
int linksVersion = 0;

class FlutterSecureSubscriptionStore implements SubscriptionStore {
  FlutterSecureSubscriptionStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  static const String _key = 'nebula.free_subscriptions';
  static const String _offeredKey = 'nebula.free_subscriptions.default_offered';

  final FlutterSecureStorage _storage;

  /// The last read failed (a locked keyring, say), so what is stored is not
  /// known: writing then would replace it with only what was just added.
  bool _unread = false;

  @override
  Future<List<Subscription>> read() async {
    final String? stored;
    try {
      stored = await _storage.read(key: _key);
      _unread = false;
    } on Object {
      _unread = true;
      return const <Subscription>[];
    }
    try {
      return stored == null
          ? const <Subscription>[]
          : (jsonDecode(stored) as List<Object?>)
                .whereType<Map<String, dynamic>>()
                .map(Subscription.fromJson)
                .toList();
    } on Object {
      return const <Subscription>[];
    }
  }

  /// One write of the whole list, so a refresh interrupted part way leaves
  /// the previous list rather than half of a new one.
  @override
  Future<void> write(List<Subscription> subscriptions) async {
    if (_unread) {
      throw StateError('The saved subscriptions cannot be read.');
    }
    await _storage.write(
      key: _key,
      value: jsonEncode(<Map<String, dynamic>>[
        for (final Subscription s in subscriptions) s.toJson(),
      ]),
    );
    // After: a read between the two would keep the old list.
    linksVersion++;
  }

  @override
  Future<bool> firstDefaultOffer() async {
    try {
      if (await _storage.read(key: _offeredKey) != null) {
        return false;
      }
      await _storage.write(key: _offeredKey, value: '1');
      return true;
    } on Object {
      // Unreadable storage: not offered, rather than offered on every read.
      return false;
    }
  }
}

class InMemorySubscriptionStore implements SubscriptionStore {
  InMemorySubscriptionStore([List<Subscription> start = const []])
    : _subscriptions = <Subscription>[...start];

  List<Subscription> _subscriptions;

  @override
  Future<List<Subscription>> read() async => <Subscription>[..._subscriptions];

  @override
  Future<void> write(List<Subscription> subscriptions) async {
    linksVersion++;
    _subscriptions = <Subscription>[...subscriptions];
  }

  /// Tests start with it already offered unless they say otherwise.
  bool defaultOffered = true;

  @override
  Future<bool> firstDefaultOffer() async {
    final bool first = !defaultOffered;
    defaultOffered = true;
    return first;
  }
}
