plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "si.insightflo.peers_bridge_mobile"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "si.insightflo.peers_bridge_mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = maxOf(flutter.minSdkVersion, 23)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        val ksPath = System.getenv("ANDROID_KEYSTORE_PATH")?.trim().orEmpty()
        val ksPass = System.getenv("ANDROID_KEYSTORE_PASSWORD")?.trim().orEmpty()
        val keyAliasEnv = System.getenv("ANDROID_KEY_ALIAS")?.trim().orEmpty()
        val keyPass = System.getenv("ANDROID_KEY_PASSWORD")?.trim().orEmpty()
        if (ksPath.isNotEmpty() && file(ksPath).exists() && ksPass.isNotEmpty() && keyAliasEnv.isNotEmpty()) {
            create("release") {
                storeFile = file(ksPath)
                storePassword = ksPass
                keyAlias = keyAliasEnv
                keyPassword = if (keyPass.isNotEmpty()) keyPass else ksPass
            }
        }
    }

    buildTypes {
        release {
            val relSigning = signingConfigs.findByName("release")
            signingConfig = relSigning ?: signingConfigs.getByName("debug")
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
