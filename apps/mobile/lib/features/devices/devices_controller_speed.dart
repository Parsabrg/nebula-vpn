part of 'devices_controller.dart';

/// What answered a test, and how it was dialled, for the download after it.
typedef _Answered = ({XrayClientResult client, CdnDial dial});

/// One protocol of one server that answered while Fastest compares.
typedef _Compared = ({
  String server,
  String profile,
  String protocol,
  XrayClientResult client,
  CdnDial dial,
  int milliseconds,
});

/// What a network tells apart: the same on every server.
String _kindOf(_Compared c) =>
    '${c.client.protocol}/${c.client.transport}/'
    '${c.client.transportSecurity}/${c.client.flow}';

/// The protocol test: latency for every protocol, then download speed.
mixin _SpeedTests on _DevicesCore {
  /// The server refused this account a credential (allowance used up,
  /// access ended): every other protocol would be refused the same way.
  bool _testRefused = false;

  /// Tests every profile of the selected server with a real request through
  /// it, like v2ray's "real delay", and records each result as it lands.
  ///
  /// A port check is not enough and was the reason for this: gRPC routed
  /// through nginx answered a TCP connect and carried nothing. Each Xray
  /// profile is dialled exactly as Connect would dial it. Hysteria2 is
  /// measured through the reference client, started for the test, because
  /// Xray drops its obfuscation; WireGuard through Xray's own WireGuard
  /// client, with this device's key.
  ///
  /// Tests the credentials already on this phone, as v2ray tests the
  /// configs it holds, and asks the server only for a profile it has never
  /// been given one for. Those requests go one at a time -- the server
  /// handles a device's requests in turn, so sent together the later ones
  /// time out and read as unreachable -- while the measurements run all at
  /// once: one after another, every unreachable profile cost its full
  /// timeout in turn and a server took over a minute. A credential requested
  /// here is kept and saved, as a connect would.
  ///
  /// ponytail: a saved credential revoked since reads as unreachable until
  /// the next connect replaces it. Re-request on a failed saved credential if
  /// that ever misleads anyone.
  ///
  /// [server] is the one the picker is showing, which need not be the
  /// selected one yet: with only the selection, a first-time user -- who has
  /// not pressed "Use" -- pressed Test and nothing happened. Seen on
  /// Windows.
  ///
  /// [measureSpeed] false skips the download half: the test Automatic runs
  /// before a connect takes round trips only, as up to ten seconds of
  /// download per protocol on every connect used up an account's data
  /// allowance.
  ///
  /// [quick] is the test before a connect: it can be ended early, tests the
  /// protocols this device holds a key for first, takes the server's list as
  /// it is, and on mobile data asks for next to nothing.
  Future<void> pingProtocols(
    String deviceId, {
    AvailableServer? server,
    bool measureSpeed = true,
    _PreConnectTest? quick,
  }) async {
    server ??= state.selectedServer;
    if (server == null || state.pinging) {
      return;
    }
    _testRefused = false;
    _withoutKey.clear();
    // Through a live tunnel everything gets out: true for now, and no word
    // about the network itself, which is what is kept for the next connect.
    final bool direct = !state.tunnelEstablished;
    state = state.copyWith(
      pinging: true,
      protocolDelaysServer: () => server!.code,
      protocolDelays: <String, ProtocolDelay>{
        for (final AvailableProfile profile in server.profiles)
          if (!isDnsTunnelProfile(profile.code))
            profile.code: const ProtocolDelay.testing(),
      },
    );
    // The list as the server gives it now. Read only at launch, a route the
    // server has changed since -- WebSocket moved onto Cloudflare -- was
    // tested where it no longer is, and read -1 until the app restarted.
    final String code = server.code;
    AvailableServer? fresh;
    if (quick == null) {
      _network = await _networkName();
      if (direct) {
        await _takeWhatWorkedHere();
      }
    }
    _testTaken = (network: _network, at: DateTime.now());
    if (quick == null) {
      try {
        final List<AvailableServer> servers = await _repository
            .listAvailableServers();
        if (!ref.mounted) {
          return;
        }
        state = state.copyWith(servers: servers);
        fresh = servers
            .where((AvailableServer s) => s.code == code)
            .firstOrNull;
      } catch (_) {
        // Offline or the server unreachable: test what is already listed.
      }
    }
    final AvailableServer tested = fresh ?? server;
    AdvancedSettings settings = ref.read(advancedSettingsControllerProvider);
    // The protocols the SNI spoof goes ahead of: if every one of them fails
    // with the current site, another site is looked for afterwards. Not
    // before: a site that works cost every test, and every Automatic
    // connect, a measurement of its own.
    final Map<AvailableProfile, XrayClientResult> spoofed =
        <AvailableProfile, XrayClientResult>{};
    void record(AvailableProfile profile, ProtocolDelay delay) {
      if (!ref.mounted || (quick?.ended ?? false)) {
        return;
      }
      state = state.copyWith(
        protocolDelays: <String, ProtocolDelay>{
          ...state.protocolDelays,
          profile.code: delay,
        },
      );
      if (delay.outcome == DelayOutcome.measured) {
        quick?.onAnswer?.call();
      }
    }

    final List<Future<void>> measuring = <Future<void>>[];
    final List<AvailableProfile> wireguard = <AvailableProfile>[];
    final Map<AvailableProfile, _Answered> answered =
        <AvailableProfile, _Answered>{};
    // A few at a time: a subscription's group can hold a hundred links, and
    // each test starts an engine of its own on the phone. Advanced settings'
    // "Tests at once", eight unless changed: each test downloads 128 KB, and
    // sixteen at once on a slow line timed out tests of working protocols.
    int running = 0;
    final List<Completer<void>> waiting = <Completer<void>>[];
    Future<void> slot() async {
      while (running >= settings.testConcurrency) {
        final Completer<void> turn = Completer<void>();
        waiting.add(turn);
        await turn.future;
      }
      running++;
    }

    void release() {
      running--;
      if (waiting.isNotEmpty) {
        waiting.removeAt(0).complete();
      }
    }

    final List<AvailableProfile> profiles = quick == null
        ? tested.profiles
        : await _keysHeldFirst(tested);
    for (final AvailableProfile profile in profiles) {
      if (quick?.ended ?? false) {
        return;
      }
      // Measured here it would be plain VLESS Encryption, not the tunnel.
      if (isDnsTunnelProfile(profile.code)) {
        continue;
      }
      // WARP needs Aether running, and finding an edge alone can take a
      // minute: it is tested by connecting.
      if (profile.protocolCode == kWarpTransport) {
        continue;
      }
      if (profile.protocolCode == wireguardProtocolCode) {
        wireguard.add(profile);
        continue;
      }
      // Refused for the account: each further request would be refused too
      // and only delay the connect that follows the test.
      if (_testRefused) {
        continue;
      }
      final XrayClientResult? credential = await _testCredential(
        deviceId: deviceId,
        serverCode: tested.code,
        profileCode: profile.code,
        listedPort: profile.requiredPort,
      );
      if (!ref.mounted) {
        return;
      }
      if (credential == null) {
        _withoutKey.add(profile.code);
        record(profile, const ProtocolDelay.failed());
        continue;
      }
      if (decoySniApplies(credential, settings)) {
        spoofed[profile] = credential;
      }
      measuring.add(() async {
        await slot();
        if (quick?.ended ?? false) {
          release();
          return;
        }
        try {
          await _measureOne(
            deviceId,
            tested,
            profile,
            credential,
            settings,
            record,
            answered,
            quick,
          );
        } finally {
          release();
        }
      }());
    }
    if (wireguard.isNotEmpty && !(quick?.ended ?? false)) {
      measuring.add(
        _pingWireGuard(
          deviceId: deviceId,
          serverCode: tested.code,
          profiles: wireguard,
          record: record,
          quick: quick,
        ),
      );
    }
    await Future.wait(measuring);
    if (quick?.ended ?? false) {
      return;
    }
    if (settings.decoySni.auto &&
        spoofed.isNotEmpty &&
        spoofed.keys.every(
          (AvailableProfile p) =>
              state.protocolDelays[p.code]?.outcome == DelayOutcome.failed,
        )) {
      final String? site = await _findDecoySite(spoofed.values.first, settings);
      if (!ref.mounted) {
        return;
      }
      if (site != null) {
        await ref
            .read(advancedSettingsControllerProvider.notifier)
            .setFoundDecoySite(site);
        if (direct) {
          await _found(FoundOnNetwork.decoySite, site);
        }
        settings = ref.read(advancedSettingsControllerProvider);
        for (final MapEntry<AvailableProfile, XrayClientResult> entry
            in spoofed.entries) {
          final CdnDial dial = (await _cdnDialsFor(entry.value)).first;
          final ProtocolDelay delay = await _measureXray(
            entry.value,
            settings,
            dial,
          );
          record(entry.key, delay);
          if (delay.outcome == DelayOutcome.measured) {
            answered[entry.key] = (client: entry.value, dial: dial);
          }
        }
      }
    }
    if (!measureSpeed) {
      if (ref.mounted) {
        state = state.copyWith(pinging: false);
        if (quick == null && direct) {
          await _keepTest();
        }
      }
      return;
    }
    // Then the download, one protocol at a time so they do not share the
    // line, as v2rayN's latency-and-speed test: a throttled route answers
    // the delay test and stalls a transfer.
    for (final MapEntry<AvailableProfile, _Answered> entry
        in answered.entries) {
      if (!ref.mounted) {
        return;
      }
      final double? megabits;
      try {
        megabits = await _xrayTunnel.measureDownload(
          await _probeConfig(entry.value.client, settings, entry.value.dial),
          url: _speedProbeUrl,
        );
      } catch (_) {
        continue;
      }
      if (megabits == null) {
        continue;
      }
      final int? ms = state.protocolDelays[entry.key.code]?.milliseconds;
      if (ms != null) {
        record(entry.key, ProtocolDelay.measured(ms, megabits: megabits));
      }
    }
    if (!ref.mounted) {
      return;
    }
    state = state.copyWith(pinging: false);
    if (direct) {
      await _keepTest();
    }
  }

  /// Finds the protocol that is quickest on this network, on whichever of
  /// [servers] and among the device's own links: first which ones answer, then
  /// a small download through the best few. Keeps what it found for this
  /// network; false when nothing was measured.
  ///
  /// A key this device does not hold yet is asked for in turn, the server
  /// answering one request of a device at a time.
  @override
  Future<bool> _compareProtocols(
    String deviceId,
    List<AvailableServer> servers,
  ) async {
    final String network = _network;
    final DateTime at = DateTime.now();
    _comparedAt = (network: network, at: at);
    final AdvancedSettings settings = ref.read(
      advancedSettingsControllerProvider,
    );
    final XrayCredentialStore keys = ref.read(xrayCredentialStoreProvider);
    final List<_Compared> answered = <_Compared>[];
    final Set<(String, String)> silent = <(String, String)>{};

    // Which ones answer.
    final Completer<void> enough = Completer<void>();
    void done() {
      if (!enough.isCompleted) {
        enough.complete();
      }
    }

    final Timer budget = Timer(_answerBudget, done);
    Timer? grace;
    // The protocols not heard from yet: neither an answer nor a refusal.
    final Set<String> unheard = <String>{};
    // Not before every protocol was heard from: one whose key is still to be
    // fetched would otherwise lose for being asked last.
    void heard(String protocol) {
      unheard.remove(protocol);
      if (unheard.isEmpty && answered.isNotEmpty) {
        grace ??= Timer(_answerGrace, done);
      }
    }

    Future<void> ask(
      String server,
      String profile,
      String protocol,
      XrayClientResult client,
    ) async {
      final CdnDial dial = (await _cdnDialsFor(client)).first;
      final int? ms = await _answerTime(client, settings, dial);
      if (enough.isCompleted) {
        return;
      }
      if (ms == null) {
        silent.add((server, profile));
        heard(protocol);
        return;
      }
      answered.add((
        server: server,
        profile: profile,
        protocol: protocol,
        client: client,
        dial: dial,
        milliseconds: ms,
      ));
      heard(protocol);
    }

    Future<void> askAll() async {
      final List<({int turn, Future<void> Function() run})> held =
          <({int turn, Future<void> Function() run})>[];
      final List<(String, String)> keyless = <(String, String)>[];
      final Map<(String, String), String> protocolOf =
          <(String, String), String>{};
      final Set<String> asked = <String>{};
      for (final AvailableServer server in servers) {
        // Not one Xray can dial for a test. It stays the choice when nothing
        // measured gets through.
        if (server.code == kWarpServerCode) {
          continue;
        }
        final bool own = isOwnLinkCode(server.code);
        final Set<String> inbounds = <String>{};
        final Iterable<AvailableProfile> profiles = server.profiles
            .where(
              (AvailableProfile p) =>
                  (!p.manualOnly || p.needsDownloadTest) &&
                  !isDnsTunnelProfile(p.code) &&
                  // Ours is only pinged; a link's is dialled like the rest.
                  (own || p.protocolCode != 'wireguard') &&
                  (own || inbounds.add(_inboundOf(p.code))),
            )
            // A subscription can hold hundreds.
            .take(_comparedOfOneGroup);
        int turn = 0;
        for (final AvailableProfile p in profiles) {
          final XrayClientResult? key = own
              ? await _testCredential(
                  deviceId: deviceId,
                  serverCode: server.code,
                  profileCode: p.code,
                )
              : await _recalled(
                  keys,
                  serverCode: server.code,
                  profileCode: p.code,
                );
          if (key != null) {
            // One of each protocol first, then the servers in turn: whatever
            // comes last is what there may be no time for.
            held.add((
              turn: asked.add(p.protocolCode) ? 0 : ++turn,
              run: () => ask(server.code, p.code, p.protocolCode, key),
            ));
          } else if (!own) {
            keyless.add((server.code, p.code));
            protocolOf[(server.code, p.code)] = p.protocolCode;
          }
        }
      }
      unheard
        ..addAll(asked)
        ..addAll(protocolOf.values);
      // First the protocols no key is held for, one of each: a new device may
      // have time for few.
      final List<(String, String)> ordered = <(String, String)>[
        for (final (String, String) k in keyless)
          if (asked.add(protocolOf[k]!)) k,
      ];
      ordered.addAll(<(String, String)>[
        for (final (String, String) k in keyless)
          if (!ordered.contains(k)) k,
      ]);
      mergeSort(held, compare: (a, b) => a.turn.compareTo(b.turn));
      final Iterator<({int turn, Future<void> Function() run})> next =
          held.iterator;
      Future<void> worker() async {
        while (!enough.isCompleted && next.moveNext()) {
          await next.current.run();
        }
      }

      Future<void> fetchKeys() async {
        final List<Future<void>> asking = <Future<void>>[];
        for (final (String server, String profile) in ordered) {
          if (enough.isCompleted || !ref.mounted) {
            break;
          }
          final XrayClientResult? key = await _testCredential(
            deviceId: deviceId,
            serverCode: server,
            profileCode: profile,
          );
          final String protocol = protocolOf[(server, profile)]!;
          if (key != null) {
            asking.add(ask(server, profile, protocol, key));
          } else {
            heard(protocol);
          }
        }
        await Future.wait(asking);
      }

      await Future.wait(<Future<void>>[
        for (int i = 0; i < settings.testConcurrency; i++) worker(),
        fetchKeys(),
      ]);
    }

    unawaited(askAll().then((_) => done(), onError: (Object _) => done()));
    await enough.future;
    budget.cancel();
    grace?.cancel();
    if (!ref.mounted || answered.isEmpty) {
      return false;
    }

    // How fast: the quickest answer of a few kinds of protocol, as a network
    // slows some kinds and not others; then the winner's kind on the other
    // servers. Two at a time: all at once they would share the line and look
    // alike.
    answered.sort((a, b) => a.milliseconds.compareTo(b.milliseconds));
    final Map<_Compared, double> speeds = <_Compared, double>{};
    bool over = false;
    // Until a download started now is slower than the best one so far or,
    // with none to compare with, had half the time there is. One that stalls
    // would otherwise hold up the connect to the end.
    Future<double?> beaten() async {
      final Stopwatch watch = Stopwatch()..start();
      while (!over) {
        final double best = speeds.values.fold(0, math.max);
        final double patience = best > 0
            ? _compareBytes * 8 / (best * 1000) * 1.5 + 500
            : _downloadBudget.inMilliseconds / 2;
        if (watch.elapsedMilliseconds > patience) {
          return null;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return null;
    }

    // Whether blocked sites open through each server. The device's own links
    // share a group and not a server: each is asked for itself.
    final Map<String, Future<bool>> opens = <String, Future<bool>>{};
    final Map<_Compared, Future<bool>> ownOpens = <_Compared, Future<bool>>{};
    Future<void> download(Iterable<_Compared> those) async {
      final Iterator<_Compared> next = those.iterator;
      Future<void> worker() async {
        while (!over && next.moveNext()) {
          final _Compared c = next.current;
          try {
            final String config = await _probeConfig(
              c.client,
              settings,
              c.dial,
            );
            Future<bool> site() => _xrayTunnel
                .measureDownload(config, url: _siteUrl)
                .then((double? v) => (v ?? 0) > 0, onError: (_) => false);
            if (_sitesThroughTunnel) {
              isOwnLinkCode(c.server)
                  ? ownOpens[c] ??= site()
                  : opens[c.server] ??= site();
            }
            final double? megabits = await Future.any(<Future<double?>>[
              _xrayTunnel.measureDownload(config, url: _compareUrl),
              beaten(),
            ]);
            if (megabits != null && !over) {
              speeds[c] = megabits;
            }
          } catch (_) {
            // Not measured, then.
          }
        }
      }

      await Future.wait(<Future<void>>[worker(), worker()]);
    }

    Future<void> downloadAll() async {
      // One of each protocol before a second kind of the same one.
      final Set<String> protocols = <String>{};
      final Set<String> kinds = <String>{};
      final List<_Compared> firsts = <_Compared>[
        for (final _Compared c in answered)
          if (protocols.add(c.protocol) && kinds.add(_kindOf(c))) c,
        for (final _Compared c in answered)
          if (kinds.add(_kindOf(c))) c,
      ].take(_comparedKinds).toList();
      // The device's own links are there to be used: a few always take part,
      // on top of the others.
      final List<_Compared> own = answered
          .where((_Compared c) => isOwnLinkCode(c.server))
          .take(_comparedOwn)
          .toList();
      firsts.addAll(own.where((_Compared c) => !firsts.contains(c)).toList());
      await download(firsts);
      if (over) {
        return;
      }
      // With none measured, the other servers are still worth a try.
      final _Compared best = speeds.isEmpty
          ? firsts.first
          : speeds.keys.reduce(
              (_Compared a, _Compared b) => speeds[a]! >= speeds[b]! ? a : b,
            );
      final Set<String> places = <String>{best.server};
      final List<_Compared> rest = answered
          .where((_Compared c) => !firsts.contains(c))
          .toList();
      final List<_Compared> elsewhere = <_Compared>[
        for (final _Compared c in rest)
          if (_kindOf(c) == _kindOf(best) && places.add(c.server)) c,
        // A server that answered with other kinds only.
        for (final _Compared c in rest)
          if (places.add(c.server)) c,
      ];
      await download(
        <_Compared>[
          ...elsewhere,
          ...rest.where((_Compared c) => !elsewhere.contains(c)),
        ].take(math.max(0, _comparedDownloads + own.length - firsts.length)),
      );
    }

    await Future.any(<Future<void>>[
      downloadAll(),
      Future<void>.delayed(_downloadBudget),
    ]);
    over = true;
    if (!ref.mounted || !speeds.values.any((double v) => v > 0)) {
      return false;
    }
    final Future<void> patience = Future<void>.delayed(_siteGrace);
    Future<bool> inTime(Future<bool> asked) =>
        Future.any(<Future<bool>>[asked, patience.then((_) => false)]);
    final Map<String, bool> opened = <String, bool>{
      for (final MapEntry<String, Future<bool>> e in opens.entries)
        e.key: await inTime(e.value),
    };
    final Map<_Compared, bool> ownOpened = <_Compared, bool>{
      for (final MapEntry<_Compared, Future<bool>> e in ownOpens.entries)
        e.key: await inTime(e.value),
    };
    // Only where another server opens them: else it says nothing of this one.
    if (opened.containsValue(true) || ownOpened.containsValue(true)) {
      // Without its speed it is chosen after all that were measured.
      speeds.removeWhere((_Compared c, _) => ownOpened[c] == false);
      for (final MapEntry<String, bool> e in opened.entries) {
        if (!e.value) {
          await _recordSites(e.key, <String>[
            blockedSitesRecord,
          ], ProtocolOutcome.failure);
        }
      }
    }
    final Map<String, Map<String, ({int? milliseconds, double? megabits})>>
    found = <String, Map<String, ({int? milliseconds, double? megabits})>>{};
    for (final _Compared c in answered) {
      (found[c.server] ??=
          <String, ({int? milliseconds, double? megabits})>{})[c.profile] = (
        milliseconds: c.milliseconds,
        megabits: speeds[c],
      );
    }
    for (final (String server, String profile) in silent) {
      found[server]?[profile] = (milliseconds: null, megabits: null);
    }
    for (final MapEntry<
          String,
          Map<String, ({int? milliseconds, double? megabits})>
        >
        e
        in found.entries) {
      if (state.protocolDelaysServer == e.key) {
        _testTaken = null; // What is on the screen gives way to this.
      }
      try {
        await ref.read(protocolHistoryStoreProvider).saveTest(
          _onNetwork(e.key, network),
          (at: at.toUtc(), results: e.value),
        );
      } catch (_) {
        return false; // Nowhere to keep it.
      }
    }
    return true;
  }

  /// Whether [profile], measured quickest, still carries a small request. True where there is nothing to ask, as for WireGuard.
  @override
  Future<bool> _stillAnswers(
    String deviceId,
    String serverCode,
    AvailableProfile profile,
  ) async {
    if (profile.protocolCode == 'wireguard') {
      return true;
    }
    final XrayClientResult? key = isOwnLinkCode(serverCode)
        ? await _testCredential(
            deviceId: deviceId,
            serverCode: serverCode,
            profileCode: profile.code,
          )
        : await _recalled(
            ref.read(xrayCredentialStoreProvider),
            serverCode: serverCode,
            profileCode: profile.code,
          );
    if (key == null) {
      return true;
    }
    return Future.any(<Future<bool>>[
      () async {
        return await _answerTime(
              key,
              ref.read(advancedSettingsControllerProvider),
              (await _cdnDialsFor(key)).first,
            ) !=
            null;
      }(),
      Future<bool>.delayed(_stillAnswersWithin, () => false),
    ]);
  }

  /// Milliseconds until 1 KB arrived through [client], null when it did not.
  Future<int?> _answerTime(
    XrayClientResult client,
    AdvancedSettings settings,
    CdnDial dial,
  ) async {
    try {
      final double? megabits = await _xrayTunnel.measureDownload(
        await _probeConfig(client, settings, dial),
        url: _answerUrl,
      );
      // 8,000 bits in 8 / megabits milliseconds.
      return megabits == null || megabits <= 0 ? null : (8 / megabits).ceil();
    } catch (_) {
      return null;
    }
  }

  /// [server]'s protocols, those this device holds a key for first: they are
  /// tested without asking the server for anything.
  Future<List<AvailableProfile>> _keysHeldFirst(AvailableServer server) async {
    final XrayCredentialStore store = ref.read(xrayCredentialStoreProvider);
    final List<AvailableProfile> held = <AvailableProfile>[];
    final List<AvailableProfile> rest = <AvailableProfile>[];
    for (final AvailableProfile profile in server.profiles) {
      final bool has =
          await _recalled(
            store,
            serverCode: server.code,
            profileCode: profile.code,
          ) !=
          null;
      (has ? held : rest).add(profile);
    }
    return <AvailableProfile>[...held, ...rest];
  }

  Future<void> _measureOne(
    String deviceId,
    AvailableServer tested,
    AvailableProfile profile,
    XrayClientResult credential,
    AdvancedSettings settings,
    void Function(AvailableProfile, ProtocolDelay) record,
    Map<AvailableProfile, _Answered> answered,
    _PreConnectTest? quick,
  ) async {
    XrayClientResult used = credential;
    List<CdnDial> dials = await _cdnDialsFor(credential);
    CdnDial dial = dials.first;
    ProtocolDelay delay = await _measureXray(credential, settings, dial, quick);
    // Not for a link of the device's own: asked again it is the same link.
    final bool ownLink = isOwnLinkCode(tested.code);
    if (delay.outcome == DelayOutcome.failed &&
        !(quick?.ended ?? false) &&
        (!ownLink || dials.length > 1)) {
      // Once more, as the server gives the credential now. A saved one
      // can name an address the server has since given up: after its
      // IPv4 was swapped, Hysteria2 -- dialled by address --
      // tested -1 while connecting, which asks afresh, worked. And UDP
      // comes and goes on Iranian networks: Hysteria2 and WireGuard
      // tested -1 and a minute later measured, while TCP never failed.
      if (!ownLink) {
        used =
            await _freshTestCredential(
              deviceId: deviceId,
              serverCode: tested.code,
              profileCode: profile.code,
            ) ??
            credential;
        dials = await _cdnDialsFor(used);
      }
      // Through Cloudflare a connect goes on to the other dials, so the
      // route failed only if none answers. At once, not in turn: each
      // blocked one costs its full timeout, and Automatic waits for this.
      final List<ProtocolDelay> delays = await Future.wait(
        <Future<ProtocolDelay>>[
          for (final CdnDial d in dials) _measureXray(used, settings, d, quick),
        ],
      );
      final int first = delays.indexWhere(
        (ProtocolDelay d) => d.outcome == DelayOutcome.measured,
      );
      // The one a connect would come to first, not the quickest.
      dial = dials[first < 0 ? 0 : first];
      delay = delays[first < 0 ? 0 : first];
    }
    if (delay.outcome == DelayOutcome.measured) {
      answered[profile] = (client: used, dial: dial);
    }
    record(profile, delay);
  }

  /// The credential a test uses: the one in use, else the saved one, else a
  /// fresh one from the server, which is then saved. Null when there is
  /// none -- including when the server cannot be reached, in which case
  /// nothing reached through it works either.
  @override
  Future<XrayClientResult?> _testCredential({
    required String deviceId,
    required String serverCode,
    required String profileCode,
    int? listedPort,
  }) async {
    if (state.tunnelEstablished &&
        state.connectedServerCode == serverCode &&
        state.activeProfileCode == profileCode &&
        state.xrayClient != null) {
      return state.xrayClient;
    }
    // A link of the device's own is its own credential: nothing is issued,
    // so nothing is saved -- a copy saved before a fix to how links are read
    // went on being tested -- and secure storage is not touched a hundred
    // times for a subscription's group.
    if (isOwnLinkCode(serverCode)) {
      try {
        return await _repository.requestXrayClient(
          deviceId: deviceId,
          serverCode: serverCode,
          protocolProfileCode: profileCode,
        );
      } catch (_) {
        return null;
      }
    }
    final XrayCredentialStore store = ref.read(xrayCredentialStoreProvider);
    final XrayClientResult? saved = await _recalled(
      store,
      serverCode: serverCode,
      profileCode: profileCode,
    );
    // Only while it still points where the server now lists the protocol: a
    // credential issued on another route (the direct address, before the
    // route moved onto Cloudflare) would test a path the app no longer uses.
    // A joined server is listed at its own address, not its CDN route's.
    if (saved != null &&
        (listedPort == null ||
            saved.port == listedPort ||
            saved.direct?.port == listedPort)) {
      return saved;
    }
    return _freshTestCredential(
      deviceId: deviceId,
      serverCode: serverCode,
      profileCode: profileCode,
    );
  }

  /// A credential straight from the server, saved for next time; null when
  /// the server cannot be reached.
  Future<XrayClientResult?> _freshTestCredential({
    required String deviceId,
    required String serverCode,
    required String profileCode,
  }) async {
    final XrayCredentialStore store = ref.read(xrayCredentialStoreProvider);
    try {
      final XrayClientResult credential = await _repository.requestXrayClient(
        deviceId: deviceId,
        serverCode: serverCode,
        protocolProfileCode: profileCode,
      );
      await _remember(
        store,
        serverCode: serverCode,
        profileCode: profileCode,
        credential: credential,
      );
      return credential;
    } on NebulaApiException catch (error) {
      _testRefused = error.statusCode == 402 || error.statusCode == 403;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Another site for the SNI spoof, once the current one failed:
  /// [decoySiteCandidates], each through the real test of [credential], one
  /// after another so the extra engines do not slow the test into false
  /// failures; the first that answers, or null if none does.
  @override
  Future<String?> _findDecoySite(
    XrayClientResult credential,
    AdvancedSettings settings, {
    bool Function()? stop,
  }) async {
    final CdnDial dial = (await _cdnDialsFor(credential)).first;
    for (final String site in decoySiteCandidates.where(
      (String s) => s != settings.decoySni.site,
    )) {
      if (stop?.call() ?? false) {
        return null;
      }
      final ProtocolDelay delay = await _measureXray(
        credential,
        settings.copyWith(decoySni: settings.decoySni.copyWith(site: site)),
        dial,
      );
      if (delay.outcome == DelayOutcome.measured) {
        return site;
      }
      if (!ref.mounted) {
        return null;
      }
    }
    return null;
  }

  Future<ProtocolDelay> _measureXray(
    XrayClientResult credential,
    AdvancedSettings settings,
    CdnDial dial, [
    _PreConnectTest? quick,
  ]) async {
    try {
      return await _measure(
        await _probeConfig(credential, settings, dial),
        quick,
      );
    } catch (_) {
      return const ProtocolDelay.failed();
    }
  }

  /// The device has one WireGuard peer per server, which the server hands to
  /// whichever profile asks -- so one peer and one measurement answer for
  /// every WireGuard profile. Asking again per profile was refused while the
  /// first was still being applied, and read as unreachable. The peer is
  /// revoked again afterwards, as Disconnect revokes one, unless this device
  /// is connected on it.
  Future<void> _pingWireGuard({
    required String deviceId,
    required String serverCode,
    required List<AvailableProfile> profiles,
    required void Function(AvailableProfile, ProtocolDelay) record,
    _PreConnectTest? quick,
  }) async {
    final bool connected =
        state.tunnelEstablished &&
        state.connectedServerCode == serverCode &&
        state.peer != null;
    ProtocolDelay delay = const ProtocolDelay.failed();
    try {
      final WireGuardKeyPair keyPair = await _currentOrNewKeyPair();
      final WireGuardPeerStore peers = ref.read(wireGuardPeerStoreProvider);
      final WireGuardPeerResult peer = connected
          ? state.peer!
          : await peers.read(
                  serverCode: serverCode,
                  profileCode: profiles.first.code,
                  publicKey: keyPair.publicKeyBase64,
                ) ??
                await _repository.requestPeer(
                  deviceId: deviceId,
                  serverCode: serverCode,
                  protocolProfileCode: profiles.first.code,
                  publicKey: keyPair.publicKeyBase64,
                );
      if (!connected) {
        // Kept, as a connect keeps it: the next connect starts from it.
        await peers.write(
          serverCode: serverCode,
          profileCode: profiles.first.code,
          publicKey: keyPair.publicKeyBase64,
          peer: peer,
        );
      }
      delay = await _measure(
        renderWireGuardDelayProbeConfigJson(
          privateKeyBase64: keyPair.privateKeyBase64,
          peer: peer,
          extraHelp: ref.read(advancedSettingsControllerProvider).extraHelp,
        ),
        quick,
      );
    } catch (_) {
      // No peer is a failed test.
    }
    for (final AvailableProfile profile in profiles) {
      record(profile, delay);
    }
  }

  Future<ProtocolDelay> _measure(String config, _PreConnectTest? quick) async {
    try {
      return _delayFrom(
        await _xrayTunnel.measureDelay(
          config,
          url: quick?.url ?? _protocolTestUrl,
        ),
      );
    } catch (_) {
      return const ProtocolDelay.failed();
    }
  }
}
