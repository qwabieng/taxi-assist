import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    id("dev.flutter.flutter-gradle-plugin")
}

val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "co.taxassist.driver"
    compileSdk = 36
    // Required by Android plugins (NDK versions are backward compatible).
    ndkVersion = "27.1.12297006"

    lint {
        // We still get runtime crash reporting via Sentry; this avoids flaky/OOM lint
        // failures in CI/release builds from transitive Android libraries.
        checkReleaseBuilds = false
        abortOnError = false
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "co.taxassist.driver"
        minSdk = 23
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    flavorDimensions += "env"
    productFlavors {
        create("staging") {
            dimension = "env"
            applicationIdSuffix = ".staging"
            versionNameSuffix = "-staging"
            resValue("string", "app_name", "Trip Driver (Staging)")
        }
        create("production") {
            dimension = "env"
            resValue("string", "app_name", "Trip Driver")
        }
    }

    signingConfigs {
        create("release") {
            if (keystorePropertiesFile.exists()) {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = rootProject.file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        debug {
            // Work around NDK toolchain host mismatches on some machines by skipping
            // symbol stripping for debug builds.
            ndk {
                debugSymbolLevel = "none"
            }
        }
        release {
            // Real release key when key.properties exists; otherwise debug signing,
            // which is only allowed for staging (production is refused below).
            signingConfig = if (keystorePropertiesFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

// Never ship a production build signed with the debug key.
gradle.taskGraph.whenReady {
    val wantsProduction = allTasks.any { it.name.contains("ProductionRelease") }
    if (wantsProduction && !keystorePropertiesFile.exists()) {
        throw GradleException("Production release needs android/key.properties (upload keystore). See docs/release/android-signing.md.")
    }
}

flutter {
    source = "../.."
}

dependencies {}
