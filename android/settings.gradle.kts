// The Fita SDK for Android: the main package (sh.fita:fita-android), with no dependencies, the integrations
// with the app's libraries, each in its own artifact (sh.fita:fita-android-timber,
// sh.fita:fita-android-okhttp and sh.fita:fita-android-androidx), the session recording (sh.fita:fita-android-replay), and the native crash (sh.fita:fita-android-ndk). e2e is the end-to-end test
// app, which is not published. The Gradle plugin is a separate build (gradle-plugin/), included here.
pluginManagement {
    // Fita's Gradle plugin (sh.fita.android), which the end-to-end test app applies
    includeBuild("gradle-plugin")
    repositories {
        // the Android Gradle Plugin only exists in Google's Maven: only its groups come from there
        google {
            content {
                includeGroupByRegex("com\\.android(\\..*)?")
                includeGroupByRegex("com\\.google\\.testing\\.platform")
                includeGroupByRegex("androidx\\..*")
            }
        }
        mavenCentral()
        gradlePluginPortal {
            content { includeGroup("com.android.library"); includeGroup("com.android.application") }
        }
    }
}

rootProject.name = "fita-android"

include("fita-android", "fita-android-timber", "fita-android-okhttp", "fita-android-androidx", "fita-android-replay")

// The native crash and the end-to-end test app have C code. Without the NDK on this machine (the build of the
// Flutter SDK and of the React Native one, which only use fita-android), they are left out, instead of stopping
// the build.
val ndk = "27.1.12297006"
val androidSdk: String? = file("local.properties").takeIf { it.isFile }
    ?.let { f -> java.util.Properties().apply { f.inputStream().use(::load) }.getProperty("sdk.dir") }
    ?: System.getenv("ANDROID_HOME") ?: System.getenv("ANDROID_SDK_ROOT")
if (androidSdk != null && file("$androidSdk/ndk/$ndk/source.properties").isFile) include("fita-android-ndk", "e2e")
else println("without the NDK $ndk: the fita-android-ndk and e2e modules are left out (sdkmanager \"ndk;$ndk\" \"cmake;3.22.1\").")

dependencyResolutionManagement {
    // only Maven Central and Google's (for the build tools), and no project declares another
    repositoriesMode = RepositoriesMode.FAIL_ON_PROJECT_REPOS
    repositories {
        google {
            content {
                includeGroupByRegex("com\\.android(\\..*)?")
                includeGroupByRegex("com\\.google\\.testing\\.platform")
                includeGroupByRegex("androidx\\..*")
            }
        }
        mavenCentral()
    }
}
