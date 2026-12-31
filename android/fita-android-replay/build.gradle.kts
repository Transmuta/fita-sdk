// sh.fita:fita-android-replay, the session recording (FitaReplay.install). It needs only the main package: RecyclerView
// and Compose are the app's, and this package only compiles against them, to read what they show in an app that has them.
// They go in no POM. Each library comes alone, without what it depends on, for the build to download little.
plugins {
    id("com.android.library")
}

group = "sh.fita"
version = "0.2.0"
description = "The session recording of an app, with the screens already covered on the device, through the Fita SDK for Android."

android {
    namespace = "sh.fita.android.replay"
    defaultConfig { consumerProguardFiles("consumer-rules.pro") }
    // the checks that come inside the libraries are for who uses them, and written for another lint
    lint { disable += "ObsoleteLintCustomCheck" }
    sourceSets["test"].java.directories.add("../fita-android/src/fakes/java")
}

val composeVersion: String = providers.gradleProperty("composeVersion").get()

dependencies {
    api(project(":fita-android"))
    listOf(
        "androidx.recyclerview:recyclerview:1.3.1",
        "androidx.core:core:1.3.2",
        "androidx.compose.ui:ui-android:$composeVersion",
        "androidx.compose.ui:ui-text-android:$composeVersion",
        "androidx.compose.ui:ui-geometry-android:$composeVersion",
        "androidx.compose.ui:ui-unit-android:$composeVersion",
        "org.jetbrains.kotlin:kotlin-stdlib:2.4.21",
    ).forEach { compileOnly(it) { isTransitive = false } }
}
