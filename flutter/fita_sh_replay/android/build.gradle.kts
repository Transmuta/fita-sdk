// The Android part of fita_sh_replay: it draws flat blocks and makes a WebP of them, without any dependency. What is on
// the screen is read in Dart.
group = "sh.fita.flutter.replay"
version = "0.2.0"

plugins {
    id("com.android.library")
}

android {
    namespace = "sh.fita.flutter.replay"
    compileSdk = 36
    defaultConfig {
        // the same as fita_sh's
        minSdk = 21
        consumerProguardFiles("consumer-rules.pro")
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }
}
