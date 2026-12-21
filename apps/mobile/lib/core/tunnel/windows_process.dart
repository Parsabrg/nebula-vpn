import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Whether process [pid] still runs on Windows, or null when Windows could
/// not be asked.
///
/// Asked through kernel32, not tasklist.exe: the tunnel watch checks every
/// engine every two seconds, and starting tasklist that often, one per
/// engine, kept an older PC busy for as long as the VPN was on.
///
/// Engines started elevated still answer: PROCESS_QUERY_LIMITED_INFORMATION
/// is granted for them, and a refusal (access denied) means the process is
/// there all the same.
bool? windowsProcessRunning(int pid) {
  if (!Platform.isWindows) {
    return null;
  }
  try {
    return _Kernel32.instance.running(pid);
  } catch (_) {
    return null;
  }
}

final class _Kernel32 {
  _Kernel32._(DynamicLibrary lib)
    : _openProcess = lib
          .lookupFunction<
            IntPtr Function(Uint32, Int32, Uint32),
            int Function(int, int, int)
          >('OpenProcess'),
      _exitCode = lib
          .lookupFunction<
            Int32 Function(IntPtr, Pointer<Uint32>),
            int Function(int, Pointer<Uint32>)
          >('GetExitCodeProcess'),
      _close = lib.lookupFunction<Int32 Function(IntPtr), int Function(int)>(
        'CloseHandle',
      ),
      _lastError = lib.lookupFunction<Uint32 Function(), int Function()>(
        'GetLastError',
      );

  static final _Kernel32 instance = _Kernel32._(
    DynamicLibrary.open('kernel32.dll'),
  );

  static const int _queryLimitedInformation = 0x1000;
  static const int _stillActive = 259;
  static const int _accessDenied = 5;

  final int Function(int, int, int) _openProcess;
  final int Function(int, Pointer<Uint32>) _exitCode;
  final int Function(int) _close;
  final int Function() _lastError;

  bool running(int pid) {
    final int handle = _openProcess(_queryLimitedInformation, 0, pid);
    if (handle == 0) {
      // No such process (invalid parameter), or one this user may not even
      // query, which is there all the same.
      return _lastError() == _accessDenied;
    }
    final Pointer<Uint32> code = calloc<Uint32>();
    try {
      // A process that has exited but whose handle someone still holds
      // opens fine: its exit code says it is gone.
      return _exitCode(handle, code) == 0 || code.value == _stillActive;
    } finally {
      calloc.free(code);
      _close(handle);
    }
  }
}
