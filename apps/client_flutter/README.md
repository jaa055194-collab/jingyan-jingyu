# M11 Flutter Android client shell

Android Flutter shell with local package dependencies, durable client controllers and native adapters. New/existing account onboarding calls the host's invitation redemption/device login APIs, stores credentials through Android protected storage, and isolates local snapshots by host/account/device. Access-token renewal preserves pending messages. See the [acceptance record](requirements-traceability.md) for implemented and unverified scope.

Run with Flutter 3.50 / Dart 3.14, Android SDK 36 and JDK 21:

```powershell
flutter pub get
flutter analyze
flutter test
flutter build apk --debug
```

Device PIN/session credentials use Android Keystore-backed protected storage; application snapshots go to the application data directory. Trusted host identity requires server configuration `JINGYU_HOST_ACCOUNT_ID` and `JINGYU_HOST_DEVICE_ID` matching an authenticated administrator. Defaults fail closed.

Actual Before/After captures and their limitations are indexed in [evidence](evidence/README.md). No real-device acceptance is claimed unless the linked record explicitly provides it.
