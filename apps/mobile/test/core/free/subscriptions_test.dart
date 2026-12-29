import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/free/subscriptions.dart';

const String _a =
    'vless://0b6f4a3e-1c2d-4e5f-8a9b-0c1d2e3f4a5b@a.example.test:443'
    '?type=ws&security=tls&sni=a.example.test&path=%2Fws#Alpha';
const String _b =
    'vless://1b6f4a3e-1c2d-4e5f-8a9b-0c1d2e3f4a5b@b.example.test:443'
    '?type=grpc&security=tls&sni=b.example.test&serviceName=g#Beta';

/// [_a] again, under another name: the same connection.
const String _aRenamed =
    'vless://0b6f4a3e-1c2d-4e5f-8a9b-0c1d2e3f4a5b@a.example.test:443'
    '?type=ws&security=tls&sni=a.example.test&path=%2Fws#Same%20server';

/// A stand-in publisher on loopback.
class _Publisher {
  _Publisher(this._server) {
    _server.listen((HttpRequest request) async {
      requests++;
      lastIfNoneMatch = request.headers.value(HttpHeaders.ifNoneMatchHeader);
      if (lastIfNoneMatch == etag) {
        request.response.statusCode = HttpStatus.notModified;
      } else {
        request.response.statusCode = status;
        request.response.headers.set(HttpHeaders.etagHeader, etag);
        said.forEach(request.response.headers.set);
        request.response.write(body);
      }
      await request.response.close();
    });
  }

  static Future<_Publisher> start() async =>
      _Publisher(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  String body = '';
  int status = HttpStatus.ok;
  String etag = '"v1"';
  Map<String, String> said = const <String, String>{};
  String? lastIfNoneMatch;
  int requests = 0;

  String get url => 'http://127.0.0.1:${_server.port}/sub.txt';

  Future<void> close() => _server.close(force: true);
}

SubscriptionFetcher _fetcher() =>
    SubscriptionFetcher(requireHttps: false, random: Random(1));

final DateTime now = DateTime.utc(2026, 10, 13, 12);

/// A keyring that can be locked.
class _Storage extends Fake implements FlutterSecureStorage {
  final Map<String, String> _values = <String, String>{};
  bool locked = false;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final String key = invocation.namedArguments[#key] as String;
    if (locked) {
      return Future<String?>.error(StateError('locked'));
    }
    if (invocation.memberName == #write) {
      _values[key] = invocation.namedArguments[#value] as String;
      return Future<void>.value();
    }
    return Future<String?>.value(_values[key]);
  }
}

void main() {
  test('a list kept by an older reader is asked for whole, and at once', () {
    final DateTime later = DateTime(2100);
    final Map<String, dynamic> kept = Subscription(
      url: 'https://a.example.com',
      links: const <String>['x'],
      etag: 'e',
      lastModified: 'm',
      nextAt: later,
    ).toJson();
    expect(Subscription.fromJson(kept).etag, 'e');
    expect(Subscription.fromJson(kept).nextAt, later);
    final Subscription old = Subscription.fromJson(kept..remove('reader'));
    expect((old.etag, old.lastModified, old.nextAt), (null, null, null));
    expect(old.links, <String>['x']);
  });

  group('what a provider says beside its list', () {
    SubscriptionInfo? read(Map<String, String> headers) =>
        subscriptionInfo((String name) => headers[name]);

    test('data, end, name and interval', () {
      final SubscriptionInfo info = read(<String, String>{
        'subscription-userinfo':
            'upload=100; download=200; total=1000; expire=1798761600',
        'profile-title': 'base64:${base64.encode(utf8.encode('My list'))}',
        'profile-update-interval': '12',
      })!;
      expect(
        (info.used, info.total, info.title, info.hours),
        (300, 1000, 'My list', 12),
      );
      expect(info.ends, DateTime.utc(2027));
    });

    test('nothing said, or no end to it, is nothing to show', () {
      expect(read(const <String, String>{}), isNull);
      expect(
        read(<String, String>{
          'subscription-userinfo': 'total=0; expire=0',
          'profile-title': 'base64:',
          'profile-update-interval': '0',
        }),
        isNull,
      );
      expect(
        read(<String, String>{
          'subscription-userinfo': 'expire=99999999999999',
        }),
        isNull,
      );
    });

    test('a long name with hidden characters is one short line', () {
      final String title = read(<String, String>{
        'profile-title': '\u202Ea\nb${'x' * 200}',
      })!.title!;
      expect(title, startsWith('abx'));
      expect(title, hasLength(40));
    });

    test('kept, through a refresh that says nothing new too', () async {
      final _Publisher at = await _Publisher.start();
      addTearDown(at.close);
      at.body = _a;
      at.said = <String, String>{
        'subscription-userinfo': 'download=5; total=10',
        'profile-title': 'Theirs',
        'profile-update-interval': '48',
      };
      final DateTime now = DateTime(2026);
      final SubscriptionFetcher fetcher = SubscriptionFetcher(
        requireHttps: false,
      );
      final Subscription first = await fetcher.refresh(
        Subscription(url: at.url),
        now,
      );
      at.said = const <String, String>{};
      final Subscription again = Subscription.fromJson(
        jsonDecode(jsonEncode((await fetcher.refresh(first, now)).toJson()))
            as Map<String, dynamic>,
      );
      for (final Subscription s in <Subscription>[first, again]) {
        expect((s.info?.used, s.info?.total, s.name), (5, 10, 'Theirs'));
        expect(s.nextAt!.difference(now).inHours, inInclusiveRange(43, 53));
      }
      expect(again.withLabel('Mine').name, 'Mine');

      // Ended: often an empty list, and the end said beside it.
      at
        ..etag = '"v2"'
        ..body = ''
        ..said = <String, String>{
          'subscription-userinfo': 'download=10; total=10; expire=1700000000',
        };
      final Subscription ended = await fetcher.refresh(again, now);
      expect(ended.failure, SubscriptionError.empty);
      expect(ended.links, isNotEmpty);
      expect(ended.info?.ends, isNotNull);
    });
  });

  group('decoding', () {
    test('plain lines', () {
      expect(decodeSubscription('$_a\n\n$_b\n'), <String>[_a, _b]);
    });

    test('Base64, standard or URL-safe, wrapped, unpadded', () {
      final String encoded = base64.encode(utf8.encode('$_a\n$_b'));
      final String urlSafe = encoded
          .replaceAll('+', '-')
          .replaceAll('/', '_')
          .replaceAll('=', '');
      final String wrapped = RegExp('.{1,40}')
          .allMatches(encoded)
          .map((Match m) => m[0])
          .join('\n');
      for (final String body in <String>[encoded, urlSafe, wrapped]) {
        expect(decodeSubscription(body), <String>[_a, _b]);
      }
    });

    test('anything else is no links, not an error', () {
      expect(decodeSubscription('<html>not found</html>'), isEmpty);
      expect(decodeSubscription(''), isEmpty);
    });

    test('unusable links are counted by scheme and left out', () {
      final ({List<String> links, Map<String, int> skipped}) sorted = sortLinks(
        <String>[_a, 'vmess://abc', 'ss://def', 'ss://ghi', 'garbage', _a],
      );
      expect(sorted.links, <String>[_a]);
      expect(sorted.skipped, <String, int>{
        'vmess': 1,
        'ss': 2,
        'unreadable': 1,
      });
    });

    test('only https addresses are subscribed to', () {
      expect(isSubscriptionAddress('https://example.test/s.txt'), isTrue);
      expect(isSubscriptionAddress('http://example.test/s.txt'), isFalse);
      expect(isSubscriptionAddress('https://user:pw@example.test/'), isFalse);
      expect(isSubscriptionAddress('vless://x'), isFalse);
    });
  });

  group('fetching', () {
    late _Publisher publisher;
    setUp(() async => publisher = await _Publisher.start());
    tearDown(() => publisher.close());

    test('reads the list and schedules the next fetch hours away', () async {
      publisher.body = base64.encode(utf8.encode('$_a\nvmess://x\n$_b'));

      final Subscription s = await _fetcher().refresh(
        Subscription(url: publisher.url),
        now,
      );

      expect(s.links, <String>[_a, _b]);
      expect(s.skipped, <String, int>{'vmess': 1});
      expect(s.failure, isNull);
      expect(s.etag, '"v1"');
      expect(s.nextAt!.difference(now).inHours, inInclusiveRange(5, 7));
    });

    test(
      'asks only for a change, and keeps the list when there is none',
      () async {
        publisher.body = _a;
        final Subscription first = await _fetcher().refresh(
          Subscription(url: publisher.url),
          now,
        );

        final Subscription second = await _fetcher().refresh(first, now);

        expect(publisher.lastIfNoneMatch, '"v1"');
        expect(second.links, <String>[_a]);
        expect(second.checkedAt, now);
      },
    );

    test('a failure keeps the last good list and backs off', () async {
      publisher.body = _a;
      final Subscription good = await _fetcher().refresh(
        Subscription(url: publisher.url),
        now,
      );
      publisher
        ..etag = '"v2"'
        ..status = HttpStatus.internalServerError;

      final Subscription failed = await _fetcher().refresh(good, now);
      final Subscription failedAgain = await _fetcher().refresh(failed, now);

      expect(failed.links, <String>[_a]);
      expect(failed.failure, SubscriptionError.refused);
      expect(failedAgain.failures, 2);
      expect(
        failedAgain.nextAt!.difference(now),
        greaterThan(failed.nextAt!.difference(now)),
      );
    });

    test('a list with nothing usable does not replace a good one', () async {
      publisher.body = _a;
      final Subscription good = await _fetcher().refresh(
        Subscription(url: publisher.url),
        now,
      );
      publisher
        ..etag = '"v2"'
        ..body = 'vmess://only-this';

      final Subscription empty = await _fetcher().refresh(good, now);

      expect(empty.links, <String>[_a]);
      expect(empty.failure, SubscriptionError.empty);
    });

    test('an answer with no content is empty, not refused', () async {
      publisher.status = HttpStatus.noContent;

      final Subscription s = await _fetcher().refresh(
        Subscription(url: publisher.url),
        now,
      );

      expect(s.failure, SubscriptionError.empty);
    });

    test('a body past the limit is refused', () async {
      publisher.body = 'x' * (maxDownloadBytes + 1);

      final Subscription s = await _fetcher().refresh(
        Subscription(url: publisher.url),
        now,
      );

      expect(s.failure, SubscriptionError.tooLarge);
      expect(s.links, isEmpty);
    });

    test('one link that cannot be decoded leaves the rest', () async {
      final _Publisher publisher = await _Publisher.start();
      addTearDown(publisher.close);
      publisher.body =
          '$_a\n${_b.replaceFirst('serviceName=g', 'serviceName=%FF')}';

      final Subscription s = await _fetcher().refresh(
        Subscription(url: publisher.url),
        now,
      );

      expect(s.failure, isNull);
      expect(s.links, <String>[_a]);
      expect(s.skipped, <String, int>{'vless': 1});
    });

    for (final int status in <int>[HttpStatus.ok, HttpStatus.notFound]) {
      test('an answer of $status that never ends is given up on', () async {
        final HttpServer server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => server.close(force: true));
        server.listen((HttpRequest request) async {
          request.response
            ..statusCode = status
            ..bufferOutput = false;
          try {
            // Each piece in time, the whole never.
            for (int i = 0; i < 200; i++) {
              request.response.write('.');
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          } on Object {
            // Hung up on.
          }
        });

        final Subscription s =
            await SubscriptionFetcher(
                  requireHttps: false,
                  timeout: const Duration(milliseconds: 250),
                )
                .refresh(
                  Subscription(url: 'http://127.0.0.1:${server.port}/s'),
                  now,
                )
                .timeout(const Duration(seconds: 4));

        expect(
          s.failure,
          status == HttpStatus.ok
              ? SubscriptionError.unreachable
              : SubscriptionError.refused,
        );
      });
    }

    test('a list down for months is still asked for twice a day', () async {
      final Subscription s = await _fetcher().refresh(
        const Subscription(url: 'http://127.0.0.1:1/s', failures: 64),
        now,
      );
      expect(s.nextAt!.difference(now), greaterThan(const Duration(hours: 10)));
    });

    test('nothing listening is unreachable', () async {
      final String url = publisher.url;
      await publisher.close();

      final Subscription s = await _fetcher().refresh(
        Subscription(url: url),
        now,
      );

      expect(s.failure, SubscriptionError.unreachable);
    });

    test('a plain http address is never fetched by the real fetcher', () async {
      final Subscription s = await SubscriptionFetcher().refresh(
        Subscription(url: publisher.url),
        now,
      );

      expect(s.failure, SubscriptionError.refused);
      expect(publisher.requests, 0);
    });
  });

  group('redirects', () {
    final Uri start = Uri.parse('https://lists.example/sub.txt');

    test('an https hop is followed, relative ones too', () {
      expect(
        redirectTarget(start, 'https://cdn.example/a.txt', 0, true),
        Uri.parse('https://cdn.example/a.txt'),
      );
      expect(
        redirectTarget(start, '/b.txt', 1, true),
        Uri.parse('https://lists.example/b.txt'),
      );
    });

    test('a hop to plain http is refused', () {
      expect(
        redirectTarget(start, 'http://lists.example/sub.txt', 0, true),
        isNull,
      );
      expect(redirectTarget(start, '//evil.example/x', 0, true), isNotNull);
      expect(
        redirectTarget(
          Uri.parse('http://x.example/'),
          '//evil.example/x',
          0,
          true,
        ),
        isNull,
      );
    });

    test('a fourth hop is refused', () {
      expect(redirectTarget(start, '/c.txt', 3, true), isNull);
    });

    test('the fetcher follows a redirect itself', () async {
      final _Publisher target = await _Publisher.start();
      addTearDown(target.close);
      target.body = 'vless://00000000-0000-4000-8000-000000000000@a.example:443?security=tls&type=ws&sni=a.example#A';
      final HttpServer hop = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => hop.close(force: true));
      hop.listen((HttpRequest request) async {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set(HttpHeaders.locationHeader, target.url);
        await request.response.close();
      });

      final Subscription s = await _fetcher().refresh(
        Subscription(url: 'http://127.0.0.1:${hop.port}/start'),
        now,
      );

      expect(s.failure, isNull);
      expect(s.links, hasLength(1));
      expect(target.requests, 1);
    });
  });

  group('in free mode', () {
    test('the same connection twice is listed once, with both sources', () {
      final List<FreeProfile> profiles = freeProfilesFrom(
        added: const <String>[],
        subscribed: <Subscription>[
          const Subscription(
            url: 'https://one.example/s',
            links: <String>[_a, _b],
          ),
          const Subscription(
            url: 'https://two.example/s',
            links: <String>[_aRenamed],
          ),
        ],
      );

      expect(profiles, hasLength(2));
      // By address: a name can be changed, the address cannot.
      expect(profiles.first.sources, <String>[
        'https://one.example/s',
        'https://two.example/s',
      ]);
    });

    test('one added by hand stays its own, not a subscription\'s', () {
      final List<FreeProfile> profiles = freeProfilesFrom(
        added: const <String>[_a],
        subscribed: <Subscription>[
          const Subscription(
            url: 'https://one.example/s',
            links: <String>[_aRenamed],
          ),
        ],
      );

      expect(profiles.single.name, 'Alpha');
      // Listed under Your links, not counted as the subscription's: it was
      // taken and then never shown anywhere.
      expect(profiles.single.sources, isEmpty);
    });

    test(
      'a refresh that fails leaves the other subscriptions as they were',
      () async {
        final _Publisher working = await _Publisher.start();
        final _Publisher broken = await _Publisher.start();
        addTearDown(working.close);
        addTearDown(broken.close);
        working.body = _a;
        broken.status = HttpStatus.notFound;
        final InMemorySubscriptionStore store = InMemorySubscriptionStore(
          <Subscription>[
            Subscription(url: working.url),
            Subscription(
              url: broken.url,
              links: const <String>[_b],
              checkedAt: now,
            ),
          ],
        );
        final ProviderContainer container = ProviderContainer(
          overrides: <Override>[
            subscriptionStoreProvider.overrideWithValue(store),
            subscriptionFetcherProvider.overrideWithValue(_fetcher()),
          ],
        );
        addTearDown(container.dispose);
        await container.read(subscriptionsProvider.future);

        await container
            .read(subscriptionsProvider.notifier)
            .refresh(force: true);

        final List<Subscription> after = await store.read();
        expect(after[0].links, <String>[_a]);
        expect(after[1].links, <String>[_b]);
        expect(after[1].failure, SubscriptionError.refused);
      },
    );

    test('removing one while a refresh runs keeps it removed', () async {
      final _Publisher slow = await _Publisher.start();
      addTearDown(slow.close);
      slow.body = _a;
      final InMemorySubscriptionStore store = InMemorySubscriptionStore(
        <Subscription>[Subscription(url: slow.url)],
      );
      final ProviderContainer container = ProviderContainer(
        overrides: <Override>[
          subscriptionStoreProvider.overrideWithValue(store),
          subscriptionFetcherProvider.overrideWithValue(_fetcher()),
        ],
      );
      addTearDown(container.dispose);
      await container.read(subscriptionsProvider.future);

      final Future<void> refreshing = container
          .read(subscriptionsProvider.notifier)
          .refresh(force: true);
      await store.write(const <Subscription>[]);
      await refreshing;

      expect(await store.read(), isEmpty);
    });
  });

  test('a name given while a refresh runs is kept', () async {
    final _Publisher slow = await _Publisher.start();
    addTearDown(slow.close);
    slow.body = _a;
    final InMemorySubscriptionStore store = InMemorySubscriptionStore(
      <Subscription>[Subscription(url: slow.url)],
    );
    final ProviderContainer container = ProviderContainer(
      overrides: <Override>[
        subscriptionStoreProvider.overrideWithValue(store),
        subscriptionFetcherProvider.overrideWithValue(_fetcher()),
      ],
    );
    addTearDown(container.dispose);
    await container.read(subscriptionsProvider.future);

    final Future<void> refreshing = container
        .read(subscriptionsProvider.notifier)
        .refresh(force: true);
    await store.write(<Subscription>[
      Subscription(url: slow.url, label: 'Mine'),
    ]);
    await refreshing;

    final Subscription after = (await store.read()).single;
    expect(after.label, 'Mine');
    expect(after.links, <String>[_a]);
  });

  test('links to one server that get there differently are all listed', () {
    final List<FreeProfile> one = freeProfilesFrom(added: const <String>[_a]);
    final List<FreeProfile> both = freeProfilesFrom(
      added: <String>[
        _a.replaceFirst('#', '&ech=cloudflare-ech.com%2Budp%3A%2F%2F1.1.1.1#'),
        _a,
        _aRenamed,
      ],
    );
    expect(both.map((FreeProfile p) => p.client.echConfigList != null), <bool>[
      true,
      false,
    ]);
    expect(both.map((FreeProfile p) => p.code).toSet(), hasLength(2));
    // The code from before, so the choice made in it is found again.
    expect(both.first.code, one.single.code);
  });

  test('what cannot be read is not written over', () async {
    final _Storage storage = _Storage();
    final FlutterSecureFreeLinkStore links = FlutterSecureFreeLinkStore(
      storage: storage,
    );
    final FlutterSecureSubscriptionStore subscriptions =
        FlutterSecureSubscriptionStore(storage: storage);
    await links.write(<String>[_a]);
    await subscriptions.write(<Subscription>[const Subscription(url: 'u')]);

    storage.locked = true;
    expect(await links.read(), isEmpty);
    expect(await subscriptions.read(), isEmpty);
    storage.locked = false;
    await expectLater(links.write(<String>[_b]), throwsStateError);
    await expectLater(
      subscriptions.write(const <Subscription>[]),
      throwsStateError,
    );

    expect(await links.read(), <String>[_a]);
    expect((await subscriptions.read()).single.url, 'u');
    await links.write(<String>[_a, _b]);
    expect(await links.read(), hasLength(2));
  });

  test('a name given to a subscription is stored with it', () {
    final Subscription named = const Subscription(
      url: 'https://raw.example.org/base64.txt',
    ).withLabel('WhiteDNS');
    final Subscription back = Subscription.fromJson(named.toJson());
    expect(back.name, 'WhiteDNS');
    expect(back.label, 'WhiteDNS');
  });

  test('a filter lists by words in the name, and is stored', () {
    Subscription filtered(String filter) => Subscription.fromJson(
      const Subscription(url: 'u')
          .withChoices(label: null, filter: filter, off: true)
          .toJson(),
    );
    expect(filtered('').filter, isNull);
    expect(filtered('').off, isTrue);
    expect(filtered(' , -').lists('anything'), isTrue);
    expect(filtered('one, Two').lists('Server TWO'), isTrue);
    expect(filtered('one\u060C two').lists('two'), isTrue);
    expect(filtered('one, two').lists('three'), isFalse);
    expect(filtered('-test').lists('two'), isTrue);
    expect(filtered('two, -test').lists('two test'), isFalse);
  });

  test('one turned off is kept but not fetched, whatever is due', () async {
    final InMemorySubscriptionStore store = InMemorySubscriptionStore(
      <Subscription>[const Subscription(url: 'https://x.invalid/a', off: true)],
    );
    final ProviderContainer container = ProviderContainer(
      overrides: [subscriptionStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    await container.read(subscriptionsProvider.notifier).refresh(force: true);
    final Subscription kept = (await store.read()).single;
    expect(kept.off, isTrue);
    // A fetch would have failed and counted.
    expect(kept.failures, 0);
  });
}
