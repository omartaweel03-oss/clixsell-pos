plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// DEMO / TEST build (graduation demo on an isolated private network): `-PclixsellDemo=true`
// (flutter build apk --android-project-arg=clixsellDemo=true --dart-define=CLIXSELL_DEMO=true).
// It gets its own application id (.demo), the label "ClixSell DEMO" and a network security config
// that allows plain HTTP. Without it the APK is HTTPS only.
val clixsellDemo = (project.findProperty("clixsellDemo") as String?) == "true"

// Persistent TEST/DEMO signing (optional). When all four variables are set, DEMO release builds are signed with
// the owner's persistent TEST keystore, so a newer DEMO APK installs OVER an older one (Android requires the same
// signing certificate). The keystore and passwords come from the environment only (GitHub Actions secrets or the
// owner's own shell); nothing is stored in the repository and nothing is printed. Without them, the Android debug
// key of the build machine is used (TEST SIGNING ONLY; it changes per CI runner, so no in-place updates).
// The production-configuration (non-DEMO) build is never signed with the TEST key.
val testKeystorePath: String? = System.getenv("CLIXSELL_ANDROID_TEST_KEYSTORE")?.takeIf { it.isNotBlank() }
val testKeystorePassword: String? = System.getenv("CLIXSELL_ANDROID_TEST_KEYSTORE_PASSWORD")?.takeIf { it.isNotEmpty() }
val testKeyAlias: String? = System.getenv("CLIXSELL_ANDROID_TEST_KEY_ALIAS")?.takeIf { it.isNotBlank() }
val testKeyPassword: String? = System.getenv("CLIXSELL_ANDROID_TEST_KEY_PASSWORD")?.takeIf { it.isNotEmpty() }
val useTestKeystore = clixsellDemo && testKeystorePath != null && testKeystorePassword != null &&
    testKeyAlias != null && testKeyPassword != null
if (clixsellDemo && testKeystorePath != null && !useTestKeystore) {
    throw GradleException("CLIXSELL_ANDROID_TEST_KEYSTORE is set but its password/alias variables are incomplete")
}
if (useTestKeystore && !file(testKeystorePath!!).isFile) {
    throw GradleException("CLIXSELL_ANDROID_TEST_KEYSTORE does not point to a keystore file")
}

android {
    namespace = "com.clixsell.clixsell_pos"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.clixsell.clixsell_pos"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // Android 7.0 (API 24): Flutter 3.47's minimum. mobile_scanner 7.5 (Google ML Kit
        // barcode-scanning 17.3, CameraX) needs API 23 or newer, so 24 covers both.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        manifestPlaceholders["clixsellAppLabel"] = if (clixsellDemo) "ClixSell DEMO" else "ClixSell"
        manifestPlaceholders["clixsellNetworkConfig"] =
            if (clixsellDemo) "network_security_config_demo" else "network_security_config"
        if (clixsellDemo) {
            applicationIdSuffix = ".demo"
            versionNameSuffix = "-demo"
        }
    }

    signingConfigs {
        if (useTestKeystore) {
            create("clixsellTest") {
                storeFile = file(testKeystorePath!!)
                storePassword = testKeystorePassword
                keyAlias = testKeyAlias
                keyPassword = testKeyPassword
            }
        }
    }

    buildTypes {
        debug {
            // Developer builds (flutter run): the demo network rules, like the DEMO build.
            manifestPlaceholders["clixsellNetworkConfig"] = "network_security_config_demo"
        }
        release {
            // TEST SIGNING ONLY (no production key exists in this project; not for the Play Store or any
            // commercial distribution): the persistent TEST keystore for DEMO builds when configured, otherwise
            // the Android debug key.
            signingConfig = signingConfigs.getByName(if (useTestKeystore) "clixsellTest" else "debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
