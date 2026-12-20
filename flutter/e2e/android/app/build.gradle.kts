plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "sh.fita.scenario.flutter"
    compileSdk = 36
    // the NDK that already comes with the test's Android SDK (Flutter only uses it to strip the symbols from the .so)
    ndkVersion = "27.1.12297006"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // a different id from the app of the Android SDK's test (sh.fita.scenario): both fit on the same emulator
        applicationId = "sh.fita.scenario.flutter"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // the real release (Dart compiled AOT, as in the store), signed with the debug key. It is not
            // debuggable (Flutter swaps the engine for the debug one, and compiled Dart does not start): the app
            // itself says what is in its folder, and the test reads it through Logcat
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

flutter {
    source = "../.."
}
