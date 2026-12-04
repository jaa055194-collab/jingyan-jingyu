/// Whether this build may use plaintext HTTP for a non-loopback host.
///
/// The Android `selfhost` flavor also has to allow cleartext traffic in its
/// manifest; the build define only decides whether the app accepts the http://
/// scheme. Both are needed on Android, so a selfhost APK is built with
/// `--flavor selfhost --dart-define=JINGYU_ALLOW_INSECURE_HTTP=true`.
/// The standard build leaves this false and keeps rejecting plaintext HTTP.
const bool insecureHttpSupported = bool.fromEnvironment(
  'JINGYU_ALLOW_INSECURE_HTTP',
);
