// sh.fita:fita-android-timber, the app's Timber going to Fita (Timber.plant(FitaTree())). In the published POM,
// Timber comes in with a version range (the minimum this package asks for and the cap at version 6), and the
// app decides the version. In here, the version is fixed (the minimum, or the one from -PtimberVersion): a
// range would make Gradle look up the newest version in the registry on every build, getting around the
// quarantine and the dependency verification.
plugins {
    id("com.android.library")
}

group = "sh.fita"
version = "0.1.0"
description = "The app's Timber going to Fita, through the Fita SDK for Android."
extra["pomRange"] = "com.jakewharton.timber" to "[4.7.1,6.0.0)"

val timberVersion: String = providers.gradleProperty("timberVersion").get()

android {
    namespace = "sh.fita.android.timber"
    sourceSets["test"].java.directories.add("../fita-android/src/fakes/java")
}

dependencies {
    api(project(":fita-android"))
    api("com.jakewharton.timber:timber:$timberVersion")
}

configurations.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group == "com.jakewharton.timber") useVersion(timberVersion)
    }
}
