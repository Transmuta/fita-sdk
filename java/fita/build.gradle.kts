// sh.fita:fita, the main SDK: only the Java 11 standard library. The published POM has no dependency at all (CI
// checks it), and the test ones stay in Gradle.
plugins {
    `java-library`
    `java-test-fixtures`
    `maven-publish`
}

group = "sh.fita"
version = "0.1.0"
description = "The Fita SDK for the JVM: logs, errors, metrics, Analytics and Flags, without dependencies."
extra["moduleName"] = "sh.fita"

dependencies {
    testImplementation("org.junit.jupiter:junit-jupiter:5.14.5")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher:1.14.5")
}

// the SDK version, which goes in the User-Agent and in the envelope, comes from here and not from a repeated text
val versionFile = layout.buildDirectory.file("generated/version/sh/fita/fita-version.properties")
val writeVersion by tasks.registering {
    val v = project.version.toString()
    outputs.file(versionFile)
    doLast { versionFile.get().asFile.apply { parentFile.mkdirs(); writeText("version=$v\n") } }
}
sourceSets.main { resources.srcDir(writeVersion.map { layout.buildDirectory.dir("generated/version").get() }) }

tasks.test {
    // the process tests start a child JVM with the same JDK as the tests
    systemProperty("fita.testClasspath", sourceSets.test.get().runtimeClasspath.asPath)
    // and, with coverage on (-Pcoverage), it measures the child too
    plugins.withId("jacoco") { systemProperty("fita.testAgent", extensions.getByType<JacocoTaskExtension>().asJvmArg) }
}

// the test fixtures (the fake ingest) only serve the other packages' tests: they are not published
(components["java"] as AdhocComponentWithVariants).apply {
    withVariantsFromConfiguration(configurations["testFixturesApiElements"]) { skip() }
    withVariantsFromConfiguration(configurations["testFixturesRuntimeElements"]) { skip() }
}
