// sh.fita:fita-ktor, Fita's plugin for Ktor (install(Fita)): the route's error only once, the logged-in user and
// the variant of the flags in the whole call (through coroutines), and the call's trace with fita-tracing. Ktor
// is the app's: in the POM, ktor-server-core comes with a range (from 3.3, the first one made with Kotlin 2.2, up
// to the cap at version 4); ktor-server-auth and OpenTelemetry come as optional. In here, it compiles with the
// minimum, for Kotlin 2.2 (the 2.5 compiler no longer generates for 2.0 and 2.1), and the tests run with the
// minimum or with the one in -PktorVersion (the newest, in CI).
import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.dsl.KotlinVersion

plugins {
    kotlin("jvm") version "2.5.0"
    `java-library`
    `maven-publish`
}

group = "sh.fita"
version = "0.1.0"
description = "Fita's plugin for Ktor: the Fita SDK for the JVM in every call."
extra["moduleName"] = "sh.fita.ktor"

val ktorMin = "3.3.0"
val ktorVersion: String = providers.gradleProperty("ktorVersion").getOrElse(ktorMin)
val otelVersion: String = providers.gradleProperty("otelVersion").get()

kotlin {
    explicitApi()
    compilerOptions {
        jvmTarget = JvmTarget.JVM_11
        apiVersion = KotlinVersion.KOTLIN_2_2
        languageVersion = KotlinVersion.KOTLIN_2_2
        allWarningsAsErrors = true
        freeCompilerArgs.addAll("-Xjdk-release=11", "-Xsuppress-version-warnings")
    }
}

dependencies {
    api(project(":fita"))
    api("io.ktor:ktor-server-core-jvm:$ktorMin")
    compileOnly("io.ktor:ktor-server-auth-jvm:$ktorMin")
    compileOnly("io.opentelemetry:opentelemetry-api:$otelVersion")

    testImplementation(testFixtures(project(":fita")))
    testImplementation(project(":fita-tracing"))
    testImplementation("io.ktor:ktor-server-test-host-jvm:$ktorVersion")
    testImplementation("io.ktor:ktor-server-auth-jvm:$ktorVersion")
    testImplementation("io.ktor:ktor-server-status-pages-jvm:$ktorVersion")
    testImplementation("org.junit.jupiter:junit-jupiter:5.14.5")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher:1.14.5")
}

configurations.matching { it.name.startsWith("test") }.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group == "io.ktor") useVersion(ktorVersion)
        if (requested.group == "io.opentelemetry" && requested.version?.contains("alpha") == false) useVersion(otelVersion)
    }
}

tasks.test {
    // the SDK is one per JVM
    forkEvery = 1
}

extra["pomRanges"] = mapOf("io.ktor" to "[3.3.0,4.0.0)")
extra["pomOptional"] = mapOf(
    "io.ktor:ktor-server-auth-jvm" to "[3.3.0,4.0.0)",
    "io.opentelemetry:opentelemetry-api" to "[1.40.0,2.0.0)",
    "sh.fita:fita-tracing" to "0.1.0",
)
