// The Gradle plugin (sh.fita.android): a separate build, included by the one above (settings.gradle.kts), so
// that the end-to-end test app applies the plugin from here as a customer's app would apply the published one.
rootProject.name = "fita-android-gradle-plugin"

dependencyResolutionManagement {
    // the same repositories as the build above, which is also the one that verifies the dependencies
    // (gradle/verification-metadata.xml)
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
