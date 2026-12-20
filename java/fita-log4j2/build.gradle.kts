// sh.fita:fita-log4j2, the Log4j2 appender that sends to Fita what the app writes through Log4j2 (and through
// SLF4J with log4j-slf4j2-impl). In the published POM, Log4j2 comes with a version range (the minimum the
// appender asks for and the cap at version 3), and the app decides the version. In here, the version is fixed: it
// compiles with the minimum, and the tests run with it or with the one in -Plog4j2Version (the newest, in CI).
plugins {
    `java-library`
    `maven-publish`
}

group = "sh.fita"
version = "0.1.0"
description = "The Log4j2 appender of the Fita SDK for the JVM: what the app writes through Log4j2 goes to Fita."
extra["moduleName"] = "sh.fita.log4j2"

// always compiles with the minimum of the range; the tests run with the one asked for (-Plog4j2Version)
val log4j2Min = "2.24.3"
val log4j2Version: String = providers.gradleProperty("log4j2Version").getOrElse(log4j2Min)
val log4j2Range = "[$log4j2Min,3.0.0)"

dependencies {
    api(project(":fita"))
    api("org.apache.logging.log4j:log4j-core:$log4j2Min")
    // Log4j2's processor generates the plugin index (the <Fita/> of log4j2.xml)
    annotationProcessor("org.apache.logging.log4j:log4j-core:$log4j2Min")

    testImplementation(testFixtures(project(":fita")))
    testImplementation("org.junit.jupiter:junit-jupiter:5.14.5")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher:1.14.5")
}

configurations.matching { it.name.startsWith("test") }.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group == "org.apache.logging.log4j" && requested.name.startsWith("log4j-")) useVersion(log4j2Version)
    }
}

// Log4j2 annotates its classes with annotations from tools that do not come along (bnd, SpotBugs), and javac
// would warn about each one
tasks.withType<JavaCompile>().configureEach { options.compilerArgs.add("-Xlint:-classfile") }

extra["pomRanges"] = mapOf("org.apache.logging.log4j" to log4j2Range)
