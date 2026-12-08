import org.gradle.api.GradleException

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
        applicationId = "si.insightflo.peers_bridge_mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = maxOf(flutter.minSdkVersion, 23)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        ndk {
            abiFilters += listOf("arm64-v8a", "x86_64")
        }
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

    packaging {
        jniLibs {
            useLegacyPackaging = false
            excludes += listOf("**/armeabi-v7a/**", "**/x86/**")
        }
    }

    testOptions {
        unitTests.isReturnDefaultValues = true
    }

    buildTypes {
        release {
            val requireReleaseSigning =
                System.getenv("REQUIRE_RELEASE_SIGNING")?.equals("true", ignoreCase = true) == true ||
                    project.findProperty("requireReleaseSigning")?.toString()?.equals("true", ignoreCase = true) == true
            val relSigning = signingConfigs.findByName("release")
            if (requireReleaseSigning && relSigning == null) {
                throw GradleException("Release signing keystore is required for Play Store / release builds")
            }
            signingConfig = relSigning ?: signingConfigs.getByName("debug")
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    implementation("com.google.android.play:app-update:2.1.0")
    implementation("com.microsoft.onnxruntime:onnxruntime-android:1.21.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
