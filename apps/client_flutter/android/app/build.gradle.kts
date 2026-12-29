// `java.io.File` written out in full fails here: in a Kotlin build script `java` resolves to
// the project's `java` extension, so import the class instead.
import java.io.File
import java.util.Properties
import java.util.jar.JarFile
import org.gradle.internal.os.OperatingSystem

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// --- Audit A-05: protected release signing --------------------------------
// The release build type must be signed with an independent, protected
// keystore — never the debug key. Configuration is read from (first wins):
//   1. Environment variables JINGYU_RELEASE_KEYSTORE_FILE,
//      JINGYU_RELEASE_KEYSTORE_PASSWORD, JINGYU_RELEASE_KEY_ALIAS,
//      JINGYU_RELEASE_KEY_PASSWORD (preferred for CI secrets).
//   2. android/key.properties (gitignored): storeFile, storePassword,
//      keyAlias, keyPassword. storeFile may be absolute or relative to the
//      android/ directory.
// When the configuration is missing or the keystore file does not exist,
// release builds FAIL via verifyReleaseSigning (wired into preReleaseBuild)
// and release.signingConfig stays null — never debug. Debug builds do not
// need any of this. See android/RELEASE_SIGNING.md.
class ReleaseSigning(
    val store: File,
    val storePassword: String,
    val alias: String,
    val keyPassword: String,
)

fun resolveReleaseSigning(): ReleaseSigning? {
    val properties = Properties()
    val propertiesFile = rootProject.file("key.properties")
    if (propertiesFile.isFile) {
        propertiesFile.inputStream().use { properties.load(it) }
    }
    fun value(property: String, env: String): String? =
        (System.getenv(env) ?: properties.getProperty(property))
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
    val path = value("storeFile", "JINGYU_RELEASE_KEYSTORE_FILE") ?: return null
    val storePassword =
        value("storePassword", "JINGYU_RELEASE_KEYSTORE_PASSWORD") ?: return null
    val alias = value("keyAlias", "JINGYU_RELEASE_KEY_ALIAS") ?: return null
    val keyPassword = value("keyPassword", "JINGYU_RELEASE_KEY_PASSWORD") ?: return null
    val store = rootProject.file(path)
    if (!store.isFile) return null
    return ReleaseSigning(store, storePassword, alias, keyPassword)
}

val releaseSigning = resolveReleaseSigning()

// Explicit opt-in unsigned verification mode (owner directive: no signing).
// Default stays false, so audit A-05 keeps failing closed without a protected
// keystore. When enabled, release artifacts are produced with signingConfig=null
// (unsigned, non-installable until signed) — never with the debug key.
val unsignedReleaseMode: Boolean =
    System.getenv("JINGYU_UNSIGNED_RELEASE")?.trim() == "true"

// --- Opt-in private DSH integration -----------------------------------------
// Public builds (the default, including every CI release) compile the no-op
// integration and never package DSH. Only an explicit private build supplies a
// verified official runtime payload and the matching dsh-Go source checkout.
val privateDsh: Boolean =
    System.getenv("JINGYU_PRIVATE_DSH")?.trim() == "true"
val privateDshAbi: String =
    System.getenv("JINGYU_DSH_ABI")?.trim().orEmpty()
val privateDshRuntimeDir: File? =
    System.getenv("JINGYU_DSH_RUNTIME_DIR")?.trim()?.takeIf { it.isNotEmpty() }?.let(::File)
val privateDshGoHome: File? =
    System.getenv("JINGYU_DSH_GO_HOME")?.trim()?.takeIf { it.isNotEmpty() }?.let(::File)
val privateDshGeneratedSourceRoot: File =
    layout.buildDirectory.dir("generated/privateDshRuntimeSources/app/android/app/src/main/kotlin/io/github").get().asFile

if (privateDsh) {
    require(privateDshAbi in listOf("arm64-v8a", "x86_64")) {
        "JINGYU_DSH_ABI must be arm64-v8a or x86_64 for a private DSH build"
    }
    val runtime = requireNotNull(privateDshRuntimeDir) {
        "JINGYU_DSH_RUNTIME_DIR is required for a private DSH build"
    }
    require(File(runtime, "assets/runtime/manifest.json").isFile) {
        "JINGYU_DSH_RUNTIME_DIR has no assets/runtime/manifest.json: ${runtime.path}"
    }
    require(File(runtime, "jniLibs/$privateDshAbi").isDirectory) {
        "JINGYU_DSH_RUNTIME_DIR has no jniLibs/$privateDshAbi: ${runtime.path}"
    }
    val goHome = requireNotNull(privateDshGoHome) {
        "JINGYU_DSH_GO_HOME is required for a private DSH build"
    }
    require(File(goHome, "app/android/app/src/main/kotlin").isDirectory) {
        "JINGYU_DSH_GO_HOME is not a dsh-Go checkout: ${goHome.path}"
    }
}

val stagePrivateDshRuntimeSources = tasks.register<Copy>("stagePrivateDshRuntimeSources") {
    onlyIf { privateDsh }
    if (privateDsh && privateDshGoHome != null) {
        from(privateDshGoHome) {
            include(
                "app/android/app/src/main/kotlin/io/github/*/dsh_app/runtime/TarExtractor.kt",
                "app/android/app/src/main/kotlin/io/github/*/dsh_app/runtime/ParallelXZInputStream.kt",
                "app/android/app/src/main/kotlin/io/github/*/dsh_app/runtime/AssetSeekableInputStream.kt",
            )
        }
        into(layout.buildDirectory.dir("generated/privateDshRuntimeSources"))
    }
}

android {
    namespace = "com.jingyu.client_flutter"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        buildConfig = privateDsh
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.jingyu.client_flutter"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        manifestPlaceholders["extractNativeLibs"] = privateDsh.toString()
        if (privateDsh) {
            ndk {
                abiFilters.clear()
                abiFilters += privateDshAbi
            }
        }
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    sourceSets {
        getByName("main") {
            if (privateDsh) {
                java.srcDir("src/privateDsh/kotlin")
                assets.srcDir("src/privateDsh/assets")
                java.srcDir(privateDshGeneratedSourceRoot)
            } else {
                java.srcDir("src/publicRuntime/kotlin")
            }
            privateDshRuntimeDir?.let { runtime ->
                if (privateDsh) {
                    assets.srcDir(File(runtime, "assets"))
                    jniLibs.srcDir(File(runtime, "jniLibs"))
                }
            }
        }
    }

    packaging {
        jniLibs {
            if (privateDsh) {
                // proot and its loaders are executed from nativeLibraryDir, so
                // they must be extracted instead of loaded from the APK.
                useLegacyPackaging = true
                // Keep the pinned Termux binaries byte-identical to the hashes
                // carried in the DSH runtime manifest.
                keepDebugSymbols += listOf(
                    "**/libproot.so",
                    "**/libproot-loader.so",
                    "**/libtalloc.so",
                    "**/libandroid-shmem.so",
                    "**/libtawcroot.so",
                )
            }
        }
    }

    androidResources {
        if (privateDsh) {
            // RuntimeInstaller reads xz through AssetFileDescriptor; compressed
            // assets have no seekable descriptor.
            noCompress += listOf("gz", "xz", "zst", "tar")
        }
    }

    signingConfigs {
        releaseSigning?.let { signing ->
            create("releaseProtected") {
                storeFile = signing.store
                storePassword = signing.storePassword
                keyAlias = signing.alias
                keyPassword = signing.keyPassword
            }
        }
    }

    buildTypes {
        release {
            // Audit A-05: never sign release with the debug key. Without the
            // protected keystore, signingConfig stays null and
            // verifyReleaseSigning fails the build before any release
            // artifact is produced. See android/RELEASE_SIGNING.md.
            signingConfig = releaseSigning?.let {
                signingConfigs.getByName("releaseProtected")
            }
            if (unsignedReleaseMode) {
                signingConfig = null
            }
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            if (privateDsh) {
                // Preserve the private driver identity for the final-APK gate
                // and keep the upstream helper classes used by the installer.
                proguardFiles("private-dsh-rules.pro")
            }
        }
        // Convenience variant for LOCAL release-mode runs only: release-mode
        // AOT, debug-signed, never publish. `flutter run --release` requires
        // the protected keystore; use `gradlew :app:assembleLocalRelease` for
        // a debug-signed convenience APK instead.
        create("localRelease") {
            initWith(getByName("release"))
            matchingFallbacks.clear()
            matchingFallbacks.addAll(listOf("release"))
            // Flutter's PluginHandler.copyAppBuildTypesToPlugin initWith-copies
            // every app build type into library plugin projects, and AGP
            // forbids the resource shrinker in libraries. Keep it off here so
            // the convenience variant cannot break plugin configuration.
            isShrinkResources = false
            signingConfig = signingConfigs.getByName("debug")
            isDebuggable = false
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

// Audit A-05 CI gate: cheap configuration-level assertions for the debug-only
// CI pipeline. Runs without any keystore and without building an APK:
//   gradlew :app:verifyDebugSigning
tasks.register("verifyDebugSigning") {
    val buildTypes = android.buildTypes
    doLast {
        val debug = buildTypes.getByName("debug")
        val release = buildTypes.getByName("release")
        if (!debug.isDebuggable) {
            throw GradleException("debug build type must stay debuggable")
        }
        if (debug.signingConfig?.name != "debug") {
            throw GradleException("debug build type must use the debug signing config")
        }
        if (release.isDebuggable) {
            throw GradleException("release build type must not be debuggable")
        }
        if (release.signingConfig?.name == "debug") {
            throw GradleException(
                "audit A-05: release is signed with the debug key; configure the " +
                    "protected release keystore (see android/RELEASE_SIGNING.md)",
            )
        }
    }
}

// --- Audit A-05: release gate + artifact provenance ------------------------
val isWindowsHost: Boolean = OperatingSystem.current().isWindows
val exeSuffix: String = if (isWindowsHost) ".exe" else ""

val keytoolTool = File(System.getProperty("java.home"), "bin/keytool$exeSuffix")
val jarsignerTool = File(System.getProperty("java.home"), "bin/jarsigner$exeSuffix")

val apkSignerTool: File? = run {
    val buildTools = File(android.sdkDirectory, "build-tools")
    val newest = buildTools.listFiles()
        ?.filter { it.isDirectory }
        ?.maxByOrNull { it.name }
    newest
        ?.let { File(it, if (isWindowsHost) "apksigner.bat" else "apksigner") }
        ?.takeIf { it.isFile }
}

fun runSigningTool(command: List<String>, env: Map<String, String> = emptyMap()): String {
    val effective =
        if (command.first().endsWith(".bat") || command.first().endsWith(".cmd")) {
            listOf("cmd", "/c") + command
        } else {
            command
        }
    val process = ProcessBuilder(effective).redirectErrorStream(true)
    if (env.isNotEmpty()) {
        process.environment().putAll(env)
    }
    val running = process.start()
    val output = running.inputStream.bufferedReader().readText()
    val code = running.waitFor()
    if (code != 0) {
        // Tool output never contains the passwords passed via the child env.
        throw GradleException(
            "signing verification tool failed (exit $code): ${command.first()}\n$output",
        )
    }
    return output
}

fun findBuiltApk(buildType: String): File {
    val candidates = listOf(
        layout.buildDirectory.file("outputs/flutter-apk/app-$buildType.apk"),
        layout.buildDirectory.file("outputs/apk/$buildType/app-$buildType.apk"),
    )
    for (candidate in candidates) {
        val file = candidate.get().asFile
        if (file.isFile) return file
    }
    val unsigned = layout.buildDirectory
        .file("outputs/apk/$buildType/app-$buildType-unsigned.apk")
        .get().asFile
    if (unsigned.isFile) {
        throw GradleException("artifact is unsigned: ${unsigned.path}")
    }
    throw GradleException(
        "no $buildType APK found under ${layout.buildDirectory.get().asFile.path}; " +
            "run the assemble task first",
    )
}

// Release gate: runs automatically before any release build (preReleaseBuild)
// and can be invoked directly by CI. Fails closed without the protected
// keystore, proves the store opens with the configured password/alias, and
// asserts the release build type is bound to it and not debuggable.
val verifyReleaseSigning = tasks.register("verifyReleaseSigning") {
    val signing = releaseSigning
    val buildTypes = android.buildTypes
    val keytool = keytoolTool
    doLast {
        val config = signing ?: throw GradleException(
            "Release signing is not configured (audit A-05). Provide " +
                "JINGYU_RELEASE_KEYSTORE_FILE, JINGYU_RELEASE_KEYSTORE_PASSWORD, " +
                "JINGYU_RELEASE_KEY_ALIAS and JINGYU_RELEASE_KEY_PASSWORD " +
                "(or android/key.properties). See android/RELEASE_SIGNING.md. " +
                "For local convenience runs use :app:assembleLocalRelease.",
        )
        val release = buildTypes.getByName("release")
        if (release.isDebuggable) {
            throw GradleException("release build type must not be debuggable")
        }
        if (release.signingConfig?.name != "releaseProtected") {
            throw GradleException("release must use the releaseProtected signing config")
        }
        runSigningTool(
            listOf(
                keytool.path, "-list",
                "-keystore", config.store.path,
                "-alias", config.alias,
                // The store password travels via the child environment,
                // never argv. JDK 9+ keytool reads -storepass:env. -list
                // does not accept or need -keypass; the signing build itself
                // receives both passwords through AGP's signing config.
                "-storepass:env", "JINGYU_RELEASE_KEYSTORE_PASSWORD",
            ),
            env = mapOf(
                "JINGYU_RELEASE_KEYSTORE_PASSWORD" to config.storePassword,
                "JINGYU_RELEASE_KEY_PASSWORD" to config.keyPassword,
            ),
        )
    }
}

tasks.configureEach {
    if (name == "preReleaseBuild" && !unsignedReleaseMode) {
        dependsOn(verifyReleaseSigning)
    }
}

// Unsigned verification gate: only usable with the explicit opt-in flag and
// only when release is not debuggable and has NO signing config at all. This
// guarantees the unsigned pipeline can never emit a debug-signed artifact.
val verifyUnsignedRelease = tasks.register("verifyUnsignedRelease") {
    val buildTypes = android.buildTypes
    doLast {
        if (!unsignedReleaseMode) {
            throw GradleException(
                "verifyUnsignedRelease requires JINGYU_UNSIGNED_RELEASE=true (explicit opt-in)",
            )
        }
        val release = buildTypes.getByName("release")
        if (release.isDebuggable) {
            throw GradleException("release build type must not be debuggable")
        }
        if (release.signingConfig != null) {
            throw GradleException("unsigned release must not bind any signingConfig")
        }
        println("verifyUnsignedRelease: release signingConfig=null (unsigned, non-distributable)")
    }
}

// Artifact provenance for the debug-only CI: after `flutter build apk --debug`,
// assert the actual APK signer is the Android debug certificate. No keystore
// configuration is required.
tasks.register("verifyDebugApkProvenance") {
    val apksigner = apkSignerTool
    doLast {
        val tool = apksigner ?: throw GradleException(
            "apksigner not found under ${android.sdkDirectory}/build-tools",
        )
        val apk = findBuiltApk("debug")
        val output = runSigningTool(
            listOf(tool.path, "verify", "--print-certs", apk.path),
        )
        if (!output.contains("CN=Android Debug")) {
            throw GradleException(
                "debug APK must carry the Android debug certificate (CN=Android Debug)",
            )
        }
        println("verifyDebugApkProvenance: ${apk.name} is debug-signed as expected")
    }
}

// Artifact provenance for release CI: after assembleRelease, assert the APK
// verifies, is NOT debug-signed, and its signer certificate SHA-256 equals the
// protected keystore's certificate fingerprint.
tasks.register("verifyReleaseApkProvenance") {
    val signing = releaseSigning
    val apksigner = apkSignerTool
    val keytool = keytoolTool
    doLast {
        val config = signing ?: throw GradleException(
            "protected release keystore is not configured; see android/RELEASE_SIGNING.md",
        )
        val tool = apksigner ?: throw GradleException(
            "apksigner not found under ${android.sdkDirectory}/build-tools",
        )
        val apk = findBuiltApk("release")
        val output = runSigningTool(
            listOf(tool.path, "verify", "--print-certs", apk.path),
        )
        if (output.contains("CN=Android Debug")) {
            throw GradleException("release APK is debug-signed (audit A-05)")
        }
        val apkDigest = Regex("certificate SHA-256 digest:\\s*([0-9a-fA-F]+)")
            .find(output)?.groupValues?.get(1)?.lowercase()
            ?: throw GradleException("could not read the APK signer certificate fingerprint")
        val storeOutput = runSigningTool(
            listOf(
                keytool.path, "-list", "-v",
                "-keystore", config.store.path,
                "-alias", config.alias,
                "-storepass:env", "JINGYU_RELEASE_KEYSTORE_PASSWORD",
            ),
            env = mapOf(
                "JINGYU_RELEASE_KEYSTORE_PASSWORD" to config.storePassword,
            ),
        )
        val storeDigest = Regex("SHA256:\\s*([0-9A-Fa-f:]+)")
            .find(storeOutput)?.groupValues?.get(1)?.replace(":", "")?.lowercase()
            ?: throw GradleException("could not read the keystore certificate fingerprint")
        if (apkDigest != storeDigest) {
            throw GradleException(
                "release APK signer does not match the protected release keystore certificate",
            )
        }
        println(
            "verifyReleaseApkProvenance: ${apk.name} signer matches the protected " +
                "release keystore ($apkDigest)",
        )
    }
}

// AABs use JAR signing, not APK Signature Scheme v2/v3. Verify the archive
// structure with jarsigner, then compare its certificate with the protected
// release keystore instead of merely checking that some signature is present.
tasks.register("verifyReleaseBundleProvenance") {
    val signing = releaseSigning
    val keytool = keytoolTool
    val jarsigner = jarsignerTool
    val bundle = layout.buildDirectory.file("outputs/bundle/release/app-release.aab")
    doLast {
        val config = signing ?: throw GradleException(
            "protected release keystore is not configured; see android/RELEASE_SIGNING.md",
        )
        val aab = bundle.get().asFile
        if (!aab.isFile) {
            throw GradleException("no release AAB found at ${aab.path}; run bundleRelease first")
        }
        runSigningTool(listOf(jarsigner.path, "-verify", aab.path))
        // Plain jarsigner accepts unsigned jars, while -strict also rejects the
        // normal self-signed Android certificate chain. Read every signable
        // entry with verification enabled so digest errors and unsigned content
        // fail closed without rejecting a legitimate self-signed release key.
        fun isSignatureMetadata(name: String): Boolean {
            val upper = name.uppercase()
            if (upper == "META-INF/MANIFEST.MF") return true
            if (!upper.startsWith("META-INF/")) return false
            val base = upper.removePrefix("META-INF/")
            if (base.contains('/')) return false
            return base.startsWith("SIG-") || listOf(".SF", ".RSA", ".DSA", ".EC")
                .any(base::endsWith)
        }
        JarFile(aab, true).use { jar ->
            val signatureFiles = jar.entries().asSequence()
                .filter {
                    !it.isDirectory && isSignatureMetadata(it.name) &&
                        it.name.endsWith(".SF", ignoreCase = true)
                }
                .toList()
            if (signatureFiles.size != 1) {
                throw GradleException(
                    "release AAB must have exactly one signer; found ${signatureFiles.size}",
                )
            }
            val buffer = ByteArray(64 * 1024)
            for (entry in jar.entries().asSequence()) {
                if (entry.isDirectory || isSignatureMetadata(entry.name)) continue
                jar.getInputStream(entry).use { input ->
                    while (input.read(buffer) != -1) {
                        // Reading the entire entry makes JarFile verify its digest.
                    }
                }
                if (entry.certificates.isNullOrEmpty()) {
                    throw GradleException("unsigned AAB entry: ${entry.name}")
                }
            }
        }
        val output = runSigningTool(
            listOf(keytool.path, "-printcert", "-jarfile", aab.path),
        )
        if (output.contains("CN=Android Debug")) {
            throw GradleException("release AAB is debug-signed")
        }
        val bundleDigest = Regex("SHA256:\\s*([0-9A-Fa-f:]+)")
            .find(output)?.groupValues?.get(1)?.replace(":", "")?.lowercase()
            ?: throw GradleException("could not read the AAB signer certificate fingerprint")
        val storeOutput = runSigningTool(
            listOf(
                keytool.path, "-list", "-v",
                "-keystore", config.store.path,
                "-alias", config.alias,
                "-storepass:env", "JINGYU_RELEASE_KEYSTORE_PASSWORD",
            ),
            env = mapOf(
                "JINGYU_RELEASE_KEYSTORE_PASSWORD" to config.storePassword,
            ),
        )
        val storeDigest = Regex("SHA256:\\s*([0-9A-Fa-f:]+)")
            .find(storeOutput)?.groupValues?.get(1)?.replace(":", "")?.lowercase()
            ?: throw GradleException("could not read the keystore certificate fingerprint")
        if (bundleDigest != storeDigest) {
            throw GradleException(
                "release AAB signer does not match the protected release keystore certificate",
            )
        }
        println(
            "verifyReleaseBundleProvenance: ${aab.name} signer matches the protected " +
                "release keystore ($bundleDigest)",
        )
    }
}

// The Live2D viewer page from packages/jingyu_live2d_web goes into the APK assets under
// live2d/viewer/, where Live2DPlatformView serves it (see Live2DViewerRoutes).
// Uses the AGP Sources API (addGeneratedSourceDirectory), as in "Contribute generated sources
// to the build": https://developer.android.com/build/extend-agp
val live2dViewerWeb = file("../../../../packages/jingyu_live2d_web/web")

androidComponents {
    onVariants { variant ->
        val sync = tasks.register<SyncLive2DViewerAssets>(
            "syncLive2DViewerAssets${variant.name.replaceFirstChar { it.uppercase() }}",
        ) {
            webDirectory.set(live2dViewerWeb)
        }
        variant.sources.assets?.addGeneratedSourceDirectory(
            sync,
            SyncLive2DViewerAssets::outputDirectory,
        )
    }
}

if (privateDsh) {
    android.sourceSets.getByName("test").java.srcDir("src/testPrivateDsh/kotlin")
    tasks.configureEach {
        if (name.startsWith("compile") && name.endsWith("Kotlin")) {
            dependsOn(stagePrivateDshRuntimeSources)
        }
    }
}

dependencies {
    if (privateDsh) {
        // The official rootfs is tar.xz. The three upstream helper sources are
        // staged from the matching dsh-Go checkout, not vendored into this repo.
        implementation("org.tukaani:xz:1.10")
        testImplementation("org.json:json:20240303")
    }
    // WebViewAssetLoader and WebViewCompat.addWebMessageListener for the Live2D preview.
    implementation("androidx.webkit:webkit:1.18.0")
    // RAR4/RAR5 reading for the device-local Live2D import (read-only; the UnRAR licence text
    // ships in THIRD_PARTY_NOTICES.md and assets/licenses/junrar.txt).
    implementation("com.github.junrar:junrar:8.1.2")
    // R3/G5: system-scheduled compensation for on-device DSH task reminders. The
    // worker only reads durable state; it never starts the DSH runtime.
    implementation("androidx.work:work-runtime-ktx:2.10.0")
    testImplementation("junit:junit:4.13.2")
}

flutter {
    source = "../.."
}

/**
 * Copies the Live2D viewer and the small default VRM fallback page into
 * `<output>/live2d/viewer/`. Fails if a page file is missing.
 * The PurismCore runtime is fetched separately (tool/fetch_purismcore.ps1) and is not in git,
 * so a missing runtime only warns; its MIT LICENSE must ship with it whenever it is present.
 */
abstract class SyncLive2DViewerAssets : DefaultTask() {
    @get:InputDirectory
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val webDirectory: DirectoryProperty

    @get:OutputDirectory
    abstract val outputDirectory: DirectoryProperty

    @TaskAction
    fun sync() {
        val web = webDirectory.get().asFile
        val out = outputDirectory.get().asFile
        out.deleteRecursively()
        val viewer = File(out, "live2d/viewer")
        for (name in listOf(
            "live2d_viewer.html",
            "live2d_viewer.js",
            "live2d_renderer_webgl.js",
            "live2d_texture_budget.js",
            "live2d_motion.js",
            "live2d_behavior.js",
            "live2d_physics.js",
            "live2d_pose.js",
        )) {
            val source = File(web, name)
            if (!source.isFile) {
                throw GradleException("Live2D viewer file is missing: ${source.path}")
            }
            source.copyTo(File(viewer, name), overwrite = true)
        }
        // The small default VRM fallback page and its synthetic asset are
        // independent of the optional PurismCore runtime.
        for (name in listOf(
            "vrm/vrm_viewer.html",
            "vrm/vrm_viewer.js",
            "vrm/default.glb",
            "vrm/vendor/three.module.js",
            "vrm/vendor/three.core.js",
            "vrm/vendor/three-vrm.module.js",
            "vrm/vendor/LICENSE-three.txt",
            "vrm/vendor/LICENSE-three-vrm.txt",
            "vrm/vendor/loaders/GLTFLoader.js",
            "vrm/vendor/utils/BufferGeometryUtils.js",
        )) {
            val source = File(web, name)
            if (!source.isFile) {
                throw GradleException("VRM viewer file is missing: ${source.path}")
            }
            val target = File(viewer, name)
            target.parentFile?.mkdirs()
            source.copyTo(target, overwrite = true)
        }
        val runtime = File(web, "runtime/purismcore")
        val core = File(runtime, "purismcore.js")
        if (!core.isFile) {
            logger.warn(
                "warning: PurismCore runtime not found at ${core.path}. The APK will not include it " +
                    "and the Live2D preview will fail to load. " +
                    "Run packages/jingyu_live2d_web/tool/fetch_purismcore.ps1 before building.",
            )
            return
        }
        val license = File(runtime, "LICENSE")
        if (!license.isFile) {
            throw GradleException("PurismCore LICENSE is missing next to ${core.path}")
        }
        core.copyTo(File(viewer, "runtime/purismcore/purismcore.js"), overwrite = true)
        license.copyTo(File(viewer, "runtime/purismcore/LICENSE"), overwrite = true)
    }
}
