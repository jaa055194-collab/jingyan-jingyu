# Private DSH integration: preserve the runtime entry and its exact class
# identity for the final-APK evidence gate.
-keep class com.jingyu.client_flutter.official.PrivateDshRuntimeDriver { *; }
-keep class com.jingyu.client_flutter.official.PrivateDshRuntimeInstaller { *; }
-keep class com.jingyu.client_flutter.official.PrivateDshRuntimeManifest { *; }
-keep class com.jingyu.client_flutter.official.OfficialRuntimeIntegration { *; }
-keep class io.github.ccch1mneyyy.dsh_app.runtime.TarExtractor { *; }
-keep class io.github.ccch1mneyyy.dsh_app.runtime.ParallelXZInputStream { *; }
-keep class io.github.ccch1mneyyy.dsh_app.runtime.AssetSeekableInputStream { *; }
