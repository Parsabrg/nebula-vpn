import java.security.MessageDigest
import java.util.Base64
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing material, kept outside every copy of the repository: the
// release machine holds it in ~/.nebula-release (key.properties naming the
// keystore by absolute path), or wherever NEBULA_KEY_PROPERTIES points. A
// file inside the tree was one `git add -f` away from being published (review
// S-09); android/key.properties is still read, last, for older setups.
// Absent (CI, a fresh clone, any machine that is not the release machine) this
// stays null and the release build below falls back to debug signing rather
// than failing -- an unsigned-for-release build is still useful for checking
// that the app compiles, and only the release machine can produce a
// distributable one.
val keystoreProperties = Properties().apply {
    val file = listOfNotNull(
        System.getenv("NEBULA_KEY_PROPERTIES")?.let { File(it) },
        File(System.getProperty("user.home"), ".nebula-release/key.properties"),
        rootProject.file("key.properties"),
    ).firstOrNull { it.isFile }
    file?.inputStream()?.use { load(it) }
}
val hasReleaseSigning = keystoreProperties.getProperty("storeFile") != null

// A release build without the release key is debug-signed, which any copy of
// the Android SDK can forge (review S-08). That is only allowed when asked for
// by name, as CI does for its -tosign builds, so a release machine that lost
// its key fails here instead of quietly producing a forgeable APK.
val allowDebugSignedRelease = System.getenv("NEBULA_ALLOW_DEBUG_SIGNED_RELEASE") == "1"
if (!hasReleaseSigning && !allowDebugSignedRelease &&
    gradle.startParameter.taskNames.any { it.contains("Release", ignoreCase = true) }
) {
    throw GradleException(
        "No release key found (NEBULA_KEY_PROPERTIES, ~/.nebula-release/key.properties " +
            "or android/key.properties). Set NEBULA_ALLOW_DEBUG_SIGNED_RELEASE=1 to build " +
            "a debug-signed release APK that is not for distribution."
    )
}

// A release build may carry the address of one deployment; if it does, that
// address must be https, or the build stops here with the fix in the message
// rather than shipping an app that sends credentials in the clear.
//
// Carrying none is the normal case: a generic build is paired with a
// deployment on first launch (lib/core/pairing/pairing.dart).
//
// Flutter hands dart-defines to Gradle base64-encoded and comma-separated.
val releaseRequested = gradle.startParameter.taskNames.any {
    it.contains("release", ignoreCase = true)
}
if (releaseRequested) {
    val dartDefines = (project.findProperty("dart-defines") as String?)
        ?.split(",")
        ?.filter { it.isNotBlank() }
        ?.map { encoded ->
            try {
                String(Base64.getDecoder().decode(encoded))
            } catch (error: IllegalArgumentException) {
                encoded
            }
        }
        .orEmpty()
    val apiBaseUrl = dartDefines
        .firstOrNull { it.startsWith("API_BASE_URL=") }
        ?.removePrefix("API_BASE_URL=")
    if (apiBaseUrl != null && !apiBaseUrl.startsWith("https://")) {
        throw GradleException(
            "API_BASE_URL must be https:// in a release build (got \"$apiBaseUrl\"). " +
                "Leave it out entirely for a generic build that is paired on first launch.",
        )
    }
}

android {
    namespace = "org.nebulavpn.nebula_mobile"

    // Lint's release pass runs over every plugin's sources too, and under
    // AGP 9.3.1 with Kotlin 2.4.20 its Java parser fails on
    // camera_android_camerax with a NoSuchMethodError: a fault inside lint
    // (it says so), not in the build. The app's own checks are the
    // analyzer, the Dart tests and the JVM unit tests.
    lint {
        checkReleaseBuilds = false
    }
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "org.nebulavpn.nebula_mobile"
        // Android 8.0 (API 26), the minimum supported version.
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // On-device tests install beside the everyday app instead of over it
        // (docs/runbooks/device-tests.md):
        //   flutter build apk -P nebula.applicationIdSuffix=.devicetest
        // Unset in every real build.
        (project.findProperty("nebula.applicationIdSuffix") as String?)?.let {
            applicationIdSuffix = it
        }
        // The name under the launcher icon and in Android's VPN settings, so
        // a build installed beside the everyday app can be told apart:
        //   -P nebula.appLabel="Nebula Preview"
        manifestPlaceholders["appLabel"] =
            (project.findProperty("nebula.appLabel") as String?) ?: "Nebula VPN"
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // The debug keystore is the one every Android SDK install ships,
            // with a published password, so signing a release with it means
            // anyone can build an APK the OS will accept as an update to this
            // one. For a VPN client holding credentials and carrying all of a
            // device's traffic, that is the signature check doing nothing at
            // all -- hence a real key, which only the release machine has.
            //
            // Falls back to debug signing only when that key is absent and
            // NEBULA_ALLOW_DEBUG_SIGNED_RELEASE=1 (see above); such a build
            // installs and runs, but is not distributable.
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            // Beside Flutter's own rules: what native code finds by name.
            proguardFiles("proguard-rules.pro")
        }
    }

    // The Hysteria2 client (libhysteria.so) runs as an actual subprocess, as
    // badvpn's libtun2socks.so did before hev-socks5-tunnel replaced it
    // (ProcessBuilder against
    // a real file path under ApplicationInfo.nativeLibraryDir), not as a
    // JNI library loaded via System.loadLibrary -- but AGP's modern default
    // packaging mmaps native libraries directly out of the APK's zip instead
    // of extracting them to disk, so no such file ever exists at that path.
    // Confirmed live on a real device: connect() failed with "Cannot run
    // program .../lib/arm64/libtun2socks.so: No such file or directory".
    // Legacy packaging restores the old always-extract-to-disk behavior
    // these subprocess-spawning native libraries depend on.
    packaging {
        jniLibs {
            useLegacyPackaging = true

            // A build for one platform ships only that platform's native
            // libraries. `--target-platform` narrows Flutter's own engine but
            // not the plugins': the tunnel core, tun2socks and the Hysteria2
            // client came along for all three ABIs, so an arm64 build was 77MB
            // of which 44MB could never run on the phone installing it.
            //
            // Excluded here rather than with `ndk.abiFilters`, which the Flutter
            // plugin clears and refills, and rather than `--split-per-abi`,
            // which gives each ABI its own versionCode (1000 more per ABI).
            // Android refuses a lower code over a higher one, so installing a
            // split would rule out ever updating to the universal APK the
            // release page also offers.
            val abiForPlatform = mapOf(
                "android-arm" to "armeabi-v7a",
                "android-arm64" to "arm64-v8a",
                "android-x64" to "x86_64",
            )
            val targetPlatforms = (project.findProperty("target-platform") as String?)
                ?.split(",")
                ?.filter { it.isNotBlank() }
                .orEmpty()
            val onlyAbi = abiForPlatform[targetPlatforms.singleOrNull()]
            if (onlyAbi != null) {
                (abiForPlatform.values + listOf("x86", "armeabi"))
                    .filter { it != onlyAbi }
                    .forEach { abi -> excludes += "lib/$abi/**" }
            }
        }
    }
}

dependencies {
    // The official WireGuard Android embeddable tunnel library
    // (wireguard-go via JNI, behind a Kotlin Backend/Tunnel API) -- reuses
    // WireGuard's own real implementation rather than reimplementing the
    // protocol, matching how the Windows client shells out to the official
    // wireguard.exe rather than reimplementing it there either.
    implementation("com.wireguard.android:tunnel:1.0.20260102")

    // Saves or updates the password after a sign-in or password change
    // (PasswordSaver); the play-services part serves Android 13 and older.
    implementation("androidx.credentials:credentials:1.6.0")
    implementation("androidx.credentials:credentials-play-services-auth:1.6.0")

    // Plain JVM tests of the native checks (GuardedInputsTest; review Q-07).
    testImplementation("junit:junit:4.13.2")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

// The patched plugin is generated (third_party_src/vendor_plugin.py) and
// gitignored. A copy made from an older patch built fine and lacked whole
// features (review Q-06), so the build compares its stamp with the patch.
val pluginPatch = file("../../third_party_src/flutter_v2ray_client-3.4.1.patch")
val pluginStamp = file("../../third_party/flutter_v2ray_client/.patch-sha256")
tasks.named("preBuild") {
    doFirst {
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(String(pluginPatch.readBytes(), Charsets.UTF_8).replace("\r\n", "\n").toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        val stamped = if (pluginStamp.isFile) pluginStamp.readText().trim() else ""
        if (stamped != digest) {
            throw GradleException(
                "third_party/flutter_v2ray_client is not from the current patch: " +
                    "run `python third_party_src/vendor_plugin.py` in apps/mobile.",
            )
        }
    }
}

flutter {
    source = "../.."
}
