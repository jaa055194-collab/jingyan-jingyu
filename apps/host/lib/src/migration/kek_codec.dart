/// Platform KEK protection boundary for the migration tool.
///
/// The actual protection is owned by storage contract A
/// (`readKekFile`/`writeKekFile` in `lib/src/storage/key_provider.dart`). The
/// migration tool only consumes this interface: it must never implement a
/// second KEK envelope of its own.
library;

import 'dart:typed_data';

import '../storage/key_provider.dart';

/// Reads/writes the current-platform-protected KEK file.
abstract interface class HostKekCodec {
  /// Returns the raw 32-byte KEK stored at [path].
  Future<Uint8List> read(String path);

  /// Stores [kek] at [path] using the current platform protection
  /// (DPAPI on Windows, 0600 file on POSIX).
  Future<void> write(String path, Uint8List kek);
}

/// Production implementation delegating to storage contract A.
HostKekCodec platformHostKekCodec() => const _ContractAKekCodec();

final class _ContractAKekCodec implements HostKekCodec {
  const _ContractAKekCodec();

  @override
  Future<Uint8List> read(String path) => readKekFile(path);

  @override
  Future<void> write(String path, Uint8List kek) => writeKekFile(path, kek);
}
