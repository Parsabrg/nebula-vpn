import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

/// On in test builds (`--dart-define=NEBULA_DEBUG_LOGS=true`): the app writes
/// what it does to the system log (Android: `adb logcat -s flutter`) and the
/// core logs at its most verbose level. Off in releases. Bodies and headers
/// are never written either way: they carry credentials and tokens.
const bool kDebugLogs = bool.fromEnvironment('NEBULA_DEBUG_LOGS');

void debugLog(String message) {
  if (!kDebugLogs) return;
  debugPrint('nebula: $message');
  final File? file = _desktopLog;
  if (file != null) {
    try {
      file.writeAsStringSync(
        '${DateTime.now().toIso8601String()} $message\n',
        mode: FileMode.append,
        flush: true,
      );
    } on FileSystemException {
      // A log that cannot be written is not worth failing anything for.
    }
  }
}

/// Windows and Linux: what the app did, kept in a small file across restarts,
/// in every build: a desktop app has no system log anyone can read, so a
/// connection that kept dropping left nothing behind to look at.
///
/// The connect timeline, state changes and the tunnel's own errors only:
/// never an address visited, a credential or an engine's raw output. At
/// most [_rollingLogMax] bytes, then it starts over and the last file is
/// kept as `.1`. In this user's own folder (Windows: %LOCALAPPDATA%; Linux:
/// $XDG_STATE_HOME, made owner-only).
void appLog(String message) {
  debugLog(message);
  appLogToFile(message);
}

/// Whether [appLog] keeps a file on this device, so a caller can skip
/// building a line nobody will read.
bool get keepsAppLog => _rollingLog != null;

/// [appLog]'s file alone, for a line already written to the system log.
void appLogToFile(String message) {
  final File? file = _rollingLog;
  if (file == null) {
    return;
  }
  try {
    if (file.existsSync() && file.lengthSync() > _rollingLogMax) {
      file.renameSync('${file.path}.1');
    }
    file.writeAsStringSync(
      '${DateTime.now().toIso8601String()} $message\n',
      mode: FileMode.append,
    );
  } on FileSystemException {
    // A log that cannot be written is not worth failing anything for.
  }
}

const int _rollingLogMax = 1024 * 1024;

/// Where [appLog] writes: null on phones, and wherever the folder cannot be
/// made.
final File? _rollingLog = () {
  final Map<String, String> env = Platform.environment;
  // Tests run as this user: they must not write into the real log.
  if (env.containsKey('FLUTTER_TEST')) {
    return null;
  }
  final String? dir = Platform.isWindows
      ? switch (env['LOCALAPPDATA']) {
          final String base => '$base\\NebulaVPN\\logs',
          null => null,
        }
      : Platform.isLinux
      ? switch (env['XDG_STATE_HOME'] ?? _linuxStateHome(env['HOME'])) {
          final String base => '$base/nebula-vpn',
          null => null,
        }
      : null;
  if (dir == null) {
    return null;
  }
  try {
    final Directory folder = Directory(dir)..createSync(recursive: true);
    if (Platform.isLinux) {
      Process.runSync('chmod', <String>['700', folder.path]);
    }
    return File('${folder.path}${Platform.pathSeparator}nebula.log');
  } on Object {
    return null;
  }
}();

String? _linuxStateHome(String? home) =>
    home == null ? null : '$home/.local/state';

/// Windows and Linux test builds can also write the log to the file named
/// by NEBULA_DEBUG_LOG: a desktop app started from its icon has no console.
/// Never a default path: a shared temp folder is readable by other users.
final File? _desktopLog = switch (Platform.environment['NEBULA_DEBUG_LOG']) {
  final String path when Platform.isWindows || Platform.isLinux => File(path),
  _ => null,
};

/// A path segment that may be a secret (a subscription token): long and not
/// a UUID, which ids are.
final RegExp _secretSegment = RegExp(r'^[A-Za-z0-9_.~-]{24,}$');
final RegExp _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

String loggedPath(Uri uri) => uri.pathSegments
    .map(
      (String s) => _secretSegment.hasMatch(s) && !_uuid.hasMatch(s) ? '…' : s,
    )
    .join('/');

/// Each API call: method, host, path (no query), status, time, and the
/// API's error detail.
class DebugLogInterceptor extends Interceptor {
  static const String _started = 'nebula.debugLog.started';

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    options.extra[_started] = DateTime.now().millisecondsSinceEpoch;
    handler.next(options);
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    debugLog('api ${_line(response.requestOptions)} -> ${response.statusCode}');
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final Object? data = err.response?.data;
    final Object? detail = data is Map ? data['detail'] : null;
    debugLog(
      'api ${_line(err.requestOptions)} -> '
      '${err.response?.statusCode ?? err.type.name}'
      '${detail is String ? ' "$detail"' : ''}',
    );
    handler.next(err);
  }

  static String _line(RequestOptions options) {
    final Object? started = options.extra[_started];
    final String took = started is int
        ? ' ${DateTime.now().millisecondsSinceEpoch - started} ms'
        : '';
    return '${options.method} ${options.uri.host}/${loggedPath(options.uri)}$took';
  }
}
