// The Android part of fita_sh: Fita's Android SDK (sh.fita:fita-android, without dependencies), turned on only
// for crashes in the Java part of the app and the ANR (FitaBridge). The rest (sending, queue, flags, redaction) is
// Dart.
group = "sh.fita.flutter"
version = "0.1.0"

// Until sh.fita:fita-android is out on Maven Central, it comes from the Maven repository that fita-sdk itself
// generates in the build folder (android/build/repo, with ./gradlew :fita-android:publishReleasePublicationToLocalRepository;
// e2e/flutter.sh does that). Only the sh.fita group comes from there. Outside the repository (the pub.dev package),
// the folder does not exist and only Maven Central applies.
val fitaAndroidRepo = file("../../../android/build/repo")
rootProject.allprojects {
    repositories {
        if (fitaAndroidRepo.isDirectory) {
            maven {
                url = uri(fitaAndroidRepo)
                content { includeGroup("sh.fita") }
            }
        }
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}

android {
    namespace = "sh.fita.flutter"
    compileSdk = 36
    defaultConfig {
        // the minimum of sh.fita:fita-android (the same as Sentry's); today's Flutter already asks for more
        minSdk = 21
        consumerProguardFiles("consumer-rules.pro")
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }
}

dependencies {
    implementation("sh.fita:fita-android:0.1.0")
}
