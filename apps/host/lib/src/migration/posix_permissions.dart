/// Best-effort POSIX permission application for restored host data.
///
/// `dart:io` has no chmod API. On POSIX the tool lowers the mode of the target
/// directory (0700), host.sqlite/host.env (0600) and media/log files (0644) by
/// calling libc `chmod` through `DynamicLibrary.process()`. Windows has no
/// POSIX mode and is a no-op; failures are non-fatal because `writeKekFile`
/// enforces the KEK file mode independently.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

typedef _ChmodNative = Int32 Function(Pointer<Uint8> path, Uint32 mode);
typedef _ChmodDart = int Function(Pointer<Uint8> path, int mode);
typedef _MallocNative = Pointer<Uint8> Function(IntPtr size);
typedef _MallocDart = Pointer<Uint8> Function(int size);
typedef _FreeNative = Void Function(Pointer<Uint8> pointer);
typedef _FreeDart = void Function(Pointer<Uint8> pointer);

final _ChmodDart? _chmod = _lookupChmod();
final _MallocDart? _malloc = _lookupMalloc();
final _FreeDart? _free = _lookupFree();

_ChmodDart? _lookupChmod() {
  if (Platform.isWindows) return null;
  try {
    return DynamicLibrary.process().lookupFunction<_ChmodNative, _ChmodDart>(
      'chmod',
    );
  } catch (_) {
    return null;
  }
}

_MallocDart? _lookupMalloc() {
  if (Platform.isWindows) return null;
  try {
    return DynamicLibrary.process().lookupFunction<_MallocNative, _MallocDart>(
      'malloc',
    );
  } catch (_) {
    return null;
  }
}

_FreeDart? _lookupFree() {
  if (Platform.isWindows) return null;
  try {
    return DynamicLibrary.process().lookupFunction<_FreeNative, _FreeDart>(
      'free',
    );
  } catch (_) {
    return null;
  }
}

/// Applies [mode] (e.g. `0x1C0` for 0700) to [path]; silently ignored when the
/// platform or libc does not support it.
void applyPosixMode(String path, int mode) {
  final chmod = _chmod;
  final malloc = _malloc;
  final free = _free;
  if (Platform.isWindows || chmod == null || malloc == null || free == null) {
    return;
  }
  final encoded = utf8.encode(path);
  final pointer = malloc(encoded.length + 1);
  if (pointer == nullptr) return;
  try {
    for (var i = 0; i < encoded.length; i++) {
      pointer[i] = encoded[i];
    }
    pointer[encoded.length] = 0;
    chmod(pointer, mode);
  } catch (_) {
    // Best-effort only.
  } finally {
    free(pointer);
  }
}

/// Octal mode helpers for readability at call sites.
const int posixMode0700 = 0x1C0;
const int posixMode0600 = 0x180;
const int posixMode0644 = 0x1A4;
