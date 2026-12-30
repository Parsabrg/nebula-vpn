import 'dart:io';

/// Removes what this app's Windows and Linux tunnels and probes left in the
/// temp folder when the app did not get to clean up after itself.
///
/// Each writes its config, credentials included, to a folder of its own and
/// removes it afterwards. Closed at the wrong moment, the app left them
/// behind: a WireGuard config with its private key from a connect still
/// waiting on the permission prompt, and an Xray config with its credential
/// from a session that ended with the app.
///
/// Run when the app starts. One copy of it runs at a time and no tunnel
/// outlives it, so every folder from before this start is left over.
///
/// Not those named in [keep]: their helper still holds the kill switch's
/// block, and is asked through them.
Future<void> sweepStaleTunnelFolders({
  Directory? root,
  DateTime? now,
  Set<String> keep = const <String>{},
}) async {
  final DateTime started = now ?? DateTime.now();
  try {
    await for (final FileSystemEntity entity
        in (root ?? Directory.systemTemp).list(followLinks: false)) {
      final String name = entity.uri.pathSegments.lastWhere(
        (String segment) => segment.isNotEmpty,
      );
      if (entity is! Directory ||
          !_ours.any(name.startsWith) ||
          keep.contains(name) ||
          !(await entity.stat()).modified.isBefore(started)) {
        continue;
      }
      try {
        await entity.delete(recursive: true);
      } on FileSystemException {
        // In use or not ours to remove: the next start tries again.
      }
    }
  } on FileSystemException {
    // A temp folder that cannot be listed has nothing this can clean.
  }
}

const List<String> _ours = <String>[
  'nebula-wg-',
  'nebula-tun-',
  'nebula-probe-',
  'nebula-dnsscan-',
];

/// Stops the speed and protocol-test engines a Windows app left running:
/// quit during a protocol test, 59 xray.exe and a resolver scan stayed up
/// with nobody to stop them. Each runs from a nebula-probe- or
/// nebula-dnsscan- folder, which no tunnel uses. Run when the app starts --
/// only one runs at a time, so none of them is its own -- and when it exits.
Future<void> stopStaleProbes() async {
  if (!Platform.isWindows) {
    return;
  }
  try {
    await Process.run('powershell.exe', <String>[
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      "Get-CimInstance Win32_Process -Filter \"Name='xray.exe' or "
          "Name='hysteria.exe' or Name='cottendns_client.exe'\" | "
          "Where-Object { \$_.CommandLine -match 'nebula-probe-|nebula-dnsscan-' } | "
          'ForEach-Object { Stop-Process -Id \$_.ProcessId -Force '
          '-ErrorAction SilentlyContinue }',
    ]);
  } on ProcessException {
    // Housekeeping only.
  }
}
