part of 'devices_controller.dart';

/// Connecting and disconnecting: the automatic order, WireGuard and Xray
/// connects, cancel, and clearing up a tunnel left from before.
mixin _Connecting on _DevicesCore {
  /// The protocol test (_SpeedTests), run before Automatic chooses.
  Future<void> pingProtocols(
    String deviceId, {
    AvailableServer? server,
    bool measureSpeed,
    _PreConnectTest? quick,
  });

  @override
  Future<void> connect(String deviceId) async {
    _connectedDeviceId = deviceId;
    final bool rank = state.autoServer && !_keepServer;
    _keepServer = false;
    final String? serverCode = state.selectedServerCode;
    final String? profileCode = state.selectedProfileCode;
    if (serverCode == null || profileCode == null) {
      return;
    }
    if (!rank && (state.selectedServer?.maintenance ?? false)) {
      // Said before anything is registered or started: the server would
      // refuse, and this says why.
      state = state.copyWith(
        actionErrorMessage: () =>
            ref.read(appTextProvider).errorServerMaintenance,
      );
      return;
    }

    _connectClock
      ..reset()
      ..start();
    _mark('tap');
    _halfPassed.clear();
    final int attempt = ++_attemptCounter;
    _liveAttempt = attempt;
    final Future<void>? previous = _attemptRun;
    final Completer<void> run = Completer<void>();
    _attemptRun = run.future;
    // Shown as connecting from here on. Automatic tests first, and for those
    // seconds the screen said Off, with nothing to cancel, and then connected
    // as if by itself.
    state = state.copyWith(isSubmitting: true, actionErrorMessage: () => null);
    try {
      if (previous != null) {
        // A cancelled attempt can still be undoing what it started. Its
        // teardown landing after this one's tunnel came up would take the
        // new connection down with it, so this one waits its turn.
        await previous;
        if (!ref.mounted || _cancelled(attempt)) {
          return;
        }
        // Its teardown says "not connecting" at its end.
        state = state.copyWith(isSubmitting: true);
      }
      // Begun behind the kill switch's block, it ends connected or behind it
      // still: nothing on the way lifts it.
      _block.keep = state.internetBlocked || _block.standing;
      _neededNetwork = false;
      if (_block.keep) {
        state = state.copyWith(internetBlocked: false);
        // A session whose tunnel died holds the block itself until now.
        await _stopEngines();
        if (!ref.mounted || _cancelled(attempt)) {
          return;
        }
      }

      _network = await _networkName();
      if (!ref.mounted || _cancelled(attempt)) {
        return;
      }
      await _takeWhatWorkedHere();
      if (!ref.mounted || _cancelled(attempt)) {
        return;
      }
      if (profileCode == automaticProfileCode) {
        state = state.copyWith(choosing: true);
      }
      if (rank && profileCode == automaticProfileCode) {
        await _connectFastest(attempt: attempt, deviceId: deviceId);
      } else if (profileCode == automaticProfileCode) {
        await _connectAutomatically(
          attempt: attempt,
          deviceId: deviceId,
          serverCode: serverCode,
        );
      } else {
        await _connectProfile(
          attempt: attempt,
          deviceId: deviceId,
          serverCode: serverCode,
          profileCode: profileCode,
        );
      }
    } finally {
      if (_liveAttempt == attempt) {
        _liveAttempt = 0;
        // However it ended, it is not connecting any more.
        if (ref.mounted && (state.isSubmitting || state.choosing)) {
          state = state.copyWith(isSubmitting: false, choosing: false);
        }
      }
      if (ref.mounted && _block.keep) {
        await _afterBehindBlock();
      }
      run.complete();
      if (identical(_attemptRun, run.future)) {
        _attemptRun = null;
      }
    }
  }

  /// The end of a connect begun behind the block: connected, the new session
  /// has its own; if not, the screen says "Blocked" as before it.
  Future<void> _afterBehindBlock() async {
    if (state.tunnelEstablished) {
      _block.keep = false;
      return;
    }
    if (!await _blocking() || !ref.mounted || state.tunnelEstablished) {
      return;
    }
    await _block.allow(const <String>[]);
    if (!ref.mounted) {
      return;
    }
    final AppText text = ref.read(appTextProvider);
    state = state.copyWith(
      internetBlocked: true,
      // Where one of the protocols could not be tried for want of the network,
      // "none works" is more than this connect found out.
      actionErrorMessage:
          _neededNetwork &&
              state.actionErrorMessage == text.errorNoProtocolWorked
          ? () => text.errorBlockedNeedsNetwork
          : null,
    );
  }

  /// Whether a try of this connect stopped at [BlockedByKillSwitch].
  bool _neededNetwork = false;

  Future<void> _connectProfile({
    required int attempt,
    required String deviceId,
    required String serverCode,
    required String profileCode,
  }) async {
    if (_protocolCodeFor(profileCode) != wireguardProtocolCode ||
        wireGuardOnXray(ref.read(advancedSettingsControllerProvider))) {
      await _connectXray(
        attempt: attempt,
        deviceId: deviceId,
        serverCode: serverCode,
        protocolProfileCode: profileCode,
      );
    } else {
      await _connectWireGuard(
        attempt: attempt,
        deviceId: deviceId,
        serverCode: serverCode,
        protocolProfileCode: profileCode,
      );
    }
    if (!ref.mounted || _cancelled(attempt)) {
      return;
    }
    _neededNetwork =
        _neededNetwork ||
        state.actionErrorMessage ==
            ref.read(appTextProvider).errorBlockedNeedsNetwork;
    if (state.tunnelEstablished) {
      await _recordProtocol(serverCode, profileCode, ProtocolOutcome.success);
    } else if (!_block.standing &&
        // Behind the block the server and the network could not be asked.
        _aboutTheProtocol(state.actionErrorMessage)) {
      await _recordProtocol(serverCode, profileCode, ProtocolOutcome.failure);
    }
  }

  /// Whether a failed connect says something about the protocol, rather than
  /// the account, the server as a whole, or this device being offline --
  /// none of which another protocol would change, so none count against it.
  bool _aboutTheProtocol(String? error) {
    final AppText text = ref.read(appTextProvider);
    return error == text.errorTunnelNoTraffic ||
        error == text.errorWireguardNoHandshake ||
        error == text.errorServerCertificate;
  }

  @override
  Future<void> _recordProtocol(
    String serverCode,
    String profileCode,
    ProtocolOutcome outcome,
  ) async {
    if (_testedWarp != null) {
      return;
    }
    try {
      await ref
          .read(protocolHistoryStoreProvider)
          .record(_onNetwork(serverCode), profileCode, outcome);
    } catch (_) {
      // A record that could not be kept only costs ordering later.
    }
  }

  /// Automatic: one protocol after another until one carries traffic.
  ///
  /// First the one that last worked on this server, then the list's own
  /// order -- the last test's fastest first, no answer last, gRPC after the
  /// rest. Each try is a whole connect, whose own checks say whether traffic
  /// got through and undo it if not, so a failed try leaves nothing behind.
  /// Stops at once for what no other protocol would change: an allowance
  /// used up, or the server asking the device to slow down. Otherwise every
  /// protocol gets its try, for as long as [automaticBudgetProvider] allows.
  ///
  /// With [run] (Fastest, trying one server of several), only the best one
  /// not tried yet is tried. A protocol that carried data but failed the
  /// whole check is returned rather than connected, and nothing closing is
  /// said: the next server may pass the whole check.
  Future<String?> _connectAutomatically({
    required int attempt,
    required String deviceId,
    required String serverCode,
    _AutomaticRun? run,
  }) async {
    final bool settle = run == null;
    final _AutomaticRun tries =
        run ?? _AutomaticRun(ref.read(automaticBudgetProvider));
    final AvailableServer? server = state.servers
        .where((AvailableServer s) => s.code == serverCode)
        .firstOrNull;
    if (server == null || server.profiles.isEmpty) {
      return null;
    }
    // Without the hand-picked ones (see AvailableProfile.manualOnly), unless
    // a server offers nothing else.
    final Map<String, ProtocolDelay> measured = _delaysHere(serverCode);
    final List<AvailableProfile> pickable = server.profiles
        .where((AvailableProfile p) => automaticMayPick(p, measured[p.code]))
        .toList(growable: false);
    final List<AvailableProfile> encrypted = server.profiles
        .where((AvailableProfile p) => !p.unencrypted)
        .toList(growable: false);
    final List<AvailableProfile> candidates = pickable.isNotEmpty
        ? pickable
        : encrypted.isNotEmpty
        ? encrypted
        : server.profiles;
    String? lastWorked;
    try {
      final ConnectionRecord? record = await _records.read();
      if (record?.serverCode == serverCode) {
        lastWorked = record!.profileCode;
      }
    } catch (_) {
      // No history is the same as none.
    }
    Map<String, ProtocolHistory> history = <String, ProtocolHistory>{};
    try {
      history = ref
          .read(protocolHistoryStoreProvider)
          .forServer(_onNetwork(serverCode));
    } catch (_) {
      // No history is the same as none.
    }
    _recallTest(serverCode);
    // Nothing measured lately on this network (a fresh install, Wi-Fi left
    // for mobile data the first time):
    // test first, so the choice rests on this network today. Without it a
    // first connect took the list's default order (XHTTP first), and after a
    // restart Automatic went back to what had worked while Hysteria2 was
    // several times faster. Only before a tunnel is up, where the test goes
    // direct, and for a few seconds: the ranking uses what landed by then.
    if (tries.triedOn(serverCode).isEmpty &&
        !_testHoldsFor(server.code) &&
        // Behind the block nothing answers, which says nothing of a protocol.
        !_block.standing &&
        !state.tunnelEstablished) {
      await _testBeforeConnecting(deviceId, server);
      _mark('tested before connecting');
      if (!ref.mounted || _cancelled(attempt)) {
        return null;
      }
    }
    // Best quality first: this device's own record of
    // each protocol here, and the last test. The last one that worked leads
    // the input, so it wins a tie -- and with no record yet, the order is
    // the one Automatic always used.
    final Set<String> inbounds = <String>{...tries.inboundsOn(serverCode)};
    final List<AvailableProfile> order =
        rankByQuality(
              <AvailableProfile>[
                ...candidates.where(
                  (AvailableProfile p) => p.code == lastWorked,
                ),
                ...orderedProfiles(
                  candidates,
                  state.delaysFor(server.code),
                  pinging: false,
                ).where((AvailableProfile p) => p.code != lastWorked),
              ],
              history,
              state.delaysFor(server.code),
              DateTime.now().toUtc(),
              top: run?.top,
            )
            // A protocol and its ad-block twin are one inbound on the server: if
            // one carries nothing so does the other. Trying both spent half of
            // Automatic's tries on Cloudflare routes that were stalled, and the
            // one protocol that worked was never reached.
            .where((AvailableProfile p) => inbounds.add(_inboundOf(p.code)))
            .toList();
    tries.left[serverCode] = <String>[
      for (final AvailableProfile p in order) p.displayName,
    ];

    final AppText text = ref.read(appTextProvider);
    _choosingAutomatically = true;
    _dataOnlyProfile = null;
    // Known from before: it settles at once instead of proving it again.
    bool halfEverywhere = failedLately(
      history,
      blockedSitesEveryWayRecord,
      DateTime.now().toUtc(),
    );
    try {
      for (final AvailableProfile profile in order) {
        if (!ref.mounted || _cancelled(attempt)) {
          return null;
        }
        if (tries.outOfTime ||
            (_dataOnlyProfile != null &&
                (halfEverywhere ||
                    tries.triedOn(serverCode).length >= _triesWithFallback))) {
          break;
        }
        state = state.copyWith(actionErrorMessage: () => null);
        tries.started(serverCode, profile);
        await _connectProfile(
          attempt: attempt,
          deviceId: deviceId,
          serverCode: serverCode,
          profileCode: profile.code,
        );
        if (!ref.mounted || _cancelled(attempt)) {
          return null;
        }
        if (state.tunnelEstablished) {
          await _recordSites(serverCode, <String>[
            blockedSitesRecord,
            blockedSitesThrough(profile.code),
            if (halfEverywhere) blockedSitesEveryWayRecord,
          ], ProtocolOutcome.success);
          return null;
        }
        if (_endsEveryTry(state.actionErrorMessage)) {
          return null;
        }
        if (identical(profile, order.first) &&
            !_passedHalf(serverCode, profile.code)) {
          await _dropTest(serverCode);
        }
        if (_passedHalf(serverCode, profile.code)) {
          await _recordSites(serverCode, <String>[
            blockedSitesThrough(profile.code),
          ], ProtocolOutcome.failure);
          if (halfEverywhere || await _halfEverywhere(server)) {
            halfEverywhere = true;
            await _recordSites(serverCode, <String>[
              blockedSitesEveryWayRecord,
            ], ProtocolOutcome.failure);
          }
        }
        if (!settle) {
          break;
        }
      }
    } finally {
      _choosingAutomatically = false;
    }
    // None passed the whole check, but one carried data: its exit cannot
    // reach YouTube (a server inside Iran), which no protocol changes.
    final String? dataOnly = _dataOnlyProfile;
    _dataOnlyProfile = null;
    if (!settle) {
      return dataOnly;
    }
    if (dataOnly != null && ref.mounted && !_cancelled(attempt)) {
      state = state.copyWith(actionErrorMessage: () => null);
      await _connectProfile(
        attempt: attempt,
        deviceId: deviceId,
        serverCode: serverCode,
        profileCode: dataOnly,
      );
      if (!ref.mounted || _cancelled(attempt)) {
        return null;
      }
      if (state.tunnelEstablished) {
        state = state.copyWith(sitesMissing: _sitesThroughTunnel);
        return null;
      }
    }
    // The site the SNI spoof names may be the one thing blocked here.
    await _tryAnotherSite(
      attempt: attempt,
      deviceId: deviceId,
      server: server,
      tries: tries,
    );
    if (!ref.mounted || state.tunnelEstablished) {
      return null;
    }
    if (ref.mounted && !_cancelled(attempt)) {
      state = state.copyWith(
        isSubmitting: false,
        actionErrorMessage: () => text.errorNoProtocolWorked,
        automaticReport: _automaticReport(tries),
      );
    }
    return null;
  }

  /// After every protocol failed: once more with another site named by the
  /// SNI spoof, when that finds one.
  Future<void> _tryAnotherSite({
    required int attempt,
    required String deviceId,
    required AvailableServer server,
    required _AutomaticRun tries,
  }) async {
    bool stop() =>
        !ref.mounted ||
        _cancelled(attempt) ||
        tries.outOfTime ||
        _block.standing;
    if (stop()) {
      return;
    }
    final String? again = await _withAnotherSite(server, stop);
    if (again == null || !ref.mounted || _cancelled(attempt)) {
      return;
    }
    state = state.copyWith(actionErrorMessage: () => null);
    await _connectProfile(
      attempt: attempt,
      deviceId: deviceId,
      serverCode: server.code,
      profileCode: again,
    );
  }

  /// Finds another site for the SNI spoof when it is on and automatic: the
  /// protocol to connect with then, or null when there is nothing to look for
  /// or nothing got through.
  Future<String?> _withAnotherSite(
    AvailableServer server,
    bool Function() stop,
  ) async {
    final AdvancedSettings settings = ref.read(
      advancedSettingsControllerProvider,
    );
    if (!settings.decoySni.enabled || !settings.decoySni.auto) {
      return null;
    }
    final XrayCredentialStore store = ref.read(xrayCredentialStoreProvider);
    for (final AvailableProfile p in server.profiles) {
      if (p.manualOnly) {
        continue;
      }
      final XrayClientResult? saved = await _recalled(
        store,
        serverCode: server.code,
        profileCode: p.code,
      );
      if (saved == null || !decoySniApplies(saved, settings)) {
        continue;
      }
      final String? site = await _findDecoySite(saved, settings, stop: stop);
      _mark('spoof: ${site ?? 'no site passed'}');
      if (site == null || !ref.mounted) {
        return null;
      }
      await ref
          .read(advancedSettingsControllerProvider.notifier)
          .setFoundDecoySite(site);
      await _found(FoundOnNetwork.decoySite, site);
      return p.code;
    }
    return null;
  }

  bool _passedHalf(String serverCode, String profileCode) =>
      _halfPassed[serverCode]?.contains(profileCode) ?? false;

  /// Whether other sites go through the VPN at all: with "sanctioned services
  /// only" they do not, and say nothing about the server.
  @override
  bool get _sitesThroughTunnel =>
      ref.read(advancedSettingsControllerProvider).routingMode !=
      RoutingMode.sanctionedOnly;

  @override
  Future<void> _recordSites(
    String serverCode,
    List<String> records,
    ProtocolOutcome outcome,
  ) async {
    if (!_sitesThroughTunnel) {
      return;
    }
    for (final String record in records) {
      await _recordProtocol(serverCode, record, outcome);
    }
  }

  /// Whether the protocols that moved data but failed the whole check, now or
  /// within the week, say so of [server] itself. One way to it being throttled
  /// looks the same -- direct, small sites load and video stalls, while the
  /// CDN route is fine -- so they must have gone different ways, or no other
  /// way be left. A way not known counts as another one.
  Future<bool> _halfEverywhere(AvailableServer server) async {
    Map<String, ProtocolHistory> history = const <String, ProtocolHistory>{};
    try {
      history = ref
          .read(protocolHistoryStoreProvider)
          .forServer(_onNetwork(server.code));
    } catch (_) {
      // Only what this connect found, then.
    }
    final DateTime now = DateTime.now().toUtc();
    // A protocol and its ad-block twin are one inbound, with one answer.
    final Map<String, (bool, String?)> inbounds = <String, (bool, String?)>{};
    final XrayCredentialStore store = ref.read(xrayCredentialStoreProvider);
    for (final AvailableProfile p in server.profiles) {
      if (p.manualOnly) {
        continue;
      }
      String? way;
      if (p.protocolCode == wireguardProtocolCode) {
        way = server.publicHost;
      } else {
        final XrayClientResult? saved = await _recalled(
          store,
          serverCode: server.code,
          profileCode: p.code,
        );
        way = saved == null
            ? null
            : isCloudflareRoute(saved)
            ? 'cdn'
            : saved.serverAddress;
      }
      final (bool, String?)? twin = inbounds[_inboundOf(p.code)];
      inbounds[_inboundOf(p.code)] = (
        (twin?.$1 ?? false) ||
            _passedHalf(server.code, p.code) ||
            failedLately(history, blockedSitesThrough(p.code), now),
        way ?? twin?.$2,
      );
    }
    final Set<String?> gone = <String?>{};
    final Set<String?> left = <String?>{};
    int half = 0;
    for (final (bool passedHalf, String? way) in inbounds.values) {
      (passedHalf ? gone : left).add(way);
      half += passedHalf ? 1 : 0;
    }
    return half > 1 &&
        ((gone.contains('cdn') && gone.length > 1) ||
            (!left.contains(null) && gone.containsAll(left)));
  }

  /// Whether the last protocol test of [serverCode] still counts: taken on
  /// this network, and not too long ago.
  bool _testHoldsFor(String serverCode) {
    final ({String network, DateTime at})? taken = _testTaken;
    return state.delaysFor(serverCode).isNotEmpty &&
        taken != null &&
        taken.network == _network &&
        DateTime.now().difference(taken.at) < _testHolds;
  }

  /// Keeps what the last protocol test found, for the next launch and for
  /// when another server has been tested in between.
  @override
  Future<void> _keepTest() async {
    final String? server = state.protocolDelaysServer;
    final ({String network, DateTime at})? taken = _testTaken;
    // A network without a name could be any: its test is not for the next.
    if (server == null || taken == null || taken.network.isEmpty) {
      return;
    }
    final Map<String, ({int? milliseconds, double? megabits})> results =
        <String, ({int? milliseconds, double? megabits})>{
          for (final MapEntry<String, ProtocolDelay> e
              in state.protocolDelays.entries)
            if (e.value.outcome != DelayOutcome.testing &&
                !_withoutKey.contains(e.key))
              e.key: (
                milliseconds: e.value.milliseconds,
                megabits: e.value.megabits,
              ),
        };
    // Nothing answered: that was the line, not the protocols.
    final bool useful = results.values.any((r) => r.milliseconds != null);
    try {
      await ref
          .read(protocolHistoryStoreProvider)
          .saveTest(
            _onNetwork(server, taken.network),
            useful ? (at: taken.at.toUtc(), results: results) : null,
          );
    } catch (_) {
      // Not kept: the next launch tests again.
    }
  }

  /// Takes up the test kept for [serverCode] on this network, if it is newer
  /// than what is in hand and still says something.
  void _recallTest(String serverCode) {
    if (_testHoldsFor(serverCode) || state.pinging || _network.isEmpty) {
      return;
    }
    final ProtocolTest? kept = _keptTest(serverCode);
    if (kept == null) {
      return;
    }
    _testTaken = (network: _network, at: kept.at);
    state = state.copyWith(
      protocolDelaysServer: () => serverCode,
      protocolDelays: _delaysOf(kept),
    );
  }

  /// The test kept for [serverCode] on this network, while it holds.
  ProtocolTest? _keptTest(String serverCode) {
    if (_network.isEmpty) {
      return null;
    }
    try {
      final ProtocolTest? kept = ref
          .read(protocolHistoryStoreProvider)
          .test(_onNetwork(serverCode));
      return kept == null || DateTime.now().difference(kept.at) >= _testHolds
          ? null
          : kept;
    } catch (_) {
      return null;
    }
  }

  Map<String, ProtocolDelay> _delaysOf(ProtocolTest kept) =>
      <String, ProtocolDelay>{
        for (final MapEntry<String, ({int? milliseconds, double? megabits})> e
            in kept.results.entries)
          e.key: e.value.milliseconds == null
              ? const ProtocolDelay.failed()
              : ProtocolDelay.measured(
                  e.value.milliseconds!,
                  megabits: e.value.megabits,
                ),
      };

  /// What is known about [serverCode] on this network: the test in hand,
  /// else the one kept. Never one taken on another network.
  @override
  Map<String, ProtocolDelay> _delaysHere(String serverCode) {
    if (_testHoldsFor(serverCode)) {
      return state.delaysFor(serverCode);
    }
    final ProtocolTest? kept = _keptTest(serverCode);
    return kept == null ? const <String, ProtocolDelay>{} : _delaysOf(kept);
  }

  /// The protocol a kept test put first did not get through: the next
  /// connect tests again.
  Future<void> _dropTest(String serverCode) async {
    if (state.protocolDelaysServer == serverCode) {
      _testTaken = null;
    }
    try {
      await ref
          .read(protocolHistoryStoreProvider)
          .saveTest(_onNetwork(serverCode), null);
    } catch (_) {
      // It ends by itself.
    }
  }

  /// Remembers that [profileCode] turned out as slow as [to] in use, for as
  /// long as the test it corrects holds.
  @override
  Future<void> _lowerSpeed(
    String serverCode,
    String profileCode,
    double to,
  ) async {
    final ProtocolTest? kept = _keptTest(serverCode);
    final ({int? milliseconds, double? megabits})? was =
        kept?.results[profileCode];
    if (kept == null || was == null || to >= (was.megabits ?? 0)) {
      return;
    }
    if (state.protocolDelaysServer == serverCode) {
      _testTaken = null;
    }
    try {
      await ref.read(protocolHistoryStoreProvider).saveTest(
        _onNetwork(serverCode),
        (
          at: kept.at,
          results: <String, ({int? milliseconds, double? megabits})>{
            ...kept.results,
            profileCode: (milliseconds: was.milliseconds, megabits: to),
          },
        ),
      );
    } catch (_) {
      // Nowhere to keep it.
    }
  }

  /// The protocol test before a connect, for as long as it takes to know
  /// one that answers and [_firstAnswerGrace] more. Waiting for all of them
  /// made every first connect as slow as the one protocol a network blocks.
  Future<void> _testBeforeConnecting(
    String deviceId,
    AvailableServer server,
  ) async {
    if (state.pinging) {
      return; // The person's own test: its results rank as they land.
    }
    // What an earlier test on this network found stays where this one does
    // not reach, and so do the speeds, which this one does not measure.
    final Map<String, ProtocolDelay> before = _testTaken?.network == _network
        ? state.delaysFor(server.code)
        : const <String, ProtocolDelay>{};
    final _PreConnectTest test = _PreConnectTest(
      _onUnmetered ? _protocolTestUrl : _delayProbeUrl,
    );
    final Completer<void> enough = Completer<void>();
    void done() {
      if (!enough.isCompleted) {
        enough.complete();
      }
    }

    final Timer budget = Timer(_preConnectTestBudget, done);
    Timer? grace;
    test.onAnswer = () => grace ??= Timer(_firstAnswerGrace, done);
    // Round trips only: no download on every connect (data allowance).
    unawaited(
      pingProtocols(
        deviceId,
        server: server,
        measureSpeed: false,
        quick: test,
      ).then((_) => done(), onError: (Object _) => done()),
    );
    await enough.future;
    budget.cancel();
    grace?.cancel();
    test.ended = true;
    if (!ref.mounted) {
      return;
    }
    // Not asked to the end: untested, which is not the same as failed.
    final Map<String, ProtocolDelay> now = <String, ProtocolDelay>{};
    for (final MapEntry<String, ProtocolDelay> e
        in state.protocolDelays.entries) {
      final ProtocolDelay? old = before[e.key];
      final int? ms = e.value.milliseconds;
      if (ms != null) {
        now[e.key] = ProtocolDelay.measured(ms, megabits: old?.megabits);
      } else if (e.value.outcome != DelayOutcome.testing) {
        now[e.key] = e.value;
      } else if (old != null && old.outcome != DelayOutcome.testing) {
        now[e.key] = old;
      }
    }
    state = state.copyWith(pinging: false, protocolDelays: now);
    await _keepTest();
  }

  /// What [run] tried, and what it had no time for, by server when there was
  /// more than one.
  String _automaticReport(_AutomaticRun run) {
    final AppText text = ref.read(appTextProvider);
    // WARP is one entry with several ways to connect: those are the news, and
    // with a way set by hand there is none.
    if (run.tried.keys.every((String code) => code == kWarpServerCode)) {
      return _warpTried.isEmpty
          ? ''
          : text.automaticTried(_warpTried.join(', '));
    }
    String list(Map<String, List<String>> of) => <String>[
      for (final MapEntry<String, List<String>> e in of.entries)
        if (e.value.isNotEmpty)
          <String>[
            if (run.left.length > 1)
              '${state.servers.where((AvailableServer s) => s.code == e.key).firstOrNull?.displayName ?? e.key}:',
            <String>[
              ...e.value.take(_namedTries),
              // A subscription can hold hundreds.
              if (e.value.length > _namedTries)
                '+${e.value.length - _namedTries}',
            ].join(', '),
          ].join(' '),
    ].join(' · ');
    final String left = list(run.left);
    return <String>[
      text.automaticTried(list(run.tried)),
      if (left.isNotEmpty) text.automaticNotTried(left),
    ].join('\n');
  }

  /// What no other protocol or server would change: an allowance used up,
  /// the server asking the device to slow down, no network, or a refused VPN
  /// permission -- the person's answer, not the network's: the next try
  /// would ask again, and the closing "none got through" would hide why.
  bool _endsEveryTry(String? error) {
    final AppText text = ref.read(appTextProvider);
    return error == text.errorQuotaExhausted ||
        error == text.errorRateLimited ||
        error == text.errorOffline ||
        error == text.vpnPermissionNotGranted ||
        error ==
            text.errorProxyPortInUse(
              '${ref.read(advancedSettingsControllerProvider).localProxyPort}',
            );
  }

  /// Fastest: ranks the servers, then tries the best protocol of each, then
  /// the next best of each, until one carries traffic, nothing is left or
  /// [automaticBudgetProvider] runs out.
  ///
  /// The ranking (TCP round trip to each server, this device's record of
  /// what got through, the last real-delay and speed tests) is kept for
  /// [fastestRankingTtl] on the same network and taken again after that, or
  /// on another network. Each server tried is shown as the selection while
  /// it is tried, and the one that connects stays it.
  Future<void> _connectFastest({
    required int attempt,
    required String deviceId,
  }) async {
    final ServerLatencyController probe = ref.read(
      serverLatencyProvider.notifier,
    );
    final String network = await networkFingerprint();
    if (!ref.mounted || _cancelled(attempt)) {
      return;
    }
    final DateTime now = DateTime.now();
    final List<AvailableServer> candidates = state.servers
        .where(fastestCandidate)
        .toList();
    // Two protocols whose speed is known here are enough to choose by: nothing
    // is asked anything then.
    final bool speedsKnown =
        candidates
            .expand((AvailableServer s) => _delaysHere(s.code).values)
            .where((ProtocolDelay d) => (d.megabits ?? 0) > 0)
            .length >
        1;
    Future<void> measure() async {
      final ({String network, DateTime at})? compared = _comparedAt;
      state = state.copyWith(
        isSubmitting: true,
        actionErrorMessage: () => null,
      );
      // By speed, where a few megabytes cost nothing; on mobile data, or with
      // nothing measured, by the ping and what is already known.
      final bool measured =
          _onUnmetered &&
          !state.tunnelEstablished &&
          !(compared != null &&
              compared.network == _network &&
              now.difference(compared.at) < _testHolds) &&
          await _compareProtocols(deviceId, candidates);
      _mark('compared protocols');
      if (!ref.mounted || _cancelled(attempt)) {
        return;
      }
      if (!measured &&
          !ref
              .read(serverLatencyProvider)
              .freshFor(network, now, fastestRankingTtl)) {
        await probe.measure(candidates);
      }
    }

    // Behind the block no test gets out: by what is already known, then.
    if (!speedsKnown && !_block.standing) {
      await measure();
      if (!ref.mounted || _cancelled(attempt)) {
        return;
      }
    }
    ProtocolHistoryStore? histories;
    try {
      histories = ref.read(protocolHistoryStoreProvider);
    } catch (_) {
      // No history is the same as none.
    }
    Map<String, ProtocolHistory> history(String code) =>
        histories?.forServer(_onNetwork(code)) ??
        const <String, ProtocolHistory>{};
    List<AvailableServer> rank() => rankServers(
      servers: state.servers,
      latency: ref.read(serverLatencyProvider).results,
      history: history,
      delays: _delaysHere,
      now: now.toUtc(),
    );
    double top() => topSpeed(candidates, history, _delaysHere, now.toUtc());
    List<AvailableServer> ranked = rank();
    final AvailableProfile? quickest = ranked.isEmpty
        ? null
        : quickestOf(
            ranked.first,
            history(ranked.first.code),
            _delaysHere(ranked.first.code),
            now.toUtc(),
            top(),
          );
    // What was quickest here may be blocked by now, and then likely on every
    // server: finding out by connecting would take one long wait for each.
    if (speedsKnown &&
        !_block.standing &&
        quickest != null &&
        !await _stillAnswers(deviceId, ranked.first.code, quickest)) {
      if (!ref.mounted || _cancelled(attempt)) {
        return;
      }
      _mark('quickest is silent');
      for (final AvailableServer server in candidates) {
        await _dropTest(server.code);
      }
      _comparedAt = null;
      await measure();
      if (!ref.mounted || _cancelled(attempt)) {
        return;
      }
      ranked = rank();
    }
    if (!ref.mounted || _cancelled(attempt)) {
      return;
    }
    final AppText text = ref.read(appTextProvider);
    // A server that moved data but failed the whole check (its exit is
    // inside Iran): used only once every ranked server has failed it, so a
    // nearby server in Iran never wins over one that leaves the country.
    (String, String)? dataOnly;
    final _AutomaticRun tries = _AutomaticRun(
      ref.read(automaticBudgetProvider),
      top: top(),
    );
    // Named as not tried, should the time run out before its turn.
    for (final AvailableServer server in ranked) {
      final Set<String> inbounds = <String>{};
      tries.left[server.code] = <String>[
        for (final AvailableProfile p in server.profiles)
          if (automaticMayPick(p, _delaysHere(server.code)[p.code]) &&
              inbounds.add(_inboundOf(p.code)))
            p.displayName,
      ];
    }
    // Round by round, so every server is reached before any gets a second
    // protocol. A round that tried nothing new ends it.
    for (
      int round = 0, before = -1;
      before != tries.count &&
          !tries.outOfTime &&
          (dataOnly == null || round < fastestRoundsWithFallback);
      round++
    ) {
      before = tries.count;
      for (final AvailableServer server in ranked) {
        if (!ref.mounted || _cancelled(attempt)) {
          return;
        }
        if (tries.outOfTime) {
          break;
        }
        if (tries.left[server.code]?.isEmpty ?? false) {
          continue;
        }
        _showPicked(server.code);
        state = state.copyWith(
          isSubmitting: true,
          actionErrorMessage: () => null,
        );
        final String? partly = await _connectAutomatically(
          attempt: attempt,
          deviceId: deviceId,
          serverCode: server.code,
          run: tries,
        );
        if (ref.mounted && !_cancelled(attempt) && state.tunnelEstablished) {
          // The sites opened through this one: where they did not, it is
          // the server and not this network, and it goes last from now on.
          for (final String other in _halfPassed.keys) {
            if (other != server.code) {
              await _recordSites(other, <String>[
                blockedSitesRecord,
              ], ProtocolOutcome.failure);
            }
          }
          return;
        }
        if (!ref.mounted ||
            _cancelled(attempt) ||
            state.tunnelEstablished ||
            _endsEveryTry(state.actionErrorMessage)) {
          return;
        }
        if (partly != null) {
          dataOnly ??= (server.code, partly);
        }
      }
    }
    final (String, String)? fallback = dataOnly;
    if (fallback != null) {
      _showPicked(fallback.$1);
      state = state.copyWith(
        isSubmitting: true,
        actionErrorMessage: () => null,
      );
      await _connectProfile(
        attempt: attempt,
        deviceId: deviceId,
        serverCode: fallback.$1,
        profileCode: fallback.$2,
      );
      if (!ref.mounted || _cancelled(attempt)) {
        return;
      }
      if (state.tunnelEstablished) {
        state = state.copyWith(sitesMissing: _sitesThroughTunnel);
        return;
      }
    }
    if (!ref.mounted || _cancelled(attempt)) {
      return;
    }
    if (ranked.isNotEmpty) {
      _showPicked(ranked.first.code);
      await _tryAnotherSite(
        attempt: attempt,
        deviceId: deviceId,
        server: ranked.first,
        tries: tries,
      );
      if (!ref.mounted || _cancelled(attempt) || state.tunnelEstablished) {
        return;
      }
    }
    // Nothing got through on the servers ranked best: the figures are no
    // guide on this network now, and the next connect measures again.
    probe.expire();
    _comparedAt = null;
    state = state.copyWith(
      isSubmitting: false,
      actionErrorMessage: () => ranked.isEmpty
          ? text.errorServerMaintenance
          : text.errorNoProtocolWorked,
      automaticReport: _automaticReport(tries),
    );
  }

  /// Whether Cancel can do anything: a connect is in flight and has not been
  /// cancelled already. The Connecting screen also covers a disconnect, which
  /// is not something to cancel.
  bool get canCancelConnect => _liveAttempt != 0;

  /// Cancel on the Connecting screen.
  ///
  /// The screen goes back to Off at once. The attempt cannot be stopped
  /// mid-step -- a request already sent will be answered, a tunnel already
  /// starting will start, except on Windows, where that takes long enough to
  /// be told -- so it stands down at its next step and undoes what it got as
  /// far as. Waiting for that instead would keep somebody who
  /// pressed Cancel looking at Connecting for as long as a slow network takes
  /// to answer, which is exactly when they press it.
  @override
  void cancelConnect() {
    if (_liveAttempt == 0) {
      return;
    }
    _testStopped = true;
    _liveAttempt = 0;
    _xrayTunnel.abandonStart();
    state = state
        .withoutConnection(isSubmitting: false)
        .copyWith(choosing: false, internetBlocked: _block.keep);
  }

  @override
  bool _cancelled(int attempt) => attempt != _liveAttempt;

  /// Undoes what a cancelled connect got as far as: the tunnel, if it had
  /// started, and the credential, if the server [issued] one for it -- so
  /// nothing is left live on a server for a connection nobody wanted. One
  /// this device already held stays, as after a disconnect: without it, the
  /// next connect needs the API, which may be out of reach.
  ///
  /// Never touches the screen. Cancel already put it back to Off, and a
  /// connect started since may own it by now.
  Future<void> _undoCancelledConnect({
    required String deviceId,
    required String serverCode,
    required String profileCode,
    required bool xray,
    required bool tunnelStarted,
    required bool issued,
  }) async {
    if (tunnelStarted) {
      try {
        if (xray) {
          await _xrayTunnel.disconnect();
        } else {
          await _tunnel.disconnect();
        }
        // The same settle as a disconnect: the revoke below would otherwise
        // race Android switching the default route back.
        await Future<void>.delayed(const Duration(milliseconds: 600));
      } catch (_) {
        // Revoke regardless.
      }
    }
    if (!ref.mounted || !issued) {
      return;
    }
    try {
      if (xray) {
        await _revokeXrayClient(
          deviceId: deviceId,
          serverCode: serverCode,
          protocolProfileCode: profileCode,
        );
      } else {
        await ref
            .read(wireGuardPeerStoreProvider)
            .forget(serverCode: serverCode, profileCode: profileCode);
        await _repository.revokePeer(
          deviceId: deviceId,
          serverCode: serverCode,
        );
      }
    } catch (_) {
      // The server prunes a credential nobody connects with.
    }
  }

  /// A peer from the server, kept for the next connects.
  Future<WireGuardPeerResult> _askForPeer({
    required String deviceId,
    required String serverCode,
    required String profileCode,
    required String publicKey,
  }) async {
    final WireGuardPeerResult peer = await runGuarded(
      ref,
      () => _repository.requestPeer(
        deviceId: deviceId,
        serverCode: serverCode,
        protocolProfileCode: profileCode,
        publicKey: publicKey,
      ),
    );
    try {
      await ref
          .read(wireGuardPeerStoreProvider)
          .write(
            serverCode: serverCode,
            profileCode: profileCode,
            publicKey: publicKey,
            peer: peer,
          );
    } on Object {
      // Not kept: the next connect asks the server, as before.
    }
    return peer;
  }

  /// Gets what connecting to the selection takes -- its credentials and its
  /// servers' addresses -- while there is still a way to ask.
  @override
  Future<void> _fetchForNext(String deviceId) async {
    final bool xrayWireGuard = wireGuardOnXray(
      ref.read(advancedSettingsControllerProvider),
    );
    Future<void> fetch(String server, AvailableProfile p) async {
      final Iterable<String?> hosts;
      if (p.protocolCode == wireguardProtocolCode && !xrayWireGuard) {
        final String key = (await _currentOrNewKeyPair()).publicKeyBase64;
        final WireGuardPeerResult peer =
            await ref
                .read(wireGuardPeerStoreProvider)
                .read(
                  serverCode: server,
                  profileCode: p.code,
                  publicKey: key,
                ) ??
            await _askForPeer(
              deviceId: deviceId,
              serverCode: server,
              profileCode: p.code,
              publicKey: key,
            );
        hosts = <String?>[
          peer.publicEndpoint.replaceFirst(RegExp(r':\d+$'), ''),
        ];
      } else {
        final XrayClientResult? credential = await _testCredential(
          deviceId: deviceId,
          serverCode: server,
          profileCode: p.code,
        );
        if (credential == null) {
          return;
        }
        hosts = <String?>[
          credential.serverAddress,
          firstRouteOf(credential).serverAddress,
          credential.direct?.address,
        ];
      }
      for (final String? host in hosts.toSet()) {
        await ref.read(serverAddressLookupProvider)(host);
      }
    }

    // ponytail: the first two dozen; a subscription can hold hundreds, and
    // the ones left out only need the network opened first.
    final List<Future<void>> asking = <Future<void>>[
      for (final (String server, AvailableProfile p)
          in <(String, AvailableProfile)>[
            for (final AvailableServer s in state.servers)
              if (state.autoServer
                  ? fastestCandidate(s)
                  : s.code == state.selectedServerCode)
                for (final AvailableProfile p in s.profiles)
                  if (state.selectedProfileCode == automaticProfileCode
                      ? automaticMayPick(p, _delaysHere(s.code)[p.code])
                      : p.code == state.selectedProfileCode)
                    (s.code, p),
          ].take(24))
        fetch(server, p).catchError((Object _) {}),
    ];
    // What is missing by then, the next connect says it needs.
    await Future.wait(asking)
        .timeout(const Duration(seconds: 10), onTimeout: () => const <void>[]);
  }

  Future<void> _connectWireGuard({
    required int attempt,
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
    bool trySaved = true,
  }) async {
    // WireGuard is a VPN protocol with no proxy to run as. Connecting it as
    // a VPN anyway would quietly do the opposite of the switch.
    if (ref.read(advancedSettingsControllerProvider).connectionMode ==
        ConnectionMode.localProxy) {
      state = state.copyWith(
        actionErrorMessage: () =>
            ref.read(appTextProvider).errorWireguardNotProxy,
      );
      return;
    }
    state = state.copyWith(isSubmitting: true, actionErrorMessage: () => null);
    try {
      final WireGuardKeyPair keyPair = await _currentOrNewKeyPair();
      _mark('wireguard: key ready');
      // The peer this device already holds, first: the server keeps it
      // between connects, and asking it again is a round trip to the API and
      // on to the server's agent -- most of a WireGuard connect from Iran
      //, where v2rayNG starts from its saved config at once. A
      // saved peer that does not answer is forgotten and asked for below.
      final WireGuardPeerStore peers = ref.read(wireGuardPeerStoreProvider);
      WireGuardPeerResult? saved;
      if (trySaved) {
        try {
          saved = await peers.read(
            serverCode: serverCode,
            profileCode: protocolProfileCode,
            publicKey: keyPair.publicKeyBase64,
          );
        } on Object {
          saved = null;
        }
      }
      if (saved == null && _block.standing) {
        throw const BlockedByKillSwitch();
      }
      final WireGuardPeerResult result =
          saved ??
          await _askForPeer(
            deviceId: deviceId,
            serverCode: serverCode,
            profileCode: protocolProfileCode,
            publicKey: keyPair.publicKeyBase64,
          );
      _mark(
        saved != null ? 'wireguard: saved peer' : 'wireguard: peer from server',
      );
      if (!ref.mounted) {
        return;
      }
      if (_cancelled(attempt)) {
        await _undoCancelledConnect(
          deviceId: deviceId,
          serverCode: serverCode,
          profileCode: protocolProfileCode,
          xray: false,
          tunnelStarted: false,
          issued: saved == null,
        );
        return;
      }
      // The server-side peer is provisioned regardless of what happens
      // next -- record it even if bringing up the local tunnel fails, so
      // the user isn't shown "not connected" when the server actually did
      // accept them.
      state = state.copyWith(
        peer: () => result,
        connectedServerCode: () => serverCode,
        activeProtocolCode: () => wireguardProtocolCode,
        activeProfileCode: () => protocolProfileCode,
      );

      bool tunnelUp = false;
      String? tunnelError;
      try {
        await _stopLeftoverTunnel();
        final bool granted = await _tunnel.requestPermission();
        if (!granted) {
          tunnelError = ref.read(appTextProvider).vpnPermissionNotGranted;
        } else {
          await _tunnel.connect(
            renderWireGuardConfig(
              privateKeyBase64: keyPair.privateKeyBase64,
              peer: result,
              bypassLocalNetwork: ref
                  .read(protectionControllerProvider)
                  .bypassLocalNetwork,
              blockAds: ref.read(advancedSettingsControllerProvider).blockAds,
            ),
            excludedPackages: _excludedPackages,
            killSwitch: ref
                .read(protectionControllerProvider)
                .blockWhenVpnDrops,
          );
          tunnelUp = true;
          _mark('tunnel up');
        }
      } catch (error) {
        tunnelError = userFacingErrorMessage(error, ref.read(appTextProvider));
      }

      if (!ref.mounted) {
        return;
      }
      // A handshake alone is not traffic: on a network that lets the
      // server's packets in and drops the phone's, the phone answers the
      // server's handshakes and the tunnel still carries nothing, while the
      // screen says "Protected". This app's own requests go
      // through a WireGuard tunnel, so a plain one asks the question.
      if (!_cancelled(attempt) &&
          tunnelUp &&
          !(await _serverAnswered(attempt) &&
              await _tunnelCarriesTraffic(attempt, viaProxy: false)) &&
          !_cancelled(attempt)) {
        // The interface is up and the server never answered, so nothing
        // this device sends goes anywhere. Saying "Protected" over that is
        // the one thing this screen must not do: it looks connected, and
        // every app on the phone quietly stops working. Undo the connection,
        // server side included, and say why.
        if (!ref.mounted) {
          return;
        }
        state = state.copyWith(tunnelEstablished: true);
        await disconnect(deviceId, keepConnecting: true);
        // Data moved, only the page did not come: the peer is good, and a
        // fresh one would do the same.
        if (_choosingAutomatically &&
            _passedHalf(serverCode, protocolProfileCode)) {
          if (ref.mounted && !_cancelled(attempt)) {
            state = state.copyWith(
              isSubmitting: false,
              actionErrorMessage: () =>
                  ref.read(appTextProvider).errorTunnelNoTraffic,
            );
          }
          return;
        }
        if (saved != null) {
          if (!ref.mounted || _cancelled(attempt)) {
            return;
          }
          // The saved peer may be one the server has since removed: ask for
          // a fresh one, once, before saying the server does not answer. The
          // answer replaces the saved one, which stays when there is none: on
          // a network that blocks both, it is what another network needs.
          return await _connectWireGuard(
            attempt: attempt,
            deviceId: deviceId,
            serverCode: serverCode,
            protocolProfileCode: protocolProfileCode,
            trySaved: false,
          );
        }
        // A fresh peer that never answered is undone on the server too, and
        // not started from again.
        try {
          await peers.forget(
            serverCode: serverCode,
            profileCode: protocolProfileCode,
          );
          await _repository.revokePeer(
            deviceId: deviceId,
            serverCode: serverCode,
          );
        } catch (_) {
          // The server prunes a peer nobody connects with.
        }
        if (ref.mounted && !_cancelled(attempt)) {
          state = state.copyWith(
            isSubmitting: false,
            actionErrorMessage: () =>
                ref.read(appTextProvider).errorWireguardNoHandshake,
          );
        }
        return;
      }
      if (!ref.mounted) {
        return;
      }
      if (_cancelled(attempt)) {
        await _undoCancelledConnect(
          deviceId: deviceId,
          serverCode: serverCode,
          profileCode: protocolProfileCode,
          xray: false,
          tunnelStarted: tunnelUp,
          issued: saved == null,
        );
        return;
      }

      state = state.copyWith(
        isSubmitting: false,
        tunnelEstablished: tunnelUp,
        // Recorded only when this process saw the tunnel come up, so a
        // session it did not start reports no elapsed time rather than a
        // wrong one.
        tunnelEstablishedAt: () => tunnelUp ? DateTime.now() : null,
        // WireGuard never goes through WARP: said so when it was asked for.
        throughWarp: () =>
            tunnelUp &&
                ref.read(advancedSettingsControllerProvider).warp.throughWarp
            ? false
            : null,
        // Only the apps left outside change a WireGuard connection.
        traits: tunnelUp
            ? ConnectionTraits(bypassApps: _excludedPackages.length)
            : ConnectionTraits.none,
        actionErrorMessage: () => tunnelError,
      );
      if (tunnelUp) {
        _mark('protected');
        _watchTunnel();
        await _recordConnection();
      }
    } catch (error, stack) {
      _mark('connect error: ${error.runtimeType}');
      if (kDebugLogs) {
        appLog('$error\n$stack');
      }
      if (!ref.mounted || _cancelled(attempt)) {
        return;
      }
      state = state.copyWith(
        isSubmitting: false,
        actionErrorMessage: () =>
            userFacingErrorMessage(error, ref.read(appTextProvider)),
      );
    }
  }

  /// The network this connect is on, as the DNS tunnel's resolver lists
  /// name it; '' when it cannot be told.
  @override
  Future<String> _networkKey() async {
    try {
      // Bounded: a platform that never answers must not hold the connect.
      return await ref
          .read(dnsTunnelResolversProvider)
          .currentNetwork()
          .timeout(const Duration(seconds: 2));
    } on Object {
      return '';
    }
  }

  bool _xrayFailedAfter(String network) {
    try {
      return ref.read(lastWarpRouteProvider).xrayFailedAfter(network);
    } on Object {
      return false;
    }
  }

  /// The WARP route that carried data last on [network], if the store can
  /// say.
  WarpRoute? _lastWarpRoute(String network) {
    try {
      return ref.read(lastWarpRouteProvider).read(network);
    } on Object {
      return null;
    }
  }

  /// The Cloudflare dial that carried traffic last, if the store can say.
  CdnDial? _lastCdnDial(XrayClientResult result) {
    try {
      return ref
          .read(lastCdnDialProvider)
          .read(_network, direct: result.direct);
    } on Object {
      return null;
    }
  }

  /// The dials to try for [result], in order: the one that carried traffic
  /// last first (see [CdnDial]); one only, when there is one way to it.
  @override
  Future<List<CdnDial>> _cdnDialsFor(XrayClientResult result) async =>
      <CdnDial>[
        if (await _ipv6First(result)) CdnDial.serverIpv6,
        ...await _usualDialsFor(result),
      ];

  /// Whether [result]'s server is tried at its IPv6 address first: asked for,
  /// there to be used on both sides, and not known to carry nothing here.
  Future<bool> _ipv6First(XrayClientResult result) async {
    final AdvancedSettings settings = ref.read(
      advancedSettingsControllerProvider,
    );
    final String host = firstRouteOf(result).serverAddress;
    if (!settings.preferIpv6 ||
        // Nothing checks that a local proxy carries data, so a silent
        // address would not be left again.
        settings.connectionMode == ConnectionMode.localProxy ||
        result.transport == kWarpTransport ||
        result.dnsTunnel != null ||
        reachesServerThroughWarp(result, settings) ||
        (settings.cleanIp != null && settings.cleanIpHost == host) ||
        InternetAddress.tryParse(host) != null) {
      return false;
    }
    final DateTime? failed = _ipv6CarriedNothing['$_network $host'];
    if ((failed != null &&
            DateTime.now().difference(failed) < const Duration(hours: 1)) ||
        !await ref.read(deviceHasIpv6Provider)()) {
      return false;
    }
    final String? ip =
        serverIpv6Addresses[host] ??
        (_block.standing ? null : await ref.read(ipv6LookupProvider)(host));
    if (ip == null) {
      return false;
    }
    serverIpv6Addresses[host] = ip;
    return true;
  }

  /// Where a server's IPv6 address carried nothing, by network and server.
  /// IPv4 goes first there for an hour, so not every connect waits for it.
  final Map<String, DateTime> _ipv6CarriedNothing = <String, DateTime>{};

  @override
  void _ipv6Failed(XrayClientResult result) {
    final String host = firstRouteOf(result).serverAddress;
    serverIpv6Addresses.remove(host);
    _ipv6CarriedNothing['$_network $host'] = DateTime.now();
    _mark('route: IPv6 carried nothing, IPv4 next');
  }

  Future<List<CdnDial>> _usualDialsFor(XrayClientResult result) async {
    if (!_hasOtherDials(result)) {
      return const <CdnDial>[CdnDial.asGiven];
    }
    final AdvancedSettings settings = ref.read(
      advancedSettingsControllerProvider,
    );
    // Whoever picked an address of the CDN's asked for the CDN.
    final bool pinned =
        settings.cleanIp != null &&
        settings.cleanIpHost == result.serverAddress;
    return cdnDialOrder(
      lastWorked: _lastCdnDial(result) ?? (pinned ? CdnDial.asGiven : null),
      hasIpv6: await ref.read(deviceHasIpv6Provider)(),
      hasDirect: result.direct != null,
      directFirst: result.direct?.first ?? true,
      cloudflare: isCloudflareRoute(result),
    );
  }

  bool _hasOtherDials(XrayClientResult result) =>
      result.direct != null || isCloudflareRoute(result);

  /// [config] routed through the DNS tunnel: its engine on a free loopback
  /// port, Xray's outbound dialling that port. [own] is a pasted tunnel's
  /// details ([XrayClientResult.dnsTunnel]) instead of a server's.
  /// Points a rendered config at a DNS tunnel, the same one each time.
  Future<String Function(String config)> _throughDnsTunnel(
    String serverCode,
    String engine, {
    String? own,
  }) async {
    final Map<String, dynamic>? pasted = own == null
        ? null
        : jsonDecode(own) as Map<String, dynamic>;
    final DnsTunnelDetails? ownDetails = DnsTunnelDetails.fromJson(pasted);
    final List<DnsTunnelDetails> tunnels = <DnsTunnelDetails>[
      ?ownDetails,
      ...await ref.read(dnsTunnelStoreProvider).read(),
    ];
    final DnsTunnelDetails? details =
        ownDetails ?? dnsTunnelFor(tunnels, serverCode, engine);
    if (details == null) {
      throw StateError('No DNS tunnel details on this device');
    }
    // This network's tested list, retested first when it is a week old.
    // Resolvers are tested with CottenDNS; every engine uses the same list.
    final DnsTunnelResolvers resolvers = ref.read(dnsTunnelResolversProvider);
    final DnsTunnelDetails? tester = resolverTester(
      tunnels,
      ownDetails?.serverCode ?? serverCode,
    );
    final String network = tester == null || _block.standing
        ? await resolvers.currentNetwork()
        : await resolvers.ensureFresh(tester);
    // On a computer this app's own traffic goes through its tunnel: a test
    // still running would send its hundreds of questions through the DNS
    // tunnel itself and stall it. Android's app is
    // outside its VPN, so its tests go on there.
    if (defaultTargetPlatform != TargetPlatform.android) {
      await resolvers.stop();
    }
    final LocalProxy local = await LocalProxy.generate();
    final int port = _dnsTunnelPort = local.port;
    // The ones its link names first: its owner knows they reach it.
    final List<dynamic> named =
        pasted?['resolvers'] as List<dynamic>? ?? const <dynamic>[];
    final String list =
        '${<String>[for (final dynamic r in named) '$r\n'].join()}'
        '${await resolvers.current(network)}';
    return (String config) => withDnsTunnelConfig(
      config,
      details,
      port: port,
      resolvers: list,
      socks: ownDetails == null ? null : local,
      android: defaultTargetPlatform == TargetPlatform.android,
    );
  }

  Future<void> _connectXray({
    required int attempt,
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
    bool trySaved = true,
    List<CdnDial>? cdnDials,
    bool warpThroughAether = false,
    Set<String> sniCarriedNothing = const <String>{},
    List<WarpRoute>? warpRoutes,
    bool xrayFailed = false,
  }) async {
    state = state.copyWith(isSubmitting: true, actionErrorMessage: () => null);
    try {
      final XrayCredentialStore credentials = ref.read(
        xrayCredentialStoreProvider,
      );
      XrayClientResult result;
      bool fromSavedCredential = false;
      // The credential this phone already holds, first: the server hands the
      // same one back on every request, so asking before connecting only
      // adds a round trip to an API the network may be slowing -- 30 s on a
      // filtered day, against v2rayNG's instant start from its saved config
      //. The server is asked afterwards, in the background; a
      // saved credential that carries nothing is replaced by asking first.
      final XrayClientResult? saved = trySaved
          ? await _recalled(
              credentials,
              serverCode: serverCode,
              profileCode: protocolProfileCode,
            )
          : null;
      final bool usedSaved = saved != null;
      if (saved != null) {
        result = saved;
      } else if (_block.standing && !isOwnLinkCode(serverCode)) {
        throw const BlockedByKillSwitch();
      } else {
        try {
          result = await runGuarded(
            ref,
            () => _requestCredential(
              deviceId: deviceId,
              serverCode: serverCode,
              profileCode: protocolProfileCode,
            ),
          );
          await _remember(
            credentials,
            serverCode: serverCode,
            profileCode: protocolProfileCode,
            credential: result,
          );
        } on NebulaConnectivityException {
          // Nobody answered. The credential already on this phone is a UUID on
          // an inbound and stays valid until an admin revokes it, so the tunnel
          // can still come up -- which is the whole point when the API's
          // address is blocked and the tunnel is the only way back to it.
          //
          // ponytail: not re-checked with the server, because there is no
          // server to ask. A credential revoked in the meantime would raise a
          // tunnel that carries nothing, so the app says plainly that this
          // connection was made from saved credentials. If that becomes a real
          // failure rather than a theoretical one, probe through the local
          // proxy before reporting connected.
          final XrayClientResult? saved = await _recalled(
            credentials,
            serverCode: serverCode,
            profileCode: protocolProfileCode,
          );
          if (saved == null) {
            rethrow;
          }
          result = saved;
          fromSavedCredential = true;
        }
      }
      final bool issued = !usedSaved && !fromSavedCredential;
      if (!ref.mounted) {
        return;
      }
      if (_cancelled(attempt)) {
        await _undoCancelledConnect(
          deviceId: deviceId,
          serverCode: serverCode,
          profileCode: protocolProfileCode,
          xray: true,
          tunnelStarted: false,
          issued: issued,
        );
        return;
      }
      // Same honesty invariant as the WireGuard path -- the server-side
      // client is provisioned regardless of what happens next.
      state = state.copyWith(
        xrayClient: () => result,
        fromSavedCredential: fromSavedCredential,
        connectedServerCode: () => serverCode,
        // Not `wireguard`, which stands for the system's own client.
        activeProtocolCode: () => result.protocol == kOwnWireGuard
            ? kOwnWireGuard
            : _protocolCodeFor(protocolProfileCode) ?? protocolProfileCode,
        activeProfileCode: () => protocolProfileCode,
      );

      // Read at connect time, not watched: the config is built once per
      // connection, and watching would rebuild the controller and drop a live
      // tunnel whenever a setting changed. Held here so the state can record
      // the routing this connection was actually built with.
      AdvancedSettings settings = ref.read(advancedSettingsControllerProvider);
      // Automatic WARP: this connect runs the first route still to try, the
      // one that carried data on this network last time first.
      List<WarpRoute> routes = const <WarpRoute>[];
      if (warpRoutes == null) {
        _warpTried.clear();
      }
      String warpNetwork = '';
      final WarpRoute? tested = _testedWarp;
      if ((settings.warp.auto || tested != null) &&
          (result.transport == kWarpTransport ||
              reachesServerThroughWarp(result, settings))) {
        warpNetwork = _network;
        routes =
            warpRoutes ??
            (tested != null ? <WarpRoute>[tested] : null) ??
            warpRouteOrder(
              settings.warp,
              hasKeys:
                  await ref.read(warpIdentityReaderProvider)(settings.warp) !=
                  null,
              lastWorked: _lastWarpRoute(warpNetwork),
              xrayFailedAfter: _xrayFailedAfter(warpNetwork),
            );
        settings = settings.copyWith(
          warp: warpRouteSettings(settings.warp, routes.first),
        );
        _mark('warp: automatic, ${routes.first.name}');
        _warpTried.add(warpRouteLabel(routes.first));
      }
      if (result.transport == kWarpTransport) {
        // Which gateway answers is asked before the tunnel is up.
        await _block.allow(kWarpGatewayIpv4);
      }
      final bool sniAuto = await _chooseMasqueSni(
        result,
        sniCarriedNothing,
        settings.warp,
      );
      // The name it chose, saved: this connect uses it too.
      settings = settings.copyWith(
        warp: settings.warp.copyWith(masqueSni: _masqueSni),
      );
      // The dials still to try for this credential.
      final List<CdnDial> dials = cdnDials != null && _hasOtherDials(result)
          ? cdnDials
          : await _cdnDialsFor(result);
      final CdnDial dial = dials.first;
      _directRoute = dial == CdnDial.direct ? result.direct : null;
      _ipv6Route = dial == CdnDial.serverIpv6 ? result : null;
      if (dials.length > 1) {
        _mark('route: ${dial.name}');
      }
      bool tunnelUp = false;
      String? tunnelError;
      final bool proxyMode =
          settings.connectionMode == ConnectionMode.localProxy;
      LocalProxy? runningProxy;
      // Aether checks that data flows before it reports ready; Xray's own
      // WARP client does not, so then the health check does it as for a
      // server.
      bool aetherCarriesWarp = result.transport == kWarpTransport;
      bool engineFailed = false;
      try {
        await _stopLeftoverTunnel();
        // A local proxy needs no VPN consent, but it does need its port:
        // another app already listening there would leave the engine
        // unable to start, reported as nothing more than a failed connect.
        final bool portTaken =
            proxyMode &&
            await ref.read(loopbackPortProbeProvider)(settings.localProxyPort);
        final bool granted = proxyMode || await _xrayTunnel.requestPermission();
        if (portTaken) {
          tunnelError = ref
              .read(appTextProvider)
              .errorProxyPortInUse('${settings.localProxyPort}');
        } else if (!granted) {
          tunnelError = ref.read(appTextProvider).vpnPermissionNotGranted;
        } else {
          final LocalProxy localProxy = proxyMode
              ? await ref
                    .read(localProxyAccountStoreProvider)
                    .readOrCreate(settings.localProxyPort)
              : await ref.read(localProxyFactoryProvider)();
          _tunnelProxy = proxyMode ? null : localProxy;
          if (!_block.standing) {
            await ref.read(echServerRefreshProvider)(
              echConfigListFor(dialledAs(result, dial)),
            );
          }
          // WARP inside Xray needs the identity Aether registered; the
          // first connect, before there is one, is Aether's.
          WarpIdentity? warpIdentity =
              result.transport == kWarpTransport &&
                  !warpThroughAether &&
                  usesXrayWarp(settings.warp)
              ? await ref.read(warpIdentityReaderProvider)(settings.warp)
              : null;
          // Of Aether's recent gateways, the newest that still answers; a
          // pinned endpoint is the person's choice and is dialled as is.
          if (warpIdentity != null && settings.warp.endpoint == null) {
            final String? answering = await firstAnsweringGateway(
              warpGatewayCandidates(warpIdentity),
            );
            _mark('warp: gateway ${answering ?? 'none answered'}');
            if (answering != null) {
              warpIdentity = warpIdentity.preferring(answering);
            }
          }
          final WarpIdentity? identity = warpIdentity;
          String render(AdvancedSettings settings) =>
              renderXrayClientConfigJson(
                result,
                settings: settings,
                localProxy: localProxy,
                apiHosts: ref.read(apiHostsProvider),
                cdnDial: dial,
                warpIdentity: identity,
              );
          String config = render(settings);
          aetherCarriesWarp = aetherCarriesWarp && warpIdentity == null;
          String Function(String config)? throughDnsTunnel;
          if (isDnsTunnelProfile(protocolProfileCode)) {
            throughDnsTunnel = await _throughDnsTunnel(
              serverCode,
              dnsTunnelEngineOf(protocolProfileCode),
              own: result.dnsTunnel,
            );
            config = throughDnsTunnel(config);
          }
          await _xrayTunnel.connect(
            await ref.read(localSitesProvider.notifier).applyTo(config),
            excludedPackages: _excludedPackages,
            killSwitch: ref
                .read(protectionControllerProvider)
                .blockWhenVpnDrops,
            routes: _routes,
            // What people chose, not an internal code: it is the title in
            // the shade and the name in Android's own VPN line.
            sessionName: state.selectedServer?.displayName ?? serverCode,
            notificationShowsSpeed: ref
                .read(protectionControllerProvider)
                .notificationSpeed,
            disconnectLabel: ref.read(appTextProvider).ctaDisconnect,
            proxyOnly: proxyMode,
          );
          tunnelUp = true;
          _mark('tunnel up');
          final AdvancedSettings built = settings;
          final List<String> claimed = _routes;
          _applyRouting = proxyMode
              ? null
              : () async {
                  final AdvancedSettings now = ref
                      .read(advancedSettingsControllerProvider)
                      .copyWith(warp: built.warp);
                  // Another address to dial, or other routes to claim: those
                  // belong to the tunnel, not to its engine.
                  if (now.preferIpv6 != built.preferIpv6 ||
                      !listEquals(claimed, _routes)) {
                    return false;
                  }
                  _connectClock
                    ..reset()
                    ..start();
                  final String next = await ref
                      .read(localSitesProvider.notifier)
                      .applyTo(
                        throughDnsTunnel?.call(render(now)) ?? render(now),
                      );
                  if (!await _xrayTunnel.swapConfig(next)) {
                    return false;
                  }
                  _mark('routing: applied without reconnecting');
                  if (ref.mounted && state.isConnected) {
                    state = state.copyWith(
                      sanctionsOnly: routesSanctionsOnly(result, now),
                      traits: ConnectionTraits(
                        on: connectionTraits(result, now),
                        bypassSites: bypassRuleCount(now),
                        bypassApps: _excludedPackages.length,
                      ),
                    );
                    await _recordConnection();
                  }
                  return true;
                };
          runningProxy = proxyMode ? localProxy : null;
        }
      } catch (error) {
        tunnelError = userFacingErrorMessage(error, ref.read(appTextProvider));
        engineFailed = true;
      }

      if (!ref.mounted) {
        return;
      }
      // Hysteria2 signs in as it starts: no answer over IPv6 ends there.
      if (engineFailed &&
          !tunnelUp &&
          dial == CdnDial.serverIpv6 &&
          !_endsEveryTry(tunnelError) &&
          !_cancelled(attempt)) {
        _ipv6Failed(result);
        await _connectXray(
          attempt: attempt,
          deviceId: deviceId,
          serverCode: serverCode,
          protocolProfileCode: protocolProfileCode,
        );
        return;
      }
      // Automatic WARP: a route whose engine never came up (Aether found no
      // gateway, Psiphon never served) is a route that failed: the next one.
      // Not when the cause is not the route (no VPN permission, the proxy
      // port taken, offline): every route would fail the same way and the
      // reason would be lost.
      if (engineFailed &&
          !tunnelUp &&
          !_endsEveryTry(tunnelError) &&
          routes.length > 1 &&
          !_cancelled(attempt)) {
        _mark('warp: ${routes.first.name} did not start, next route');
        await _connectXray(
          attempt: attempt,
          deviceId: deviceId,
          serverCode: serverCode,
          protocolProfileCode: protocolProfileCode,
          sniCarriedNothing: sniCarriedNothing,
          warpRoutes: routes.sublist(1),
          xrayFailed: xrayFailed || routes.first == WarpRoute.xrayHttp2,
        );
        return;
      }
      // A saved credential the server has revoked can fail the start itself:
      // Hysteria2 logs in as it starts, so the tunnel never comes up and the
      // check below never runs. Asked here too, or the phone retried the dead
      // credential on every connect.
      if (!tunnelUp &&
          usedSaved &&
          !_cancelled(attempt) &&
          await _serverChangedCredential(
            deviceId: deviceId,
            serverCode: serverCode,
            profileCode: protocolProfileCode,
            saved: result,
          ) &&
          !_cancelled(attempt)) {
        await _connectXray(
          attempt: attempt,
          deviceId: deviceId,
          serverCode: serverCode,
          protocolProfileCode: protocolProfileCode,
          // Automatic: the route just tried, not the whole ladder again.
          warpRoutes: routes.isEmpty ? null : routes,
          xrayFailed: xrayFailed,
          sniCarriedNothing: sniCarriedNothing,
        );
        return;
      }
      // A local proxy carries only what is sent to it, so there is nothing
      // to check from here; a tunnel carries this app's requests too.
      if (!_cancelled(attempt) &&
          tunnelUp &&
          runningProxy == null &&
          !await _tunnelCarriesTraffic(
            attempt,
            slow: isDnsTunnelProfile(protocolProfileCode),
            engineCheckedData: aetherCarriesWarp,
          ) &&
          !_cancelled(attempt)) {
        // Xray's tunnel is up the moment the engine starts, whether or not
        // the server is there. Seen on Windows with saved credentials for a
        // server that was gone: "Protected" for a minute and a half while
        // every lookup failed. Undo it, as WireGuard's missing handshake is.
        if (!ref.mounted) {
          return;
        }
        state = state.copyWith(tunnelEstablished: true);
        // Still "Connecting" on screen: what follows is usually another try
        // (the next dial, a credential the server changed, the next API
        // route). Shown as Off in between, every first connect after a
        // server change flashed Off for a second.
        await disconnect(deviceId, keepConnecting: true);
        if (!ref.mounted) {
          return;
        }
        if (_cancelled(attempt)) {
          await _undoCancelledConnect(
            deviceId: deviceId,
            serverCode: serverCode,
            profileCode: protocolProfileCode,
            xray: true,
            tunnelStarted: false,
            issued: issued,
          );
          return;
        }
        // Some MASQUE server names are cut only after the handshake: the
        // check before the connect passed this one, the traffic did not.
        final String sni = _masqueSni;
        final Set<String> carriedNothing = <String>{...sniCarriedNothing, sni};
        final bool namesLeft = masqueSniCandidates.any(
          (String n) => !carriedNothing.contains(n),
        );
        // Automatic WARP, answered and then stalled on data: the carrier gets
        // through, so another name on this route comes before another
        // carrier. Measured on new installs over mobile data: HTTP/3 with
        // www.cloudflare.com stalled like this in two of three first
        // connects, and moving on to HTTP/2, cut there, ended Off.
        if (routes.isNotEmpty &&
            sniAuto &&
            _lastCheckAnsweredThenStalled &&
            namesLeft &&
            !_cancelled(attempt)) {
          _mark('warp: $sni answered then stalled, next server name');
          await _connectXray(
            attempt: attempt,
            deviceId: deviceId,
            serverCode: serverCode,
            protocolProfileCode: protocolProfileCode,
            sniCarriedNothing: carriedNothing,
            warpRoutes: routes,
            xrayFailed: xrayFailed,
          );
          return;
        }
        // Automatic WARP: the next route, with the same server name; the
        // carrier is what a network cuts most often.
        if (routes.length > 1 && !_cancelled(attempt)) {
          _mark('warp: ${routes.first.name} carried nothing, next route');
          await _connectXray(
            attempt: attempt,
            deviceId: deviceId,
            serverCode: serverCode,
            protocolProfileCode: protocolProfileCode,
            sniCarriedNothing: sniCarriedNothing,
            warpRoutes: routes.sublist(1),
            xrayFailed: xrayFailed || routes.first == WarpRoute.xrayHttp2,
          );
          return;
        }
        // A name that passes the handshake and is cut after it: the next
        // name. Automatic gets there only once its routes are spent, so
        // HTTP/3 is not kept waiting behind names when a network cuts
        // HTTP/2 itself; each further name gets one HTTP/2 try, through
        // Aether, which also looks for a gateway.
        // WireGuard has no server name, so after it, the names left are
        // tried over HTTP/2 all the same.
        // Testing one route, HTTP/2 must not answer for another.
        final bool namesApply =
            (tested == null || tested == WarpRoute.aetherHttp2) &&
            (sniAuto ||
                (routes.isNotEmpty &&
                    routes.first == WarpRoute.aetherWireguard &&
                    ref
                        .read(advancedSettingsControllerProvider)
                        .warp
                        .masqueSniAuto));
        if (namesApply &&
            routes.length <= 1 &&
            namesLeft &&
            !_cancelled(attempt)) {
          _mark('warp: $sni carried nothing, next server name');
          await _connectXray(
            attempt: attempt,
            deviceId: deviceId,
            serverCode: serverCode,
            protocolProfileCode: protocolProfileCode,
            warpThroughAether: warpThroughAether,
            sniCarriedNothing: carriedNothing,
            warpRoutes: routes.isEmpty
                ? null
                : const <WarpRoute>[WarpRoute.aetherHttp2],
            xrayFailed: xrayFailed,
          );
          return;
        }
        // WARP inside Xray dials the gateway Aether last used; one that has
        // since been blocked carries nothing. The same WARP once more through
        // Aether, which looks for a gateway that answers and records it for
        // the next Xray connect. Automatic has tried Aether already.
        if (routes.isEmpty &&
            !aetherCarriesWarp &&
            result.transport == kWarpTransport &&
            !_cancelled(attempt)) {
          _mark('warp: xray carried nothing, aether looks for a gateway');
          await _connectXray(
            attempt: attempt,
            deviceId: deviceId,
            serverCode: serverCode,
            protocolProfileCode: protocolProfileCode,
            warpThroughAether: true,
          );
          return;
        }
        // The same credential, dialled the next way: at the server itself or
        // through its CDN, where each firewall lets a different shape through.
        if (dial == CdnDial.serverIpv6) {
          _ipv6Failed(result);
        }
        if (dials.length > 1 && !_cancelled(attempt)) {
          await _connectXray(
            attempt: attempt,
            deviceId: deviceId,
            serverCode: serverCode,
            protocolProfileCode: protocolProfileCode,
            cdnDials: dials.sublist(1),
            warpRoutes: routes.isEmpty ? null : routes,
            xrayFailed: xrayFailed,
            sniCarriedNothing: routes.isEmpty
                ? const <String>{}
                : carriedNothing,
          );
          return;
        }
        // Data moved, only the page did not come: the credential is good, the
        // server is reached and the device is online. Asking about each took
        // eight seconds for every protocol Automatic tried.
        if (_choosingAutomatically &&
            _passedHalf(serverCode, protocolProfileCode) &&
            !_cancelled(attempt)) {
          state = state.copyWith(
            isSubmitting: false,
            actionErrorMessage: () =>
                ref.read(appTextProvider).errorTunnelNoTraffic,
          );
          return;
        }
        // A saved credential the server has since changed carries nothing:
        // ask the server, as every connect used to, and try once more only
        // if it hands out something different. The same one again would
        // just double the wait on a network that blocks this protocol.
        if (usedSaved &&
            !_cancelled(attempt) &&
            await _serverChangedCredential(
              deviceId: deviceId,
              serverCode: serverCode,
              profileCode: protocolProfileCode,
              saved: result,
            ) &&
            !_cancelled(attempt)) {
          await _connectXray(
            attempt: attempt,
            deviceId: deviceId,
            serverCode: serverCode,
            protocolProfileCode: protocolProfileCode,
            warpRoutes: routes.isEmpty ? null : routes,
            xrayFailed: xrayFailed,
            sniCarriedNothing: routes.isEmpty
                ? const <String>{}
                : carriedNothing,
          );
          return;
        }
        // Nothing gets through a tunnel on a device that is not online at
        // all either -- in offline mode, from a saved credential, nothing
        // else would have noticed. That is not a blocked protocol, and the
        // next protocol would not help.
        // Off screen on Android this app's own requests may be held back
        // (see trafficCheckMeaningfulProvider): a connect finished there
        // called an online phone offline. Its checks are not
        // asked, and the failure is put as what is known -- nothing got
        // through the tunnel.
        final bool inFront = ref.read(trafficCheckMeaningfulProvider)();
        final bool online =
            !inFront ||
            _block.standing ||
            await ref.read(deviceOnlineProvider)();
        // Online: then which step to the server failed, if any, says more
        // than "may be blocking it".
        // The tunnel's address came from the API's route in use. Asked again
        // over the next one (a CDN), the API hands out a
        // tunnel through that one instead -- the way past an address that is
        // throttled rather than blocked. Only then is it tried: the same
        // credential over again would carry nothing over again.
        // Not for the DNS tunnel: every route hands out the same tunnel, so
        // each move only repeated a two-and-a-half-minute try (a Soar
        // connect that carried nothing sat at Connecting for ten minutes).
        while (online &&
            !_block.standing &&
            !isDnsTunnelProfile(protocolProfileCode) &&
            ref.mounted &&
            !_cancelled(attempt) &&
            ref.read(moveApiRouteProvider)()) {
          if (!await _serverChangedCredential(
                deviceId: deviceId,
                serverCode: serverCode,
                profileCode: protocolProfileCode,
                saved: result,
              ) ||
              _cancelled(attempt)) {
            continue;
          }
          await _connectXray(
            attempt: attempt,
            deviceId: deviceId,
            serverCode: serverCode,
            protocolProfileCode: protocolProfileCode,
            warpRoutes: routes.isEmpty ? null : routes,
            xrayFailed: xrayFailed,
            sniCarriedNothing: routes.isEmpty
                ? const <String>{}
                : carriedNothing,
          );
          return;
        }
        final ServerReach reach = online && inFront && !_block.standing
            ? await ref.read(serverReachProvider)(result)
            : ServerReach.reachable;
        if (ref.mounted && !_cancelled(attempt)) {
          final AppText text = ref.read(appTextProvider);
          state = state.copyWith(
            isSubmitting: false,
            actionErrorMessage: () => !online
                ? text.errorOffline
                : switch (reach) {
                    ServerReach.nameNotFound => text.errorServerNameNotFound,
                    ServerReach.unreachable => text.errorServerUnreachable,
                    ServerReach.certificateRejected =>
                      text.errorServerCertificate,
                    ServerReach.reachable => text.errorTunnelNoTraffic,
                  },
          );
        }
        return;
      }
      if (!ref.mounted) {
        return;
      }
      if (_cancelled(attempt)) {
        await _undoCancelledConnect(
          deviceId: deviceId,
          serverCode: serverCode,
          profileCode: protocolProfileCode,
          xray: true,
          tunnelStarted: tunnelUp,
          issued: issued,
        );
        return;
      }
      if (tunnelUp && sniAuto) {
        // Only now: a name can pass the handshake and be cut after it.
        await _found(FoundOnNetwork.masqueSni, settings.warp.masqueSni);
      }
      if (tunnelUp && routes.isNotEmpty && tested == null) {
        try {
          await ref
              .read(lastWarpRouteProvider)
              .write(
                warpNetwork,
                routes.first,
                // Not tried on this connect: what the last one found stands.
                xrayFailed:
                    xrayFailed ||
                    (routes.first != WarpRoute.xrayHttp2 &&
                        _xrayFailedAfter(warpNetwork)),
              );
        } on Object {
          // A hint for next time; the connection does not depend on it.
        }
      }
      // Not a direct route that has stalled on real data by now.
      if (tunnelUp &&
          _hasOtherDials(result) &&
          dial != CdnDial.serverIpv6 &&
          (dial != CdnDial.direct || _directRoute != null)) {
        try {
          await ref
              .read(lastCdnDialProvider)
              .write(_network, dial, direct: result.direct);
        } on Object {
          // A hint for next time; the connection does not depend on it.
        }
      }
      state = state.copyWith(
        isSubmitting: false,
        tunnelEstablished: tunnelUp,
        // Recorded only when this process saw the tunnel come up, so a
        // session it did not start reports no elapsed time rather than a
        // wrong one.
        tunnelEstablishedAt: () => tunnelUp ? DateTime.now() : null,
        sanctionsOnly: tunnelUp && routesSanctionsOnly(result, settings),
        // The way it went, which is what the screens show and test.
        xrayClient: () => dialledAs(result, dial),
        // From the config this tunnel was built with: if WARP could not
        // start, the connection fails rather than going around it.
        // Nothing to say for WARP itself: that connection is WARP.
        throughWarp: () =>
            tunnelUp &&
                settings.warp.throughWarp &&
                result.transport != kWarpTransport
            ? reachesServerThroughWarp(result, settings)
            : null,
        traits: tunnelUp
            ? ConnectionTraits(
                on: connectionTraits(result, settings),
                bypassSites: bypassRuleCount(settings),
                // A local proxy carries only what is sent to it.
                bypassApps: runningProxy == null ? _excludedPackages.length : 0,
              )
            : ConnectionTraits.none,
        localProxy: () => runningProxy,
        actionErrorMessage: () => tunnelError,
      );
      if (tunnelUp) {
        _mark('protected');
        _watchTunnel();
        await _recordConnection();
        // What the Cloudflare address scan tests. Learned here, on every
        // CDN connection: learned only by opening that screen while
        // connected, a connect-then-disconnect left it saying "connect
        // once".
        if (cdnTransports.contains(result.transport)) {
          unawaited(
            ref
                .read(advancedSettingsControllerProvider.notifier)
                .rememberCdnHost(result.serverAddress),
          );
        }
        if (usedSaved) {
          unawaited(
            _confirmWithServer(
              deviceId: deviceId,
              serverCode: serverCode,
              profileCode: protocolProfileCode,
            ),
          );
        }
      }
    } catch (error, stack) {
      _mark('connect error: ${error.runtimeType}');
      if (kDebugLogs) {
        appLog('$error\n$stack');
      }
      if (!ref.mounted || _cancelled(attempt)) {
        return;
      }
      state = state.copyWith(
        isSubmitting: false,
        actionErrorMessage: () =>
            userFacingErrorMessage(error, ref.read(appTextProvider)),
      );
    }
  }

  /// Takes down a tunnel this app left running, before starting another.
  ///
  /// A tunnel outlives the screen that started it, so reopening the app
  /// can find one up that this run knows nothing about. The Xray plugin
  /// cannot start over it: it stops the old service, starts the core,
  /// reports CONNECTED -- and then the old service's shutdown lands on the
  /// new core, and the screen read "Protected" with no tunnel at all.
  ///
  /// So stop first, and wait until Android no longer lists a VPN: the same
  /// sequence as disconnecting and connecting again by hand, which works.
  /// Only when this app holds VPN consent, because consent is held by one
  /// app at a time -- a VPN that is up while this app holds it is this
  /// app's, and anyone else's is left for Android's own consent dialog.
  ///
  /// Never fails a connect. The wait is bounded: a WireGuard tunnel from an
  /// earlier run belongs to a backend object that is gone and cannot be
  /// stopped from here, and the watch started after connecting reports
  /// honestly on whatever happens next.
  @override
  Future<void> _stopLeftoverTunnel() async {
    try {
      // Unknown is stopped too: the stops below only ever reach this app's
      // own engines, so they cannot take anyone else's VPN down.
      final VpnOwner? vpn = await _tunnel.activeVpn();
      final int? proxyPort = (await _records.read())?.localProxyPort;
      final Future<bool> Function(int) portOpen = ref.read(
        loopbackPortProbeProvider,
      );
      final bool proxyUp = proxyPort != null && await portOpen(proxyPort);
      if (!proxyUp && (vpn == VpnOwner.none || vpn == VpnOwner.other)) {
        return;
      }
      _stopWatchingTunnel();
      for (final Future<void> Function() stop in <Future<void> Function()>[
        _xrayTunnel.disconnect,
        _tunnel.disconnect,
      ]) {
        try {
          await stop();
        } catch (_) {
          // The other engine may be the one that was running.
        }
      }
      final Duration step = ref.read(tunnelSettleStepProvider);
      for (int waited = 0; waited < 25; waited++) {
        final bool stillProxy = proxyPort != null && await portOpen(proxyPort);
        if (!stillProxy && await _tunnel.activeVpn() != VpnOwner.own) {
          break;
        }
        await Future<void>.delayed(step);
      }
      await _forgetConnection();
      // The interface closes a moment before the old service is destroyed,
      // and its teardown stops whatever core is running in the process --
      // including a new one started in that moment.
      await Future<void>.delayed(step * 4);
    } catch (_) {
      // A question the platform could not answer is not a reason to refuse
      // to connect.
    }
  }

  /// Replaces a connection raised from a saved credential with a fresh one,
  /// once the server can be reached again.
  ///
  /// Measured on a phone: a tunnel raised while the phone had no network at
  /// all -- connect-on-launch in airplane mode -- never carried traffic after
  /// the network came back, while one raised online survived the same drop.
  /// Reconnecting as soon as the server answers again fixes that, and swaps a
  /// credential nobody confirmed for one the server just issued.
  ///
  /// Does nothing for a connection the server already issued, or while the
  /// server stays unreachable -- then the saved credential is all there is.
  Future<void> refreshAfterOffline(String? deviceId) async {
    if (deviceId == null ||
        !state.fromSavedCredential ||
        !state.tunnelEstablished ||
        state.isSubmitting) {
      return;
    }
    // One that carries traffic is confirmed by that; it used to be taken
    // down all the same.
    final bool works = await _tunnelAnswers();
    if (!ref.mounted || !state.tunnelEstablished || state.isSubmitting) {
      return;
    }
    if (works) {
      state = state.copyWith(fromSavedCredential: false);
      return;
    }
    if (_staysUp) {
      return;
    }
    await disconnect(deviceId);
    _keepServer = true;
    await connect(deviceId);
  }

  @override
  Future<void> disconnect(
    String deviceId, {
    bool keepConnecting = false,
    bool keepBlock = false,
  }) async {
    if (!keepConnecting) {
      _block.keep = keepBlock;
    }
    final String? serverCode = state.connectedServerCode;
    if (serverCode == null) {
      return;
    }
    final String? protocolCode = state.activeProtocolCode;
    final bool isXray = protocolCode != wireguardProtocolCode;
    final bool askWhy =
        !keepConnecting &&
        state.stall == TunnelStall.silent &&
        !ref.read(freeModeProvider) &&
        !isOwnLinkCode(serverCode);

    _connectClock
      ..reset()
      ..start();
    _mark('disconnect: tap');
    _applyRouting = null;
    state = state.copyWith(isSubmitting: true, actionErrorMessage: () => null);
    if (state.tunnelEstablished) {
      try {
        if (isXray) {
          await _xrayTunnel.disconnect();
        } else {
          await _tunnel.disconnect();
        }
        await _forgetConnection();
      } catch (error) {
        _mark(
          'disconnect: the tunnel did not stop cleanly: ${error.runtimeType}',
        );
        if (!keepConnecting && await _stillUp()) {
          // Windows' permission prompt answered with No, say: everything
          // still goes through the tunnel, so the screen must not say Off.
          state = state.copyWith(
            isSubmitting: false,
            actionErrorMessage: () =>
                userFacingErrorMessage(error, ref.read(appTextProvider)),
          );
          return;
        }
      }
    }
    // Off on screen as soon as traffic has stopped. Waiting for the server
    // made a disconnect take as long as the link to the control plane, which
    // on a slow day was seconds: v2rayNG's is instant.
    state = state.withoutConnection(
      // Cancel may have been pressed while the tunnel was coming down.
      isSubmitting: keepConnecting && _liveAttempt != 0,
      actionErrorMessage: state.actionErrorMessage,
    );
    if (keepBlock && await _blocking() && ref.mounted) {
      state = state.copyWith(internetBlocked: true);
    } else if (!_block.keep) {
      await _block.release();
    }
    _mark('disconnect: off');
    if (askWhy) {
      unawaited(_sayWhySilent());
    }
    // Nothing is given back: an Xray credential and a WireGuard peer are
    // both kept, so the next connect starts from the saved copy at once. The
    // server removes them on sign-out, by an admin, or when the account's
    // access or data runs out -- for every credential the device holds.
  }

  Future<bool> _stillUp() async {
    try {
      return await _tunnel.activeVpn() == VpnOwner.own;
    } catch (_) {
      return false;
    }
  }

  /// Looks up the currently selected server's profile to find which
  /// protocol it provisions -- the picker only tracks profile codes, not
  /// protocol codes, so this is the one place that needs to cross-reference
  /// [DevicesState.selectedServer].
  String? _protocolCodeFor(String profileCode) {
    for (final AvailableProfile profile
        in state.selectedServer?.profiles ?? const <AvailableProfile>[]) {
      if (profile.code == profileCode) {
        return profile.protocolCode;
      }
    }
    return null;
  }

  /// For a connection through WARP over MASQUE with the server name left
  /// automatic: the name that gets through now (none of [carriedNothing]),
  /// saved, so this connect, the next one and WARP settings all use it.
  /// Nothing passing: left as it is. True when the name is automatic here.
  String get _masqueSni =>
      _testSni ?? ref.read(advancedSettingsControllerProvider).warp.masqueSni;

  /// Connects WARP over [route] alone, asks [measure] through it, and
  /// disconnects: `up` is false when it did not connect, with `stalled` when
  /// it answered and then lost the data. `sni` is the server name it used.
  /// Null when there was nothing to try or the person stopped it.
  ///
  /// The connect is the real one, so a result means what choosing that route
  /// gives. The selection and every saved setting stay as they are.
  Future<({bool up, bool stalled, String? sni, T? measured})?> tryWarpRoute<T>(
    String deviceId,
    WarpRoute route,
    Future<T> Function() measure,
  ) async {
    if (!state.servers.any((AvailableServer s) => s.code == kWarpServerCode) ||
        _testedWarp != null ||
        state.isConnected ||
        state.isSubmitting) {
      return null;
    }
    final DevicesState before = state;
    _testedWarp = route;
    _testSni = null;
    _testStopped = false;
    _lastCheckAnsweredThenStalled = false;
    state = state.copyWith(
      autoServer: false,
      selectedServerCode: () => kWarpServerCode,
      // As Automatic, which waits until real data has moved.
      selectedProfileCode: () => automaticProfileCode,
    );
    final Timer limit = Timer(ref.read(automaticBudgetProvider), () {
      final bool stopped = _testStopped;
      cancelConnect();
      _testStopped = stopped;
    });
    try {
      await connect(deviceId);
      limit.cancel();
      if (!ref.mounted || _testStopped) {
        return null;
      }
      if (!state.tunnelEstablished) {
        return (
          up: false,
          stalled: _lastCheckAnsweredThenStalled,
          sni: null,
          measured: null,
        );
      }
      // Its checks reconnect and take notes for a connection meant to stay.
      _stopWatchingTunnel();
      final T measured = await measure();
      return !ref.mounted || !state.tunnelEstablished
          ? null
          : (up: true, stalled: false, sni: _testSni, measured: measured);
    } finally {
      limit.cancel();
      if (ref.mounted) {
        if (state.isConnected) {
          await disconnect(deviceId);
        }
        if (state.selectedServerCode == kWarpServerCode) {
          state = state.copyWith(
            autoServer: before.autoServer,
            selectedServerCode: () => before.selectedServerCode,
            selectedProfileCode: () => before.selectedProfileCode,
            // About a test that is over; a tunnel that did not stop says so.
            actionErrorMessage: state.isConnected
                ? null
                : () => before.actionErrorMessage,
            automaticReport: before.automaticReport ?? '',
          );
        }
      }
      _testedWarp = null;
      _testSni = null;
    }
  }

  /// Ends [tryWarpRoute], also while it measures.
  Future<void> stopWarpTry(String deviceId) async {
    if (_testedWarp == null) {
      return;
    }
    _testStopped = true;
    cancelConnect();
    if (state.isConnected) {
      await disconnect(deviceId);
    }
  }

  Future<bool> _chooseMasqueSni(
    XrayClientResult result,
    Set<String> carriedNothing,
    WarpSettings warp,
  ) async {
    final AdvancedSettings settings = ref.read(
      advancedSettingsControllerProvider,
    );
    if (!warp.masqueSniAuto ||
        !warp.protocol.overMasque ||
        (result.transport != kWarpTransport &&
            !(warp.throughWarp &&
                reachesServerThroughWarp(result, settings)))) {
      return false;
    }
    final WarpIdentity? identity = await ref.read(warpIdentityReaderProvider)(
      warp,
    );
    final String gateway = identity == null
        ? (warp.endpoint ?? defaultWarpGateway)
        : warpGatewayFor(warp, identity);
    final String? sni = await firstPassingSni(
      gateway,
      warp.masqueSni,
      skip: carriedNothing,
      knock: ref.read(masqueSniKnockProvider),
    );
    _mark('warp: server name ${sni ?? 'none passed'}');
    if (sni == null && carriedNothing.contains(warp.masqueSni)) {
      // Every name left fails the handshake and this one carried nothing:
      // no next name to try, the usual fallbacks follow.
      return false;
    }
    if (_testedWarp != null) {
      _testSni = sni;
      return true;
    }
    if (sni != null && sni != warp.masqueSni && ref.mounted) {
      await ref
          .read(advancedSettingsControllerProvider.notifier)
          .setWarp(
            ref
                .read(advancedSettingsControllerProvider)
                .warp
                .copyWith(masqueSni: sni),
          );
    }
    return true;
  }
}

/// One press of Connect on Automatic or Fastest: what was tried on each
/// server, what is left there, and how long it may go on.
class _AutomaticRun {
  _AutomaticRun(this.budget, {this.top});

  final Duration budget;

  /// The quickest speed measured on any server Fastest chooses from.
  final double? top;
  final Stopwatch _clock = Stopwatch()..start();
  final Map<String, List<String>> tried = <String, List<String>>{};
  final Map<String, List<String>> left = <String, List<String>>{};

  bool get outOfTime => count > 0 && _clock.elapsed >= budget;

  int get count =>
      tried.values.fold(0, (int sum, List<String> of) => sum + of.length);

  List<String> triedOn(String server) => tried[server] ?? const <String>[];

  final Map<String, Set<String>> _inbounds = <String, Set<String>>{};

  Set<String> inboundsOn(String server) =>
      _inbounds[server] ?? const <String>{};

  void started(String server, AvailableProfile profile) {
    (_inbounds[server] ??= <String>{}).add(_inboundOf(profile.code));
    (tried[server] ??= <String>[]).add(profile.displayName);
    left[server]?.remove(profile.displayName);
  }
}
