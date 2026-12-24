import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

abstract class KeyProvider {
  Future<Uint8List> loadKek();
}

/// Wraps and unwraps the 32-byte KEK with the current platform protection.
///
/// Windows uses DPAPI (current user). POSIX has no OS-level key wrapping, so
/// [wrap]/[unwrap] are byte copies and the `0600` KEK file permissions are the
/// protection boundary.
abstract class KekProtector {
  Future<Uint8List> unwrap(List<int> protectedBytes);
  Future<List<int>> wrap(Uint8List kek);
}

/// The current platform's KEK protector.
KekProtector platformKekProtector() =>
    Platform.isWindows ? _DpapiKekProtector() : _PlainKekProtector();

/// Default storage KEK provider: DPAPI on Windows, a raw `0600` file on POSIX.
KeyProvider defaultKeyProvider(String databasePath) {
  final kekPath = '$databasePath.kek';
  return Platform.isWindows
      ? DpapiKeyProvider(path: kekPath)
      : FileKekKeyProvider(path: kekPath);
}

/// Reads the platform-protected KEK file (used by backup/migration tools).
///
/// Windows expects a DPAPI blob; POSIX expects a raw 32-byte key file with
/// `0600` (or stricter) permissions. Invalid files fail closed.
Future<Uint8List> readKekFile(String path) async {
  final absolute = File(path).absolute.path;
  await _requireRegularFile(absolute);
  if (!Platform.isWindows) await _requireOwnerOnlyPermissions(absolute);
  final protected = await File(absolute).readAsBytes();
  final kek = await platformKekProtector().unwrap(protected);
  if (kek.length != 32) {
    kek.fillRange(0, kek.length, 0);
    throw StateError('Protected KEK must contain exactly 32 bytes');
  }
  return kek;
}

/// Lowers an existing KEK file to `0600` on POSIX so [readKekFile] accepts it.
///
/// A KEK restored from a backup archive is written by ordinary file copy, which
/// inherits the umask default (`0644` on Linux) and would otherwise be rejected
/// by the fail-closed owner-only permission check. No-op on Windows, where
/// DPAPI protects the blob instead of file permissions and libc is never loaded.
Future<void> secureRestoredKekFile(String path) async {
  if (Platform.isWindows) return;
  final absolute = File(path).absolute.path;
  await _requireRegularFile(absolute);
  _posixFileMode.setMode(absolute, 0x180); // 0600
}

/// Writes the platform-protected KEK file atomically.
///
/// Windows: DPAPI blob. POSIX: raw 32-byte KEK in a `0600` file inside a
/// `0700` parent directory. An existing destination is replaced atomically;
/// callers that must never overwrite (the KEK provider) check existence first.
Future<void> writeKekFile(String path, Uint8List kek) async {
  if (kek.length != 32) {
    throw ArgumentError('KEK must contain exactly 32 bytes');
  }
  final absolute = File(path).absolute.path;
  final protected = await platformKekProtector().wrap(kek);
  if (Platform.isWindows) {
    await File(absolute).parent.create(recursive: true);
    await _atomicWrite(absolute, protected);
    return;
  }
  await _ensurePrivateDirectory(File(absolute).parent.path);
  await _atomicWrite0600(absolute, protected);
}

/// An explicitly injected development/test key. Never reads the environment or
/// acts as an automatic fallback for a failed production key provider.
final class EnvKeyProvider implements KeyProvider {
  EnvKeyProvider(this.base64Key);
  final String base64Key;

  @override
  Future<Uint8List> loadKek() async {
    final key = base64Decode(base64Key);
    if (key.length != 32) {
      throw const FormatException('KEK must contain exactly 32 bytes');
    }
    return key;
  }
}

/// Stores only a current-Windows-user DPAPI protected random 32-byte KEK.
/// Existing unreadable or invalid key files fail closed and are never replaced.
final class DpapiKeyProvider implements KeyProvider {
  DpapiKeyProvider({required this.path});
  final String path;
  static final _pending = <String, Future<Uint8List>>{};

  @override
  Future<Uint8List> loadKek() {
    if (!Platform.isWindows) {
      return Future.error(UnsupportedError('DPAPI requires Windows'));
    }
    final absolute = File(path).absolute.path;
    final pending = _pending[absolute];
    if (pending != null) return pending.then(Uint8List.fromList);
    final future = _load(absolute).whenComplete(() {
      _pending.remove(absolute);
    });
    _pending[absolute] = future;
    return future.then(Uint8List.fromList);
  }

  Future<Uint8List> _load(String absolute) async {
    final file = File(absolute);
    await file.parent.create(recursive: true);
    final claim = await File('$absolute.lock').open(mode: FileMode.append);
    await claim.lock(FileLock.blockingExclusive);
    try {
      if (await file.exists()) {
        final protected = await file.readAsBytes();
        final key = _dpapi(protected, protect: false);
        if (key.length != 32) {
          key.fillRange(0, key.length, 0);
          throw StateError('Invalid protected KEK length');
        }
        return key;
      }
      final random = Random.secure();
      final key = Uint8List.fromList(
        List.generate(32, (_) => random.nextInt(256)),
      );
      try {
        final protected = _dpapi(key, protect: true);
        // A crash during this write leaves an invalid file: next startup fails
        // closed instead of silently generating a key that loses existing data.
        await file.writeAsBytes(protected, flush: true);
        return key;
      } catch (_) {
        key.fillRange(0, key.length, 0);
        rethrow;
      }
    } finally {
      await claim.unlock();
      await claim.close();
    }
  }
}

/// Stores a raw 32-byte KEK in a `0600` file on POSIX platforms.
///
/// A missing file is generated from a CSPRNG and written atomically with
/// `0600` permissions. An existing file with permissions wider than `0600`,
/// the wrong length, or the wrong type (symlink/directory) fails closed: it is
/// never overwritten and never silently regenerated.
final class FileKekKeyProvider implements KeyProvider {
  FileKekKeyProvider({required this.path});
  final String path;
  static final _pending = <String, Future<Uint8List>>{};

  @override
  Future<Uint8List> loadKek() {
    if (Platform.isWindows) {
      return Future.error(
        UnsupportedError('FileKekKeyProvider requires a POSIX platform'),
      );
    }
    final absolute = File(path).absolute.path;
    final pending = _pending[absolute];
    if (pending != null) return pending.then(Uint8List.fromList);
    final future = _load(absolute).whenComplete(() {
      _pending.remove(absolute);
    });
    _pending[absolute] = future;
    return future.then(Uint8List.fromList);
  }

  Future<Uint8List> _load(String absolute) async {
    await _ensurePrivateDirectory(File(absolute).parent.path);
    final claim = await File('$absolute.lock').open(mode: FileMode.append);
    await claim.lock(FileLock.blockingExclusive);
    try {
      if (await File(absolute).exists()) {
        await _requireRegularFile(absolute);
        await _requireOwnerOnlyPermissions(absolute);
        final key = await File(absolute).readAsBytes();
        if (key.length != 32) {
          key.fillRange(0, key.length, 0);
          throw StateError('KEK file must contain exactly 32 bytes');
        }
        return key;
      }
      final random = Random.secure();
      final key = Uint8List.fromList(
        List.generate(32, (_) => random.nextInt(256)),
      );
      try {
        await writeKekFile(absolute, key);
        return key;
      } catch (_) {
        key.fillRange(0, key.length, 0);
        rethrow;
      }
    } finally {
      await claim.unlock();
      await claim.close();
    }
  }
}

final class _DpapiKekProtector implements KekProtector {
  @override
  Future<Uint8List> unwrap(List<int> protectedBytes) async =>
      _dpapi(Uint8List.fromList(protectedBytes), protect: false);

  @override
  Future<List<int>> wrap(Uint8List kek) async => _dpapi(kek, protect: true);
}

/// POSIX has no OS-level key wrapping: the "protected" bytes are the raw KEK
/// and the `0600` file mode is the protection boundary.
final class _PlainKekProtector implements KekProtector {
  @override
  Future<Uint8List> unwrap(List<int> protectedBytes) async =>
      Uint8List.fromList(protectedBytes);

  @override
  Future<List<int>> wrap(Uint8List kek) async => Uint8List.fromList(kek);
}

/// Requires an existing regular file; symlinks and directories fail closed.
Future<void> _requireRegularFile(String path) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw StateError('KEK file does not exist: $path');
  }
  if (type != FileSystemEntityType.file) {
    throw StateError('KEK path must be a regular file: $path');
  }
}

/// Rejects KEK files with any permission outside `0600` (POSIX `st_mode`).
Future<void> _requireOwnerOnlyPermissions(String path) async {
  final stat = await FileStat.stat(path);
  // POSIX st_mode: the low 9 bits hold rwxrwxrwx. A secure KEK file is 0600 or
  // stricter (e.g. 0400); any group/other bit or an owner execute bit means the
  // file is not the one we generated, so fail closed instead of trusting it.
  final permissions = stat.mode & 0x1ff;
  if ((permissions & ~0x180) != 0) {
    throw StateError(
      'KEK file permissions must be 0600 or stricter (found '
      '${permissions.toRadixString(8)}): $path',
    );
  }
}

/// Creates missing directories in the chain with `0700` permissions.
Future<void> _ensurePrivateDirectory(String path) async {
  final directory = Directory(path);
  if (await directory.exists()) return;
  final parent = directory.parent;
  if (parent.path != directory.path) {
    await _ensurePrivateDirectory(parent.path);
  }
  await directory.create();
  _posixFileMode.setMode(directory.path, 0x1c0); // 0700
}

Future<void> _atomicWrite(String absolutePath, List<int> bytes) async {
  final temp = File('$absolutePath.tmp-$pid-${_randomToken()}');
  try {
    await temp.writeAsBytes(bytes, flush: true);
    await temp.rename(absolutePath);
  } catch (_) {
    if (await temp.exists()) {
      await temp.delete();
    }
    rethrow;
  }
}

/// Atomic write for POSIX KEK files: the temp file is `0600` before any secret
/// byte is written, then renamed over the destination.
Future<void> _atomicWrite0600(String absolutePath, List<int> bytes) async {
  final temp = File('$absolutePath.tmp-$pid-${_randomToken()}');
  try {
    await temp.create(exclusive: true);
    _posixFileMode.setMode(temp.path, 0x180); // 0600
    await temp.writeAsBytes(bytes, flush: true);
    await temp.rename(absolutePath);
  } catch (_) {
    if (await temp.exists()) {
      await temp.delete();
    }
    rethrow;
  }
}

String _randomToken() {
  final random = Random.secure();
  return List<int>.generate(
    8,
    (_) => random.nextInt(256),
  ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

/// POSIX permission changes performed in-process through libc.
///
/// `dart:io` can read [FileStat.mode] but cannot change it, and the contract
/// forbids depending on an external `chmod` process. Symbols are resolved
/// lazily; on Windows this class is never constructed (guarded below), so no
/// libc handle is ever loaded there. Every lookup/allocation/chmod failure
/// throws instead of silently skipping the permission change: writing a KEK
/// with unknown file modes must fail closed.
final class _PosixFileMode {
  _PosixFileMode() {
    if (Platform.isWindows) {
      throw UnsupportedError('POSIX file modes are not available on Windows');
    }
    try {
      final libc = DynamicLibrary.process();
      _chmod = libc.lookupFunction<_ChmodNative, _ChmodDart>('chmod');
      _malloc = libc.lookupFunction<_MallocNative, _MallocDart>('malloc');
      _release = libc.lookupFunction<_FreeNative, _FreeDart>('free');
    } catch (error) {
      throw StateError(
        'POSIX libc chmod/malloc/free lookup failed; refusing to write a KEK '
        'without confirmed 0600 permissions: $error',
      );
    }
  }

  late final _ChmodDart _chmod;
  late final _MallocDart _malloc;
  late final _FreeDart _release;

  void setMode(String path, int mode) {
    final encoded = Uint8List.fromList(utf8.encode(path));
    final buffer = _malloc(encoded.length + 1);
    if (buffer == nullptr) {
      throw StateError('Unable to allocate path buffer for chmod');
    }
    try {
      if (encoded.isNotEmpty) {
        buffer.asTypedList(encoded.length).setAll(0, encoded);
      }
      buffer[encoded.length] = 0;
      if (_chmod(buffer, mode) != 0) {
        throw StateError('Unable to set permissions on $path');
      }
    } finally {
      _release(buffer);
    }
  }
}

typedef _ChmodNative = Int32 Function(Pointer<Uint8>, Uint32);
typedef _ChmodDart = int Function(Pointer<Uint8>, int);
typedef _MallocNative = Pointer<Uint8> Function(IntPtr);
typedef _MallocDart = Pointer<Uint8> Function(int);
typedef _FreeNative = Void Function(Pointer<Uint8>);
typedef _FreeDart = void Function(Pointer<Uint8>);

/// Lazily initialized so Windows never touches libc symbols.
final _posixFileMode = _PosixFileMode();

final class _Blob extends Struct {
  @Uint32()
  external int length;
  external Pointer<Uint8> data;
}

final _crypt32 = DynamicLibrary.open('crypt32.dll');
final _kernel = DynamicLibrary.open('kernel32.dll');
typedef _DpapiNative =
    Int32 Function(
      Pointer<_Blob>,
      Pointer<Void>,
      Pointer<_Blob>,
      Pointer<Void>,
      Pointer<Void>,
      Uint32,
      Pointer<_Blob>,
    );
typedef _Dpapi =
    int Function(
      Pointer<_Blob>,
      Pointer<Void>,
      Pointer<_Blob>,
      Pointer<Void>,
      Pointer<Void>,
      int,
      Pointer<_Blob>,
    );
final _protect = _crypt32.lookupFunction<_DpapiNative, _Dpapi>(
  'CryptProtectData',
);
final _unprotect = _crypt32.lookupFunction<_DpapiNative, _Dpapi>(
  'CryptUnprotectData',
);
final _localFree = _kernel
    .lookupFunction<
      Pointer<Void> Function(Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>)
    >('LocalFree');
final _getHeap = _kernel
    .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
      'GetProcessHeap',
    );
final _alloc = _kernel
    .lookupFunction<
      Pointer<Uint8> Function(Pointer<Void>, Uint32, IntPtr),
      Pointer<Uint8> Function(Pointer<Void>, int, int)
    >('HeapAlloc');
final _free = _kernel
    .lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Pointer<Void>),
      int Function(Pointer<Void>, int, Pointer<Void>)
    >('HeapFree');

Uint8List _dpapi(Uint8List bytes, {required bool protect}) {
  if (bytes.isEmpty) throw StateError('Empty protected KEK');
  final heap = _getHeap();
  final input = _alloc(heap, 8, sizeOf<_Blob>()).cast<_Blob>();
  final output = _alloc(heap, 8, sizeOf<_Blob>()).cast<_Blob>();
  final data = _alloc(heap, 8, bytes.length);
  try {
    if (input == nullptr || output == nullptr || data == nullptr) {
      throw StateError('Native allocation failed');
    }
    data.asTypedList(bytes.length).setAll(0, bytes);
    input.ref
      ..length = bytes.length
      ..data = data;
    // CRYPTPROTECT_UI_FORBIDDEN; no LOCAL_MACHINE flag, so current user only.
    final success = (protect ? _protect : _unprotect)(
      input,
      nullptr,
      nullptr,
      nullptr,
      nullptr,
      1,
      output,
    );
    if (success == 0) throw StateError('Windows DPAPI key protection failed');
    return Uint8List.fromList(output.ref.data.asTypedList(output.ref.length));
  } finally {
    if (output != nullptr) {
      if (output.ref.data != nullptr) {
        output.ref.data
            .asTypedList(output.ref.length)
            .fillRange(0, output.ref.length, 0);
        _localFree(output.ref.data.cast());
      }
      _free(heap, 0, output.cast());
    }
    if (input != nullptr) _free(heap, 0, input.cast());
    if (data != nullptr) {
      data.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
      _free(heap, 0, data.cast());
    }
  }
}
