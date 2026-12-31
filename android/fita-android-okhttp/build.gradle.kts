// sh.fita:fita-android-okhttp, the traceparent in OkHttp calls to the hosts the app names, and those calls in the
// device's traces (FitaInterceptor). In the published POM, OkHttp comes in with a version range (the
// minimum this package asks for and the cap at version 6), and the app decides the version. In here, the
// version is fixed (the minimum, or the one from -PokhttpVersion): a range would make Gradle look up the newest
// version in the registry on every build, getting around the quarantine and the dependency verification.
plugins {
    id("com.android.library")
}

group = "sh.fita"
version = "0.2.0"
description = "The app's OkHttp calls in the traces, through the Fita SDK for Android."
extra["pomRange"] = "com.squareup.okhttp3" to "[4.9.0,6.0.0)"

val okhttpVersion: String = providers.gradleProperty("okhttpVersion").get()

android {
    namespace = "sh.fita.android.okhttp"
    sourceSets["test"].java.directories.addAll(listOf("../fita-android/src/server/java", "../fita-android/src/fakes/java"))
}

dependencies {
    implementation(project(":fita-android"))
    api("com.squareup.okhttp3:okhttp:$okhttpVersion")
}

configurations.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group == "com.squareup.okhttp3") useVersion(okhttpVersion)
    }
}
