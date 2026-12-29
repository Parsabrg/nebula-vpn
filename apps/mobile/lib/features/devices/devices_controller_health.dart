part of 'devices_controller.dart';

/// Health checks: whether a tunnel reported up is still there, its engine
/// alive and its traffic moving, and ending one that is not.
mixin _HealthChecks on _DevicesCore {
  /// Keeps "Protected" honest for as long as it is on screen.
  ///
  /// The plugin reports CONNECTED once the core starts, and nothing after
  /// that: a tunnel torn down a moment later left the screen claiming
  /// protection over traffic that was going out directly. So Android is
  /// asked on an interval whether a VPN is still up.
  ///
  /// Two missing readings in a row, not one: the VPN network is registered
  /// a beat after the service starts, and a single early reading would call
  /// a healthy tunnel dead. A platform that cannot tell never trips it.
  @override
  void _watchTunnel() {
    _stopWatchingTunnel();
    _tunnelWatch = Timer.periodic(
      ref.read(tunnelWatchIntervalProvider),
      (_) => _checkTunnel(),
    );
    _accessWatch = Timer.periodic(
      ref.read(accessCheckIntervalProvider),
      (_) => unawaited(_checkAccess()),
    );
    _trafficWatch = Timer.periodic(
      ref.read(trafficCheckIntervalProvider),
      (_) => unawaited(_checkTraffic()),
    );
    // A route that is throttled rather than blocked lets the connect's own
    // request through and stalls seconds later (Cloudflare from Iran):
    // asked again soon, not a minute on.
    _checkTrafficSoon();
    _checkSpeedIn(ref.read(speedCheckAfterProvider).first);
    _watchStall();
    _stopResumeWatch = ref.read(appResumedProvider)(() {
      unawaited(_checkSpeed());
      unawaited(_checkTunnel());
      unawaited(_checkTrafficOnResume());
      unawaited(_checkAccess());
    });
  }

  @override
  void _stopWatchingTunnel() {
    _tunnelWatch?.cancel();
    _tunnelWatch = null;
    _tunnelMissingReadings = 0;
    _engineDeadReadings = 0;
    _accessWatch?.cancel();
    _accessWatch = null;
    _trafficWatch?.cancel();
    _trafficSoon?.cancel();
    _trafficSoon = null;
    _speedSoon?.cancel();
    _speedSoon = null;
    _speedDue = false;
    _slowOnce = null;
    _trafficWatch = null;
    _trafficFailedReadings = 0;
    _failingSince = null;
    _stallReadings?.cancel();
    _stallReadings = null;
    _stallPoll?.cancel();
    _stallPoll = null;
    _lastReceived = null;
    _stopResumeWatch?.call();
    _stopResumeWatch = null;
  }

  void _checkSpeedIn(Duration wait) {
    _speedSoon?.cancel();
    _speedSoon = Timer(wait, () {
      _speedDue = true;
      unawaited(_checkSpeed());
    });
  }

  /// Whether the tunnel is about as quick in use as when it was compared.
  ///
  /// Some networks slow a connection down only once it has run for a while,
  /// which a short download before the connect cannot see. Under half of what
  /// was measured, twice, the speed remembered is lowered to what it was, and
  /// the next connect chooses by that. This one is left alone.
  ///
  /// How much the apps move says nothing by itself, as they may want little:
  /// it is a download of its own that is timed, or what arrived meanwhile
  /// where that was more. Only where data costs nothing, and once.
  Future<void> _checkSpeed() async {
    final String? server = state.connectedServerCode;
    final String? profile = state.activeProfileCode;
    if (!_speedDue ||
        server == null ||
        profile == null ||
        state.xrayClient == null ||
        state.localProxy != null ||
        state.isSubmitting ||
        !state.tunnelEstablished ||
        _slowTunnel ||
        !_onUnmetered ||
        // Off screen the timing would be the system's, not the line's: asked
        // when the app is opened again.
        !ref.read(trafficCheckMeaningfulProvider)()) {
      return;
    }
    _speedDue = false;
    final double measured = _delaysHere(server)[profile]?.megabits ?? 0;
    // Asked again and not only [_onUnmetered]: that one is from the connect,
    // and Wi-Fi may have been left for mobile data since.
    if (measured <= 0 || await _networkName() != _network || !ref.mounted) {
      return;
    }
    final Timer? watch = _tunnelWatch;
    final int? before = await _receivedNow();
    final DateTime started = DateTime.now();
    final double? probe = await ref.read(tunnelSpeedProvider)(_tunnelProxy);
    final int ms = DateTime.now().difference(started).inMilliseconds;
    if (!ref.mounted) {
      return;
    }
    final int? after = await _receivedNow();
    final String network = await _networkName();
    if (!ref.mounted ||
        watch == null ||
        !identical(watch, _tunnelWatch) ||
        probe == null ||
        // The app was asleep for part of it.
        ms > 20000 ||
        network != _network ||
        state.stall != null) {
      return;
    }
    final double arrived = before == null || after == null || ms == 0
        ? 0
        : (after - before) * 8 / (ms * 1000);
    final double speed = math.max(probe, arrived);
    _mark(
      'speed in use ${speed.toStringAsFixed(1)} '
      'of ${measured.toStringAsFixed(1)}',
    );
    if (speed * 2 >= measured) {
      return;
    }
    final double? earlier = _slowOnce;
    if (earlier == null) {
      _slowOnce = speed;
      _checkSpeedIn(ref.read(speedCheckAfterProvider).again);
      return;
    }
    await _lowerSpeed(server, profile, math.max(speed, earlier));
  }

  /// Bytes received so far. Xray says so every second; Hysteria2 is asked.
  Future<int?> _receivedNow() async {
    if (state.xrayClient?.transport != 'hysteria') {
      return _lastReceived?.rx;
    }
    try {
      return (await _tunnel.readTunTraffic())?.rxBytes;
    } catch (_) {
      return null;
    }
  }

  /// Reads the tunnel's byte counters between the minute checks; apps
  /// sending with nothing coming back runs the real-data check at once, so
  /// a connection that stopped working is turned off within seconds, not
  /// minutes. Xray pushes its counters; WireGuard and Hysteria2 are asked.
  void _watchStall() {
    void read(TunnelTraffic? reading) {
      if (reading == null || !ref.mounted) {
        return;
      }
      final DateTime now = DateTime.now();
      final TrafficMark? last = _lastReceived;
      if (last == null || reading.rxBytes > last.rx) {
        _lastReceived = (rx: reading.rxBytes, tx: reading.txBytes, at: now);
        return;
      }
      if (trafficStalled(reading, last, now) &&
          now.difference(_lastStallCheck) >= const Duration(seconds: 15)) {
        _lastStallCheck = now;
        unawaited(_checkTraffic());
      }
    }

    Future<TunnelTraffic?> Function()? poll;
    if (state.activeProtocolCode == wireguardProtocolCode) {
      poll = _tunnel.readTraffic;
    } else if (state.xrayClient?.transport == 'hysteria') {
      // No Xray core on this path: the interface's own counters.
      poll = _tunnel.readTunTraffic;
    }
    if (poll != null) {
      final Future<TunnelTraffic?> Function() ask = poll;
      _stallPoll = Timer.periodic(
        const Duration(seconds: 2),
        (_) async => read(await ask()),
      );
    } else {
      _stallReadings = _xrayTunnel.traffic.listen(read, onError: (_) {});
    }
  }

  /// Ends the connection and shows [reason], if there is one.
  ///
  /// [revokeOnServer] where the session still works: the server has taken
  /// the credential already or is about to, and saying so again is harmless.
  /// Without a session there is nobody to tell, so the tunnel is only
  /// stopped.
  @override
  Future<void> _endTunnel({
    required String? reason,
    required bool revokeOnServer,
  }) async {
    _stopWatchingTunnel();
    if (reason != null && await _keptBlocking(reason)) {
      return;
    }
    final String? deviceId = _connectedDeviceId ?? _storedDeviceId();
    if (revokeOnServer && deviceId != null) {
      await disconnect(deviceId);
    } else {
      await stopTunnelWithoutServer();
      await _forgetConnection();
    }
    if (!ref.mounted) {
      return;
    }
    // A revoke inside disconnect may well be refused; off all the same.
    state = state.withoutConnection(
      isSubmitting: false,
      actionErrorMessage: reason,
    );
  }

  /// With the desktop kill switch on, a tunnel that ended by itself leaves
  /// its block in place: stopping the helper here would send everything out
  /// directly, unasked. The screen says so, and only the person ends it --
  /// by connecting again, or [unblockInternet]. False when nothing blocks.
  Future<bool> _keptBlocking(String reason) async {
    if (!await _blocking()) {
      return false;
    }
    await _forgetConnection();
    if (ref.mounted) {
      state = state
          .withoutConnection(isSubmitting: false, actionErrorMessage: reason)
          .copyWith(internetBlocked: true);
    }
    return true;
  }

  @override
  Future<void> _stopEngines() async {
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
  }

  @override
  Future<bool> _blocking() async =>
      _block.standing ||
      await _xrayTunnel.stillBlocking() ||
      await _tunnel.stillBlocking();

  /// Lifts the kill switch's block left by a tunnel that ended by itself.
  @override
  Future<void> unblockInternet() async {
    if (!state.internetBlocked) {
      return;
    }
    _block.keep = false;
    // A cancelled connect may still be starting what it then undoes.
    await _attemptRun;
    if (!ref.mounted || state.isSubmitting) {
      return;
    }
    await _stopEngines();
    await _block.release();
    if (!await _blocking() && ref.mounted) {
      state = state.copyWith(
        internetBlocked: false,
        actionErrorMessage: () => null,
      );
    }
  }

  /// Disconnects properly before a sign-out, while the session can still
  /// tell the server. Leaving the tunnel up would keep a credential live for
  /// an account nobody is signed in to on this device.
  Future<void> disconnectBeforeSignOut() async {
    if (_block.keep) {
      // One under way would end behind the block, with nobody to lift it.
      cancelConnect();
    }
    await unblockInternet();
    if (!state.isConnected && !state.tunnelEstablished) {
      return;
    }
    await _endTunnel(reason: null, revokeOnServer: true);
  }

  /// Stops the tunnel after the session ended without this device asking --
  /// revoked or expired. Nothing can be revoked any more; the server does
  /// its own removal.
  ///
  /// A connect still running stands down. A tunnel this run never picked up,
  /// left from before the app was last closed, is stopped too: the sign-in
  /// screen has no way to turn it off.
  Future<void> endAfterSessionLost() async {
    cancelConnect();
    await unblockInternet();
    if (!state.isConnected && !state.tunnelEstablished) {
      await _stopLeftoverTunnel();
      return;
    }
    await _endTunnel(reason: null, revokeOnServer: false);
  }

  Future<bool> _xrayEngineAlive() async {
    try {
      return await _xrayTunnel.engineRunning() == true;
    } catch (_) {
      return false;
    }
  }

  /// Whether the engine behind a present interface still carries traffic.
  ///
  /// The interface check above cannot see this. A WireGuard session whose
  /// server stopped answering, or an xray/hysteria process that exited, leaves
  /// the VPN interface registered and every packet going nowhere -- and the
  /// screen said Protected over it. Two dead readings in a row: a process
  /// that is gone ends the tunnel with the reason. On a computer its helper
  /// has by then tried to start it again (see [_checkTunnel]). A WireGuard server gone quiet may answer again, so that
  /// tunnel stays on ([TunnelStall.silent]) until it does or the person ends
  /// it.
  Future<void> _checkEngine() async {
    final EngineHealth health;
    try {
      if (state.peer != null) {
        health = wireguardHealth(
          await _tunnel.latestHandshake(),
          DateTime.now(),
        );
      } else if (state.xrayClient != null) {
        health = engineProcessHealth(await _xrayTunnel.engineRunning());
      } else {
        return;
      }
    } catch (_) {
      return;
    }
    if (!ref.mounted || _tunnelWatch == null) {
      return;
    }
    if (health != EngineHealth.dead) {
      _engineDeadReadings = 0;
      // The traffic check, which clears it elsewhere, never asks WireGuard.
      if (health == EngineHealth.alive &&
          state.peer != null &&
          state.stall != null) {
        state = state.copyWith(stall: () => null);
      }
      return;
    }
    _engineDeadReadings++;
    if (_engineDeadReadings < 2 ||
        state.isSubmitting ||
        !state.tunnelEstablished) {
      return;
    }
    if (state.peer != null) {
      await _saySilent();
      return;
    }
    await _endDeadTunnel();
  }

  /// Whether an Xray or Hysteria2 tunnel still carries a request.
  ///
  /// The process check in [_checkEngine] cannot see this: the engine runs on
  /// when its server is blocked partway through a session. One small request
  /// is sent each interval, and every few seconds once one goes unanswered.
  ///
  /// A silent tunnel is never ended here, nor moved elsewhere: off, every app
  /// would go out without it. Unanswered for [silentAfterProvider] with a
  /// network present, the screen says so and offers the ways out
  /// ([TunnelStall.silent]), and it is asked on until it answers. While there
  /// is no network at all nothing counts. Slow is not silent: these readings
  /// ask for an answer, not for speed, which the connect checks.
  ///
  /// The DNS tunnel has its own words ([TunnelStall.dnsTunnelSilent]), and is
  /// ended once its client has exited.
  Future<void> _checkTraffic() async {
    // A local proxy carries only what is sent to it.
    if (_checkingTraffic ||
        state.xrayClient == null ||
        state.localProxy != null ||
        state.isSubmitting ||
        !state.tunnelEstablished ||
        !ref.read(trafficCheckMeaningfulProvider)()) {
      return;
    }
    _checkingTraffic = true;
    try {
      final bool carries = await _tunnelAnswers();
      if (!ref.mounted || _trafficWatch == null) {
        return;
      }
      if (carries) {
        _trafficFailedReadings = 0;
        _failingSince = null;
        if (state.stall != null) {
          state = state.copyWith(stall: () => null);
        }
        return;
      }
      _trafficFailedReadings++;
      if (state.isSubmitting || !state.tunnelEstablished) {
        return;
      }
      final bool? network = await ref.read(deviceHasNetworkProvider)();
      if (!ref.mounted || _trafficWatch == null || !state.tunnelEstablished) {
        return;
      }
      final DateTime now = DateTime.now();
      if (network == false) {
        // Nothing to blame on the protocol; the minute starts again once a
        // network is back.
        _failingSince = null;
        state = state.copyWith(stall: () => TunnelStall.noNetwork);
        _checkTrafficSoon();
        return;
      }
      // Unanswered readings come seconds apart. After a longer gap nobody
      // was asking -- the app off screen, a computer asleep -- and one
      // missed then plus one on return is not a minute without an answer:
      // it ended a working tunnel the moment the app was opened again.
      final DateTime? lastFailed = _lastFailedAt;
      _lastFailedAt = now;
      if (lastFailed == null ||
          now.difference(lastFailed) >
              ref.read(readingGapProvider) * (_slowTunnel ? 3 : 1)) {
        _failingSince = null;
        _trafficFailedReadings = 1;
      }
      if (_slowTunnel) {
        if (_trafficFailedReadings >= 2) {
          // Silent is left on; its client exiting is not silence. No system
          // watches that process, so its port is asked, and only now: each
          // connection to it costs the tunnel some of what little it carries.
          final int? port = _dnsTunnelPort;
          final bool clientGone =
              port != null && !await ref.read(loopbackPortProbeProvider)(port);
          if (!ref.mounted ||
              _trafficWatch == null ||
              state.isSubmitting ||
              !state.tunnelEstablished) {
            return;
          }
          if (clientGone) {
            await _endDeadTunnel();
            return;
          }
          state = state.copyWith(stall: () => TunnelStall.dnsTunnelSilent);
        }
        _checkTrafficSoon();
        return;
      }
      _failingSince ??= now;
      if (state.stall == TunnelStall.silent ||
          now.difference(_failingSince!) >= ref.read(silentAfterProvider)) {
        await _saySilent();
        // Asked less often once it is said: this may go on for hours.
        _checkTrafficSoon(3);
        return;
      }
      // One unanswered request is often just that; the screen says so from
      // the second.
      if (_trafficFailedReadings >= 2) {
        state = state.copyWith(stall: () => TunnelStall.recovering);
      }
      _checkTrafficSoon();
    } finally {
      _checkingTraffic = false;
    }
  }

  /// Says nothing gets through, and counts it against the protocol once.
  Future<void> _saySilent() async {
    if (state.stall == TunnelStall.silent) {
      return;
    }
    state = state.copyWith(stall: () => TunnelStall.silent);
    await _directRouteFailed();
    await _recordDrop();
  }

  /// The direct route went up and then carried nothing: the next connect to
  /// this server, on this network, starts with its CDN. The connection itself
  /// is left alone, as every silent one is.
  /// So for a server's IPv6 address: its IPv4 one is first then.
  Future<void> _directRouteFailed() async {
    if (_ipv6Route case final XrayClientResult result) {
      _ipv6Route = null;
      _ipv6Failed(result);
      return;
    }
    final DirectRoute? direct = _directRoute;
    if (direct == null || !ref.mounted) {
      return;
    }
    _directRoute = null;
    _mark('route: direct stalled, the CDN first next time');
    try {
      await ref
          .read(lastCdnDialProvider)
          .write(_network, CdnDial.asGiven, direct: direct);
    } on Object {
      // A hint for next time; nothing depends on it.
    }
  }

  void _checkTrafficSoon([int times = 1]) {
    _trafficSoon?.cancel();
    _trafficSoon = Timer(
      ref.read(trafficRecheckDelayProvider) * times,
      () => unawaited(_checkTraffic()),
    );
  }

  /// One reading of the traffic watch: a request through the tunnel, and a
  /// DNS question over its UDP side -- the way every app's DNS goes, and
  /// which the request alone never touches (the proxy looks its name up
  /// itself, over TCP).
  ///
  /// No download here: a slow tunnel that answers is working. Speed is
  /// checked once, at connect.
  @override
  Future<bool> _tunnelAnswers() async {
    final LocalProxy? proxy = _tunnelProxy;
    if (!await ref.read(tunnelCarriesTrafficProvider)(
          proxy,
          slow: _slowTunnel,
        ) ||
        !ref.mounted) {
      _mark('traffic check: the request went unanswered');
      return false;
    }
    final InternetAddress? resolver = _tunnelResolver();
    if (proxy == null ||
        resolver == null ||
        await ref.read(tunnelResolvesProvider)(
          proxy,
          resolver,
          slow: _slowTunnel,
        )) {
      return true;
    }
    _mark('traffic check: DNS over UDP went unanswered');
    return false;
  }

  /// Where this app's own measurements -- the diagnostics -- must go to
  /// cross the tunnel, or null where they already do.
  ///
  /// On Android this app is outside its own Xray/Hysteria2 VPN, so a request
  /// from it measures the bare line: the speed and packet-loss tests said
  /// "through the VPN" over the ISP's figures, and the leak test reported
  /// the real address and the ISP's forged DNS as leaks. They go through the
  /// tunnel's local proxy instead -- or, in local proxy mode, through that,
  /// which is what a proxied app gets. WireGuard and the desktop carry the
  /// app's own traffic, so nothing is needed there.
  ({LocalProxy proxy, InternetAddress? resolver})? get measurementRoute {
    if (!state.tunnelEstablished) {
      return null;
    }
    final LocalProxy? proxy =
        state.localProxy ??
        (defaultTargetPlatform == TargetPlatform.android &&
                state.xrayClient != null
            ? _tunnelProxy
            : null);
    return proxy == null ? null : (proxy: proxy, resolver: _tunnelResolver());
  }

  /// The first IPv4 resolver the tunnel hands Android, or null.
  InternetAddress? _tunnelResolver() {
    final XrayClientResult? client = state.xrayClient;
    if (client == null) {
      return null;
    }
    final Object? servers = dnsModuleFor(
      client,
      ref.read(advancedSettingsControllerProvider),
    )['servers'];
    for (final Object? server
        in servers is List ? servers : const <Object?>[]) {
      final InternetAddress? address = server is String
          ? InternetAddress.tryParse(server)
          : null;
      if (address?.type == InternetAddressType.IPv4) {
        return address;
      }
    }
    return null;
  }

  /// The DNS tunnel: slow by nature, so each reading waits
  /// [slowTrafficProbe].
  bool get _slowTunnel => isDnsTunnelProfile(state.activeProfileCode);

  /// Checks the tunnel the moment the app is opened again.
  ///
  /// Off screen on Android, [_checkTraffic] asks nothing (see
  /// trafficCheckMeaningfulProvider), so a tunnel that died meanwhile still
  /// read "Connected" when the app was opened. Asked at once on return; an
  /// unanswered tunnel reads "Reconnecting" within seconds.
  Future<void> _checkTrafficOnResume() => _checkTraffic();

  Future<void> _recordDrop() async {
    final String? server = state.connectedServerCode;
    final String? profile = state.activeProfileCode;
    if (server != null && profile != null) {
      await _recordProtocol(server, profile, ProtocolOutcome.drop);
    }
  }

  /// The engine is gone and did not come back: the tunnel is turned off, and
  /// the person decides what next. The same engine is started again on their
  /// behalf, by the desktop helpers; another server, protocol or route is
  /// never picked for them.
  Future<void> _endDeadTunnel() async {
    if (state.stall != TunnelStall.silent) {
      await _recordDrop();
    }
    await _endTunnel(
      reason: ref.read(appTextProvider).errorTunnelStopped,
      revokeOnServer: false,
    );
  }

  /// Whether the helper is starting an engine that died again: said on the
  /// screen, and no reading counts meanwhile. It gives up by itself, and the
  /// engine then reads as dead.
  Future<bool> _engineRestarting() async {
    try {
      if (state.xrayClient == null || !await _xrayTunnel.engineRestarting()) {
        return false;
      }
    } on Object {
      return false;
    }
    if (ref.mounted && _tunnelWatch != null && state.tunnelEstablished) {
      _tunnelMissingReadings = 0;
      _engineDeadReadings = 0;
      if (state.stall == null) {
        state = state.copyWith(stall: () => TunnelStall.recovering);
      }
      _checkTrafficSoon();
    }
    return true;
  }

  Future<void> _checkTunnel() async {
    if (!state.tunnelEstablished) {
      _stopWatchingTunnel();
      return;
    }
    // Two calls into Android every two seconds, all night, mostly keep the
    // screen right. Out of sight, every thirty: a dead engine is still
    // noticed within a minute (two readings) while the person
    // uses other apps, and the app's return checks at once (_watchTunnel).
    if (!ref.read(trafficCheckMeaningfulProvider)()) {
      final DateTime now = DateTime.now();
      if (now.difference(_lastTunnelCheckAway) <
          backgroundTunnelCheckInterval) {
        return;
      }
      _lastTunnelCheckAway = now;
    }
    if (await _engineRestarting()) {
      return;
    }
    bool? up;
    try {
      // Another app's VPN counts as this tunnel gone: taking consent is how
      // another VPN app replaces it.
      final LocalProxy? proxy = state.localProxy;
      up = proxy != null
          ? await ref.read(loopbackPortProbeProvider)(proxy.port)
          : switch (await _tunnel.activeVpn()) {
              VpnOwner.own => true,
              VpnOwner.none || VpnOwner.other => false,
              null => null,
            };
    } catch (_) {
      up = null;
    }
    if (!ref.mounted || _tunnelWatch == null) {
      return;
    }
    if (up != false) {
      _tunnelMissingReadings = 0;
      if (up == true) {
        await _checkEngine();
      }
      return;
    }
    // On a computer no other app can take this tunnel's adapter, and the
    // engine that made it still runs: an adapter that reads down for a
    // moment after sleep or a network change is not the connection gone.
    // (Android's plugin keeps saying CONNECTED after another VPN takes over,
    // so there the reading stands.)
    if (!Platform.isAndroid &&
        state.xrayClient != null &&
        await _xrayEngineAlive()) {
      _tunnelMissingReadings = 0;
      return;
    }
    _tunnelMissingReadings++;
    // A disconnect in progress takes the tunnel down on purpose.
    if (_tunnelMissingReadings < 2 ||
        state.isSubmitting ||
        !state.tunnelEstablished) {
      return;
    }
    // Nobody chose another VPN then: the adapter went with its engine.
    final bool engineGone = !Platform.isAndroid && state.xrayClient != null;
    _stopWatchingTunnel();
    if (await _keptBlocking(ref.read(appTextProvider).errorTunnelStopped)) {
      return;
    }
    unawaited(_forgetConnection());
    // Whatever of this app's own engine is left goes too: the screen is about
    // to say Off, and Off over a tunnel still up is worse than either.
    if (!Platform.isAndroid && state.xrayClient != null) {
      try {
        await _xrayTunnel.disconnect();
      } catch (_) {
        // Already gone, most likely.
      }
    }
    // Gone without this app taking it down: another VPN app connected, or it
    // was disconnected from Android's settings. That is the end of the
    // connection, not a fault to retry -- somebody chose a different VPN --
    // so it is taken down the rest of the way and the screen says Off. It used to stop at "Not protected" with the
    // client still registered, which read as Nebula still being on.
    state = state.copyWith(
      tunnelEstablished: false,
      tunnelEstablishedAt: () => null,
      sanctionsOnly: false,
      throughWarp: () => null,
      stall: () => null,
      traits: ConnectionTraits.none,
      localProxy: () => null,
    );
    final String? deviceId = _connectedDeviceId ?? _storedDeviceId();
    if (deviceId != null) {
      // The local tunnel is already gone, so this only revokes and clears.
      await disconnect(deviceId);
    }
    if (ref.mounted && state.isConnected) {
      // The revoke did not go through -- offline, most likely. Off all the
      // same: nothing is tunnelling, and the client is revoked the next time
      // this device connects or the server prunes it.
      state = state.withoutConnection(isSubmitting: false);
    }
    if (ref.mounted && engineGone && !state.isSubmitting) {
      state = state.copyWith(
        actionErrorMessage: () => ref.read(appTextProvider).errorTunnelStopped,
      );
    }
  }

  @override
  String? _storedDeviceId() {
    try {
      return ref.read(deviceIdStoreProvider).read();
    } catch (_) {
      return null;
    }
  }

  /// Whether a WireGuard tunnel just brought up has heard from its server.
  ///
  /// Waits through three of WireGuard's handshake attempts, which are five
  /// seconds apart. A platform that cannot tell is taken at its word that
  /// the tunnel is up, as it always was.
  @override
  Future<bool> _serverAnswered(int attempt) async {
    final Duration step = ref.read(tunnelSettleStepProvider);
    for (int waited = 0; waited < _handshakeWaitSteps; waited++) {
      // The longest wait in a connect, and so the likeliest place for Cancel.
      if (!ref.mounted || _cancelled(attempt)) {
        return false;
      }
      if (await _tunnel.hasHandshake() != false) {
        _mark('handshake seen');
        return true;
      }
      await Future<void>.delayed(step);
    }
    return false;
  }

  /// Whether a request gets out through a tunnel just brought up.
  ///
  /// Three tries, each with its own deadline: the first request over a new
  /// tunnel can be slow, through a CDN especially.
  @override
  Future<bool> _tunnelCarriesTraffic(
    int attempt, {
    bool viaProxy = true,
    bool slow = false,
    bool engineCheckedData = false,
  }) async {
    final Future<bool> Function(LocalProxy?, {bool slow}) carries = ref.read(
      tunnelCarriesTrafficProvider,
    );
    Future<bool> ask() => carries(viaProxy ? _tunnelProxy : null, slow: slow);
    final bool warpExit = state.connectedServerCode == kWarpServerCode;
    Future<bool> probe() => warpExit ? askedAgain(ask) : ask();
    _lastCheckAnsweredThenStalled = false;
    for (int tried = 0; tried < 3; tried++) {
      if (!ref.mounted || _cancelled(attempt)) {
        return false;
      }
      final Stopwatch took = Stopwatch()..start();
      // Both requests at once, on two connections: a throttled route carries
      // one and stalls the other, and asked one after the other they cost
      // two round trips before "Protected" (3.2 s where the tunnel was up in
      // 47 ms).
      final Future<bool> first = probe();
      final Future<bool> second = probe();
      final bool answered = await first;
      _mark(
        'traffic probe ${tried + 1}: ${answered ? 'answered' : 'no answer'} '
        'in ${took.elapsedMilliseconds} ms',
      );
      // Not over the DNS tunnel: its first request takes 7-9 s while the
      // session warms up, so one timeout says nothing.
      // Nor over WARP: Aether confirms data end to end before it serves at
      // all, and on a filtering evening the first request on a fresh tunnel
      // was dropped while the next went through (its own check failed once
      // and passed on retry, twice in one connect). Giving up there tore a
      // working tunnel down, and the restart found every saved gateway
      // "dead" -- Cloudflare still held the old session -- and scanned
      // again: 78 s to connect.
      if (!answered &&
          !slow &&
          !engineCheckedData &&
          took.elapsed >= _probeGaveUp) {
        // It waited out its whole deadline: nothing is there. Trying twice
        // more only adds the same wait again (a dead server sat at
        // Connecting for 79 s). A quick failure -- the engine still coming
        // up -- is still tried again.
        return false;
      }
      if (answered) {
        // And once more: a throttled address carries the first request and
        // stalls everything after it, so
        // one answer does not say the tunnel stays up. And quickly: raw
        // TCP+TLS to a throttled address answered this in 4.8-7.2 s while a
        // 5 MB download got nothing, where working tunnels took 0.6-2.2 s
        // -- "Protected" over a tunnel that slow
        // is the screen saying connected while nothing loads.
        final bool confirmed = await second.timeout(
          slow ? _probeTimeout : _confirmWithin,
          onTimeout: () => false,
        );
        _mark('traffic confirm: ${confirmed ? 'answered' : 'no answer'}');
        // Over WARP the lost request above can be either of the two. Asked
        // once more: the next route costs 5 s and up, and may carry nothing.
        if (!confirmed && engineCheckedData && tried == 0) {
          continue;
        }
        if (!confirmed || slow) {
          // The DNS tunnel moves 10-100 KB/s: 128 KB is its whole budget.
          return confirmed;
        }
        // And real data: a route can answer two tiny requests and stall
        // anything bigger -- XHTTP through the CDN read "Protected" with
        // 0 B downloaded. Automatic waits for it, to
        // move on to the next protocol instead. A protocol the person
        // picked does not: it is up once two requests answered, as in
        // v2rayNG -- the 128 KB took 7 s on a slow moment and every connect
        // waited for it.
        final Future<bool> moving = ref.read(tunnelMovesDataProvider)(
          viaProxy ? _tunnelProxy : null,
        );
        if (!_choosingAutomatically) {
          unawaited(
            moving.then((bool moves) async {
              _mark('traffic data: ${moves ? 'moved' : 'stalled'}');
              // One site failing is not a stall; no data at all is.
              if (!moves &&
                  ref.mounted &&
                  (_directRoute != null || _ipv6Route != null) &&
                  !await ref.read(tunnelMovesBulkDataProvider)(
                    viaProxy ? _tunnelProxy : null,
                  )) {
                await _directRouteFailed();
              }
            }),
          );
          return true;
        }
        final bool moves = await moving;
        _mark('traffic data: ${moves ? 'moved' : 'stalled'}');
        // WARP itself as the exit: every route leaves through Cloudflare, so
        // one site that does not answer here answers on no other. Moving on
        // left a working route for ones that could carry nothing.
        if (!moves &&
            warpExit &&
            await ref.read(tunnelMovesBulkDataProvider)(
              viaProxy ? _tunnelProxy : null,
            )) {
          _mark('traffic data: moved, one site did not answer');
          return true;
        }
        _lastCheckAnsweredThenStalled = !moves;
        if (!moves &&
            !(_halfPassed[state.connectedServerCode]?.contains(
                  state.activeProfileCode,
                ) ??
                false) &&
            await ref.read(tunnelMovesBulkDataProvider)(
              viaProxy ? _tunnelProxy : null,
            )) {
          _dataOnlyProfile ??= state.activeProfileCode;
          if ((state.connectedServerCode, state.activeProfileCode) case (
            final String server,
            final String profile,
          )) {
            (_halfPassed[server] ??= <String>{}).add(profile);
          }
          // Data moved; only one site failed. Nothing is cut here.
          _lastCheckAnsweredThenStalled = false;
          _mark('traffic data: bulk only ($_dataOnlyProfile kept)');
        }
        return moves;
      }
    }
    return false;
  }

  @override
  Future<String> _probeConfig(
    XrayClientResult credential,
    AdvancedSettings settings,
    CdnDial cdnDial,
  ) async {
    await ref.read(echServerRefreshProvider)(
      echConfigListFor(dialledAs(credential, cdnDial)),
    );
    return credential.transport == 'hysteria'
        ? renderHysteriaDelayProbeConfigJson(
            credential,
            localProxy: await LocalProxy.generate(),
            cdnDial: cdnDial,
          )
        : renderXrayDelayProbeConfigJson(
            credential,
            settings: settings,
            cdnDial: cdnDial,
          );
  }
}
