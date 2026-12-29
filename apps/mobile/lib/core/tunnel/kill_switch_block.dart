import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A desktop session that is over but for its kill switch's block, which its
/// helper holds.
abstract class HeldSession {
  /// Lets [addresses] (or CIDR ranges) out, and lookups to them with [dns].
  Future<void> allow(List<String> addresses, {bool dns});

  /// Ends the block. False when it could not be.
  Future<bool> end();
}

/// The desktop kill switch between two sessions: the one that ended keeps its
/// block until the next has its own, or until the person asks for the
/// internet back. A connect that fails therefore changes nothing.
class KillSwitchBlock {
  /// Whether a session stopped now leaves its block behind. Set by whoever
  /// stops one to connect anew; a stop the person asked for lifts everything.
  bool keep = false;

  HeldSession? _held;

  /// Whether an ended session's block is what stands between this computer
  /// and the network: no lookup and no request gets out.
  bool get standing => _held != null;

  /// [session] holds the block from here on, instead of any before it.
  Future<void> hand(HeldSession session) async {
    final HeldSession? before = _held;
    _held = session;
    // What its own connection had to reach is not let out any more.
    await session.allow(const <String>[]);
    await before?.end();
  }

  /// Lets out what the next session has to reach before its own block is up,
  /// and nothing else: none of what an earlier call named.
  Future<void> allow(List<String> addresses, {bool dns = false}) async {
    await _held?.allow(addresses, dns: dns);
  }

  Future<void> release() async {
    final HeldSession? held = _held;
    if (held != null && await held.end() && identical(_held, held)) {
      _held = null;
    }
  }
}

/// One for the computer: the tunnels (Xray's and WireGuard's) hand it over to
/// each other.
final KillSwitchBlock killSwitchBlock = KillSwitchBlock();

final killSwitchBlockProvider = Provider<KillSwitchBlock>(
  (Ref ref) => killSwitchBlock,
);

/// Connecting needs something from the network first, and the kill switch's
/// block is all there is: it is not opened for that. The person can.
class BlockedByKillSwitch implements Exception {
  const BlockedByKillSwitch();
}
