// The end-to-end test app (e2e/android.sh, at the root of the repository): a real app, installed on the
// emulator, that turns the SDK on the way a customer's app would and runs the scenario's steps through
// instrumentation (am instrument), only with the environment the test passes. It is not published.
plugins {
    id("com.android.application")
    // Fita's plugin, the one in gradle-plugin/: in release, the id of mapping.txt in the app and the upload of
    // the symbols
    id("sh.fita.android")
}

android {
    namespace = "sh.fita.scenario"
    compileSdk = 37
    defaultConfig {
        applicationId = "sh.fita.scenario"
        minSdk = 21
        targetSdk = 37
        versionCode = 1
        // in the symbols test, the version is the run's: it is the one the SDK sends by itself
        versionName = providers.gradleProperty("fitaRelease").getOrElse("0.1.0")
        // the PC's and the Mac's emulators
        ndk { abiFilters += listOf("x86_64", "arm64-v8a") }
    }
    ndkVersion = "27.1.12297006"
    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            // only for the emulator: the test app is not published
            signingConfig = signingConfigs.getByName("debug")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }
    // the contract also runs on real Android (Android's regex is ICU's, and not Java's)
    sourceSets["main"].java.directories.add("../fita-android/src/contract/java")
    // (the files only in debug: their sample keys would confuse the search for the secret key in the APK)
    sourceSets["debug"].assets.directories.add("../../contract")
    lint {
        abortOnError = false
        checkReleaseBuilds = false
    }
}

tasks.withType<JavaCompile>().configureEach {
    options.encoding = "UTF-8"
}

dependencies {
    implementation(project(":fita-android"))
    implementation(project(":fita-android-timber"))
    implementation(project(":fita-android-okhttp"))
    implementation(project(":fita-android-ndk"))
    implementation(project(":fita-android-androidx"))
    implementation(project(":fita-android-replay"))
    // the app's: fita-android-androidx brings in neither
    implementation("androidx.navigation:navigation-fragment:${providers.gradleProperty("navigationVersion").get()}")
}
