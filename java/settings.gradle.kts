// The Fita SDK for the JVM (Java and Kotlin): the main package (sh.fita:fita), without dependencies; the
// tracing one (sh.fita:fita-tracing), through the app's OpenTelemetry; and the integrations, each with the
// app's library (fita-logback, fita-log4j2, fita-spring-boot-starter, fita-ktor). spring-app (the Spring Boot
// app of the tests) and e2e (the end-to-end test app) are not published.
pluginManagement {
    // the Kotlin plugin (only fita-ktor) comes from Maven Central too
    repositories {
        mavenCentral()
    }
}

rootProject.name = "fita-java"

include(
    "fita", "fita-tracing", "fita-logback", "fita-log4j2", "fita-spring-boot-starter", "fita-ktor",
    "spring-app", "e2e",
)

dependencyResolutionManagement {
    // only Maven Central, and no project declares another repository
    repositoriesMode = RepositoriesMode.FAIL_ON_PROJECT_REPOS
    repositories {
        mavenCentral()
    }
}
