// sh.fita:fita-tracing, traces through the app's OpenTelemetry. In the published POM, OpenTelemetry comes with a
// version range (the minimum this package asks for and the cap at version 2), and the app decides the version:
// Gradle and Maven keep the one the app already declares. In here, the version is fixed (the minimum, or the one
// in -PotelVersion): a range would make Gradle ask the registry for the newest version on every build, getting
// around the quarantine and the dependency verification. The package does not use the main one's classes (it talks
// to it through the standard library, see Mailbox), and so the same jar serves as an extension of the
// OpenTelemetry javaagent.
plugins {
    `java-library`
    `maven-publish`
}

group = "sh.fita"
version = "0.1.0"
description = "Traces for the Fita SDK for the JVM, through the app's OpenTelemetry."
extra["moduleName"] = "sh.fita.tracing"

val otelVersion: String = providers.gradleProperty("otelVersion").get()
val otelRange = "[1.40.0,2.0.0)"

dependencies {
    api(project(":fita"))
    api("io.opentelemetry:opentelemetry-api:$otelVersion")
    api("io.opentelemetry:opentelemetry-sdk:$otelVersion")
    // AutoConfigurationCustomizerProvider: only exists for those who already use autoconfiguration or the javaagent
    compileOnly("io.opentelemetry:opentelemetry-sdk-extension-autoconfigure-spi:$otelVersion")

    testImplementation("org.junit.jupiter:junit-jupiter:5.14.5")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher:1.14.5")
    testImplementation("io.opentelemetry:opentelemetry-sdk-extension-autoconfigure:$otelVersion")
}

// the version asked for applies to all of OpenTelemetry in the tree (CI tests the minimum and the newest)
configurations.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group == "io.opentelemetry" && requested.version?.contains("alpha") == false) useVersion(otelVersion)
    }
}

extra["pomRanges"] = mapOf("io.opentelemetry" to otelRange)
