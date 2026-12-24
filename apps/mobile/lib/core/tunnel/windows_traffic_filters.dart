import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Programs on this PC whose drivers can hold traffic back: "network
/// boosters", antivirus, download managers. One that goes wrong looks exactly
/// like a VPN that stopped working, so they are named when nothing gets
/// through, and only then: most never do any harm.
///
/// Found by what they are rather than by a list of names: every running
/// driver that uses Windows' packet filtering (it imports fwpkclnt.sys) and
/// is not Windows' own. Changes nothing, and needs no administrator.
final trafficFiltersProvider = FutureProvider.autoDispose<List<String>>(
  (Ref ref) => findTrafficFilters(),
);

const String trafficFilterScript = r'''
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
Get-CimInstance Win32_SystemDriver -Filter "State='Running'" | ForEach-Object {
  try {
    $path = $_.PathName -replace '^\\\?\?\\', '' -replace '^\\SystemRoot', $env:SystemRoot -replace '^system32', "$env:SystemRoot\system32"
    $about = (Get-Item -LiteralPath $path -ErrorAction Stop).VersionInfo
    if ($about.CompanyName -match '^(Microsoft|WireGuard)') { return }
    $text = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($path))
    if ($text.IndexOf('fwpkclnt.sys', [StringComparison]::OrdinalIgnoreCase) -lt 0) { return }
    $product = if ($about.ProductName) { $about.ProductName } else { $_.Name }
    "$($about.CompanyName)`t$product"
  } catch {}
}
''';

Future<List<String>> findTrafficFilters() async {
  if (!Platform.isWindows) {
    return const <String>[];
  }
  try {
    final ProcessResult result = await Process.run('powershell.exe', <String>[
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      trafficFilterScript,
    ], stdoutEncoding: utf8);
    return parseTrafficFilters(result.stdout as String);
  } on Exception {
    // Only a hint: without it the message says what it always did.
    return const <String>[];
  }
}

/// "Company (product)" per line of the script's output, each once.
List<String> parseTrafficFilters(String output) => <String>{
  for (final String line in const LineSplitter().convert(output))
    if (line.split('\t') case [final String company, final String product])
      company.trim().isEmpty
          ? product.trim()
          : '${company.trim()} (${product.trim()})',
}.toList();
