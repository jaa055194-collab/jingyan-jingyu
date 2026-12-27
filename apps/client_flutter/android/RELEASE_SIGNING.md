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
- `gradlew :app:verifyReleaseBundleProvenance` — after `flutter build appbundle
  --release`: verifies the AAB's JAR signature with `jarsigner`, reads every
  signable entry through `JarFile` verification to reject unsigned content,
  requires exactly one signer, rejects a debug signer, and compares the `keytool
  -printcert -jarfile` certificate fingerprint with the protected keystore.
  Plain `jarsigner -verify` accepts unsigned archives, while `-strict` rejects
  the normal self-signed Android certificate chain, so full entry coverage is
  checked explicitly instead of relying on either exit code alone. AABs do not
  use the APK v2/v3 signature scheme, so running `apksigner` on them would not
  validate their publication signature.

A release CI job therefore looks like:

```
# secrets injected as JINGYU_RELEASE_* environment variables
gradlew :app:verifyReleaseSigning :app:assembleRelease :app:verifyReleaseApkProvenance
flutter build appbundle --release
gradlew :app:verifyReleaseBundleProvenance
```

## Protected Android release workflow

`.github/workflows/android-release.yml` is the only release pipeline. It runs
only on a pushed `v*` tag or an explicit `workflow_dispatch`, uses the GitHub
**`production` environment** (configure required reviewers there before the
first release), and has read-only repository permissions. No release secret is
injected into pull-request CI; the debug job only needs `verifyDebugSigning`.

Configure all four secrets in the `production` environment, never as repository
secrets available to forks:

| Secret | Purpose |
| --- | --- |
| `JINGYU_RELEASE_KEYSTORE_BASE64` | Base64 transport of the `.jks`, decoded by the workflow into `$RUNNER_TEMP/jingyu-release.jks` (mode 0600) |
| `JINGYU_RELEASE_KEYSTORE_PASSWORD` | Keystore password |
| `JINGYU_RELEASE_KEY_ALIAS` | Signing key alias |
| `JINGYU_RELEASE_KEY_PASSWORD` | Signing key password |

Base64 is only a transport encoding, not encryption. The workflow never prints
the keystore or secret values, removes the temporary keystore and
`keystore-public.txt` in an `if: always()` step, and fails before any build if a
secret is empty or the base64 cannot be decoded.

The release job runs, in order:

1. `flutter pub get --enforce-lockfile`, then `flutter build apk --release
   --config-only` to inject the gitignored Gradle wrapper without executing a
   build task or producing an APK;
2. `:app:verifyReleaseSigning` (fails before an APK exists if configured signing
   material is missing, cannot be opened, or release is not bound to
   `releaseProtected`);
3. `flutter build appbundle --release` and
   `:app:verifyReleaseBundleProvenance` for `app-release.aab`; the AAB and its
   `AAB-PROVENANCE.txt` are staged with the APKs for upload;
4. `flutter build apk --release` and the existing
   `:app:verifyReleaseApkProvenance` gate for the universal `app-release.apk`;
5. `flutter build apk --release --split-per-abi`, then `apksigner verify
   --print-certs` for every supported ABI APK. The workflow rejects
   `CN=Android Debug`, compares each signer certificate's SHA-256 with the
   protected keystore certificate, and writes `APK-PROVENANCE.txt`;
6. the APK model/licence gate writes `apk-licenses.json`, then the workflow
   covers the APKs, AAB, provenance and licence report with `SHA256SUMS`;
7. upload of Android APKs, the AAB, `SHA256SUMS`, both provenance files, and the
   non-secret `apk-licenses.json` only (30-day retention). No keystore,
   `key.properties`, Windows build, or signing material is uploaded.

Local dry runs still require the four build environment variables (`keytool`
and Gradle read them). Do not use a production keystore on a developer machine
without the same protected-environment controls.

V2 actual-run update (2026-12-27, product candidate `8d7f0747`): manual
`workflow_dispatch` run `52029425661` reached the `production` job and failed
at **Materialize protected keystore** before any build because the
`JINGYU_RELEASE_*` environment secrets are not configured. This is an expected
fail-closed result, not evidence of a signed release artifact. The original
failure log is retained under `apps/client_flutter/evidence/r3/batch3/V2/integration/`.
The first successful signed pipeline execution therefore remains outstanding:
configure the four protected secrets, dispatch on the intended candidate, verify
the manual certificate fingerprint, download the complete artifact set and check
`SHA256SUMS`. The V2 local universal APK is debug-signed/non-distributable and
must never substitute for that production run.

## Unsigned release-artifact verification (owner "no signing" directive)

Owner decision on 2026-12-27: V2 收尾 does **not** sign release artifacts ("无签名"),
so the `JINGYU_RELEASE_*` signing secrets are **not** provisioned for V2. That
decision does not relax A-05: `android-release.yml` and the default
`verifyReleaseSigning` gate stay fail-closed exactly as above.

What exists instead is a separate, manual, explicitly **unsigned** verification
pipeline, `.github/workflows/android-release-unsigned.yml`, plus an opt-in Gradle
mode in `android/app/build.gradle.kts`:

- Set `JINGYU_UNSIGNED_RELEASE=true` to enable `unsignedReleaseMode`. In that
  mode `release.signingConfig` is forced to `null` (never the debug key) and
  `preReleaseBuild` does not depend on `verifyReleaseSigning`. Without the
  environment variable the default behavior is unchanged.
- `:app:verifyUnsignedRelease` asserts the flag is on, `release` is not
  debuggable and `release.signingConfig == null`; the workflow also runs
  `:app:verifyDebugSigning`.
- The workflow builds `app-release.aab`, universal `app-release.apk` and
  `app-<abi>-release.apk` for `android-arm,android-arm64,android-x64`, checks with
  `apksigner`/`jarsigner` that no artifact is signed, and runs
  `tool/verify_unsigned_release.py`. That tool re-proves unsigned status,
  enforces exact ABI coverage, runs `check_release_apk_licenses.py`, and writes
  `UNSIGNED-RELEASE-PROVENANCE.json`, `UNSIGNED-RELEASE-NOTICE.txt` and
  `SHA256SUMS` over the artifact set.

**Non-distributable, non-installable.** An unsigned APK cannot be installed by
Android, and an unsigned AAB cannot be uploaded to Play. These artifacts are
build-integrity evidence only (ABI set, license boundary, SHA-256 digests) and
are never staged for app-update, tagged, released or deployed. Only the signed
`android-release.yml` path can produce distributable release packages.
