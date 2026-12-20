// sh.fita:fita-android-ndk, the crash of the app's native code (C, C++, Rust), in a separate package because it
// carries one .so per architecture. In the POM, only the main package. The C code does not use C++ or any
// library other than Android's libc.
plugins {
    id("com.android.library")
}

group = "sh.fita"
version = "0.1.0"
description = "Crashes in the app's native code, through the Fita SDK for Android."

android {
    namespace = "sh.fita.android.ndk"
    // a fixed version: without it, the Android Gradle Plugin asks for its own
    ndkVersion = "27.1.12297006"
    defaultConfig {
        consumerProguardFiles("consumer-rules.pro")
        ndk { abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64", "x86") }
    }
    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }
    sourceSets["test"].java.directories.add("../fita-android/src/fakes/java")
}

dependencies {
    api(project(":fita-android"))
}
