import 'dart:io';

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

  /// The folders of the sessions this run started or found.
  final Set<String> _sessions = <String>{};

  /// A session with this folder is about to start.
  void began(String state) => _sessions.add(state);

  /// Asks every session for its end, block included, without waiting for it:
  /// the app quits. One that ends without this keeps its block (see the
  /// helpers), as after a crash.
  void leave() {
    for (final String state in _sessions) {
      try {
        File('$state${Platform.pathSeparator}stop').createSync();
      } on FileSystemException {
        // Ended already, its folder with it.
      }
    }
  }

  /// Takes over the block an earlier run of the app left when it crashed or
  /// was killed. [left] finds the session of a name, or null. Returns those
  /// names, whose folders are still in use.
  Future<Set<String>> adopt(
    Directory outputs,
    Future<HeldSession?> Function(String name) left,
  ) async {
    final Set<String> found = <String>{};
    try {
      final List<Directory> sessions = await outputs
          .list(followLinks: false)
          .where((FileSystemEntity e) => e is Directory)
          .cast<Directory>()
          .toList();
      for (final Directory session in sessions) {
        final String name = session.path.split(Platform.pathSeparator).last;
        final HeldSession? held;
        try {
          held = await left(name);
        } on Object {
          continue;
        }
        if (held == null) {
          continue;
        }
        found.add(name);
        final String state =
            '${Directory.systemTemp.path}${Platform.pathSeparator}$name';
        await Directory(state).create();
        began(state);
        await hand(held);
      }
    } on FileSystemException {
      // No session has run since the computer started.
    }
    return found;
  }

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

/// How many answers named [prefix] and a number a helper has given in [out].
Future<int> answersIn(Directory out, String prefix) async => await out
    .list()
    .where(
      (FileSystemEntity e) =>
          e.path.split(Platform.pathSeparator).last.startsWith(prefix),
    )
    .length;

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
