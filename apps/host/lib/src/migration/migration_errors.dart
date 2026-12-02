/// Fail-closed error types shared by the host migration/backup tool.
///
/// Messages must never contain passphrases, KEKs, DEKs, or plaintext key
/// material. Callers only print [code] and [message].
library;

/// Exit-code classes required by the operator contract.
///
/// * usage / passphrase -> 2 (arguments or passphrase wrong)
/// * corrupted -> 3 (package framing, digest, or member hash mismatch)
/// * probeFailed -> 4 (decrypted data cannot be read on the target side)
/// * io -> 1 (unexpected local I/O or internal failure)
enum MigrationFailureKind { usage, passphrase, corrupted, probeFailed, io }

final class MigrationException implements Exception {
  const MigrationException(this.kind, this.code, this.message);

  const MigrationException.usage(String code, String message)
    : this(MigrationFailureKind.usage, code, message);

  const MigrationException.passphrase(String code, String message)
    : this(MigrationFailureKind.passphrase, code, message);

  const MigrationException.corrupted(String code, String message)
    : this(MigrationFailureKind.corrupted, code, message);

  const MigrationException.probe(String code, String message)
    : this(MigrationFailureKind.probeFailed, code, message);

  const MigrationException.io(String code, String message)
    : this(MigrationFailureKind.io, code, message);

  final MigrationFailureKind kind;

  /// Stable machine-readable identifier (ASCII, no secrets).
  final String code;

  /// Human-readable explanation (Chinese, no secrets).
  final String message;

  int get exitCode => switch (kind) {
    MigrationFailureKind.usage || MigrationFailureKind.passphrase => 2,
    MigrationFailureKind.corrupted => 3,
    MigrationFailureKind.probeFailed => 4,
    MigrationFailureKind.io => 1,
  };

  @override
  String toString() => 'MigrationException($code): $message';
}
