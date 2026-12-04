# Android release signing (audit A-05)

`release` must never be signed with the debug key. The release build type reads
an **independent, protected keystore**; when that configuration is missing the
release build **fails before producing any artifact** (`verifyReleaseSigning`,
wired into `preReleaseBuild`). Debug builds are unaffected and still work on any
machine with no keystore at all — the existing debug-only CI
(`flutter build apk --debug`) keeps passing.

## Protected configuration (human / CI secret step)

Provide all four values, either as environment variables (preferred for CI) or
in `android/key.properties` (already gitignored, never commit it). Environment
variables win over the properties file.

| Environment variable             | `key.properties` key | Meaning                          |
| -------------------------------- | -------------------- | -------------------------------- |
| `JINGYU_RELEASE_KEYSTORE_FILE`   | `storeFile`          | Keystore path (absolute, or relative to `android/`) |
| `JINGYU_RELEASE_KEYSTORE_PASSWORD` | `storePassword`    | Keystore password                |
| `JINGYU_RELEASE_KEY_ALIAS`       | `keyAlias`           | Signing key alias inside the store |
| `JINGYU_RELEASE_KEY_PASSWORD`    | `keyPassword`        | Password of that key             |

The keystore file itself (`**/*.jks`, `**/*.keystore`) is gitignored too. Store
it and its passwords only in protected CI secrets / a password manager. Losing
the release key breaks the upgrade chain for every installed client; leaking it
lets anyone sign updates that devices will trust. Generate it once, e.g.:

```
keytool -genkeypair -v -keystore jingyu-release.jks -alias jingyu-release `
  -keyalg RSA -keysize 4096 -validity 10950
```

## Convenience runs (separate variant, never publish)

`flutter run --release` / `flutter build apk --release` now require the
protected keystore. For local release-mode convenience runs use the separate
`localRelease` build type, which is release-mode AOT but debug-signed:

```
gradlew :app:assembleLocalRelease
```

Its APK is for development only: it is debug-signed, must never be distributed,
and cannot upgrade a release-signed install. Resource shrinking stays off in
this build type because Flutter's `PluginHandler.copyAppBuildTypesToPlugin`
copies custom app build types into library plugin projects, where AGP forbids
the resource shrinker.

## CI verification hooks

All hooks are plain Gradle tasks in `app/build.gradle.kts`; they need no
keystore unless stated otherwise. Verification tools receive the resolved store
password through the **child process environment** (`keytool -storepass:env`),
not command-line arguments, whether the configuration came from the environment
or `key.properties`; passwords therefore do not appear in the process list or
failure messages. `apksigner verify` only reads an existing artifact and needs
no password.

- `gradlew :app:verifyDebugSigning` — configuration-level gate for the
  debug-only pipeline: debug stays debuggable and debug-signed; release is
  never debug-signed and never debuggable. Runs without any keystore.
- `gradlew :app:verifyDebugApkProvenance` — after `flutter build apk --debug`:
  runs `apksigner verify --print-certs` on the artifact and asserts the signer
  is the Android debug certificate (`CN=Android Debug`).
- `gradlew :app:verifyReleaseSigning` — release gate (also runs automatically
  before any release build): protected configuration present, keystore opens
  with the configured password/alias (`keytool`), release not debuggable and
  bound to the `releaseProtected` signing config. Fails without the keystore.
- `gradlew :app:verifyReleaseApkProvenance` — after a release build: the APK
  verifies with `apksigner`, is **not** debug-signed, and its signer certificate
  SHA-256 fingerprint equals the protected keystore's certificate fingerprint.

A release CI job therefore looks like:

```
# secrets injected as JINGYU_RELEASE_* environment variables
gradlew :app:verifyReleaseSigning :app:assembleRelease :app:verifyReleaseApkProvenance
```

Wiring these invocations into `.github/workflows/ci.yml` is intentionally left
to the CI owner (outside the A-05 code scope); the debug job only needs
`verifyDebugSigning` added next to its existing `flutter build apk --debug`.
