/// Interactive passphrase input with terminal echo disabled.
///
/// * Windows: kernel32 `GetConsoleMode`/`SetConsoleMode` (ENABLE_ECHO_INPUT).
/// * POSIX: `stty -echo` against `/dev/tty`.
/// * No terminal (redirected stdin): read one line without prompting.
/// * If echo cannot be disabled, fail closed instead of echoing a secret.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'migration_errors.dart';

/// Reads one passphrase line from stdin; returns null on EOF/empty input.
Future<List<int>?> readInteractivePassphrase({required String prompt}) async {
  if (!stdin.hasTerminal) {
    return _asPassphrase(stdin.readLineSync(encoding: utf8));
  }
  stderr.write(prompt);
  final guard = _EchoGuard.disableOrThrow();
  try {
    final line = stdin.readLineSync(encoding: utf8);
    stderr.writeln();
    return _asPassphrase(line);
  } finally {
    guard.restore();
  }
}

List<int>? _asPassphrase(String? line) {
  if (line == null || line.isEmpty) return null;
  return Uint8List.fromList(utf8.encode(line));
}

abstract interface class _EchoGuard {
  static _EchoGuard disableOrThrow() {
    if (Platform.isWindows) return _WindowsEchoGuard.disable();
    return _PosixEchoGuard.disable();
  }

  void restore();
}

final class _PosixEchoGuard implements _EchoGuard {
  _PosixEchoGuard._();

  static _PosixEchoGuard disable() {
    final result = _runStty('-echo');
    if (result != 0) {
      throw const MigrationException.usage(
        'terminal_no_echo_unavailable',
        '无法关闭终端回显；请改用 --passphrase-file 或环境变量 '
            'JINGYU_MIGRATION_PASSPHRASE',
      );
    }
    return _PosixEchoGuard._();
  }

  @override
  void restore() {
    _runStty('echo');
  }

  static int _runStty(String mode) {
    try {
      final result = Process.runSync('/bin/sh', [
        '-c',
        'stty $mode < /dev/tty 2>/dev/null',
      ]);
      return result.exitCode;
    } catch (_) {
      return 1;
    }
  }
}

final class _WindowsEchoGuard implements _EchoGuard {
  _WindowsEchoGuard._(this._handle, this._originalMode);

  final Pointer<Void> _handle;
  final int _originalMode;

  static _WindowsEchoGuard disable() {
    try {
      final handle = _getStdHandle(_stdInputHandle);
      if (handle == nullptr) throw const FormatException();
      final modePointer = _allocateUint32();
      try {
        if (_getConsoleMode(handle, modePointer) == 0) {
          throw const FormatException();
        }
        final original = modePointer.value;
        if (_setConsoleMode(handle, original & ~_enableEchoInput) == 0) {
          throw const FormatException();
        }
        return _WindowsEchoGuard._(handle, original);
      } finally {
        _freeUint32(modePointer);
      }
    } catch (_) {
      throw const MigrationException.usage(
        'terminal_no_echo_unavailable',
        '无法关闭终端回显；请改用 --passphrase-file 或环境变量 '
            'JINGYU_MIGRATION_PASSPHRASE',
      );
    }
  }

  @override
  void restore() {
    final modePointer = _allocateUint32();
    try {
      modePointer.value = _originalMode;
      _setConsoleMode(_handle, _originalMode);
    } finally {
      _freeUint32(modePointer);
    }
  }
}

const int _stdInputHandle = -10;
const int _enableEchoInput = 0x0004;

final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _getStdHandle = _kernel32
    .lookupFunction<Pointer<Void> Function(Int32), Pointer<Void> Function(int)>(
      'GetStdHandle',
    );
final _getConsoleMode = _kernel32
    .lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint32>),
      int Function(Pointer<Void>, Pointer<Uint32>)
    >('GetConsoleMode');
final _setConsoleMode = _kernel32
    .lookupFunction<
      Int32 Function(Pointer<Void>, Uint32),
      int Function(Pointer<Void>, int)
    >('SetConsoleMode');
final _getProcessHeap = _kernel32
    .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
      'GetProcessHeap',
    );
final _heapAlloc = _kernel32
    .lookupFunction<
      Pointer<Uint8> Function(Pointer<Void>, Uint32, IntPtr),
      Pointer<Uint8> Function(Pointer<Void>, int, int)
    >('HeapAlloc');
final _heapFree = _kernel32
    .lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Pointer<Void>),
      int Function(Pointer<Void>, int, Pointer<Void>)
    >('HeapFree');

Pointer<Uint32> _allocateUint32() {
  final pointer = _heapAlloc(_getProcessHeap(), 0, 4);
  if (pointer == nullptr) {
    throw const MigrationException.io(
      'native_allocation_failed',
      '无法分配控制台模式缓冲区',
    );
  }
  return pointer.cast<Uint32>();
}

void _freeUint32(Pointer<Uint32> pointer) {
  _heapFree(_getProcessHeap(), 0, pointer.cast());
}
