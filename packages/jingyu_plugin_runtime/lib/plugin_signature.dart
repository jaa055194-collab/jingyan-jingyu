/// B5 PAR-17 detached Ed25519 publisher-signature verification.
///
/// This entry point exposes the standalone verifier plus the types accepted by
/// `PluginInstaller(signatureVerifier: ...)`. Callers must import it explicitly;
/// the legacy runtime barrel is unchanged.
library;

export 'src/plugin_signature.dart';
