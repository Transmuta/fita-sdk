// sh.fita:fita-logback, the Logback appender that sends to Fita what the app writes through SLF4J. In the
// published POM, Logback comes with a version range (the minimum the appender asks for and the cap at version 2),
// and the app decides the version, like OpenTelemetry in fita-tracing. In here, the version is fixed: it compiles
// with the minimum, and the tests run with it or with the one in -PlogbackVersion, which CI uses for the newest.
plugins {
    `java-library`
    `maven-publish`
}

group = "sh.fita"
version = "0.1.0"
description = "The Logback appender of the Fita SDK for the JVM: what the app writes through SLF4J goes to Fita."
extra["moduleName"] = "sh.fita.logback"

// always compiles with the minimum of the range; the tests run with the one asked for (-PlogbackVersion)
val logbackMin = "1.5.18"
val logbackVersion: String = providers.gradleProperty("logbackVersion").getOrElse(logbackMin)
val logbackRange = "[$logbackMin,2.0.0)"

dependencies {
    api(project(":fita"))
    api("ch.qos.logback:logback-classic:$logbackMin")

    testImplementation(testFixtures(project(":fita")))
    testImplementation("org.junit.jupiter:junit-jupiter:5.14.5")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher:1.14.5")
    testImplementation("org.slf4j:jul-to-slf4j:2.0.17")
}

configurations.matching { it.name.startsWith("test") }.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group == "ch.qos.logback") useVersion(logbackVersion)
    }
}

extra["pomRanges"] = mapOf("ch.qos.logback" to logbackRange)
