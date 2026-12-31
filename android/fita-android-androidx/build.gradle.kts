// sh.fita:fita-android-androidx, the Fragments and the routes of Navigation (Compose's too) as screens
// (FitaScreens). AndroidX is the app's, and an app may have only one of the two: in the published POM, Fragment and
// Navigation come in as optional, with a version range (the minimum this package asks for and the cap at the next
// major version). Gradle reads that as a constraint: it holds the version the app chose, and brings in nothing the
// app does not have. In here, the versions are fixed (the minimum, or the ones from -PfragmentVersion and
// -PnavigationVersion), like those of the other integrations.
plugins {
    id("com.android.library")
}

group = "sh.fita"
version = "0.2.0"
description = "The app's Fragments and Navigation routes as screens, through the Fita SDK for Android."
extra["pomOptional"] = mapOf("androidx.fragment:fragment" to "[1.3.6,2.0.0)", "androidx.navigation:navigation-runtime" to "[2.4.0,3.0.0)")

val fragmentVersion: String = providers.gradleProperty("fragmentVersion").get()
val navigationVersion: String = providers.gradleProperty("navigationVersion").get()

android {
    namespace = "sh.fita.android.androidx"
    defaultConfig { consumerProguardFiles("consumer-rules.pro") }
    // lint would stop at the checks that come inside the oldest AndroidX of the range, written for an older lint
    lint { disable += "ObsoleteLintCustomCheck" }
    sourceSets["test"].java.directories.add("../fita-android/src/fakes/java")
}

dependencies {
    api(project(":fita-android"))
    for (library in listOf("androidx.fragment:fragment:$fragmentVersion", "androidx.navigation:navigation-runtime:$navigationVersion")) {
        compileOnly(library)
        testImplementation(library)
    }
}

configurations.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group == "androidx.fragment") useVersion(fragmentVersion)
        if (requested.group == "androidx.navigation") useVersion(navigationVersion)
    }
}
