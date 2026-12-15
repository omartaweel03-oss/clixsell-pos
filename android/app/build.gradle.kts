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

    buildTypes {
        debug {
            // Developer builds (flutter run): the demo network rules, like the DEMO build.
            manifestPlaceholders["clixsellNetworkConfig"] = "network_security_config_demo"
        }
        release {
            // TEST SIGNING ONLY: the Android debug key (no production key exists in this project;
            // not for the Play Store or any commercial distribution).
            signingConfig = signingConfigs.getByName("debug")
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
