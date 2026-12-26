// sh.fita:fita-spring-boot-starter, Fita in Spring Boot without code: it turns the SDK on through
// application.properties, puts the appender in the app's Logback or Log4j2, runs each request as the Spring
// Security user, sends only once the error that becomes a 500, carries the user to @Async and puts the trace
// processor in Spring's SdkTracerProvider when fita-tracing is in the app.
//
// Spring Boot is the app's: in the POM, spring-boot-autoconfigure comes with a range (from 3.5, which is still
// within Fita's support period in December 2026, up to the cap at version 5), and the rest (Spring MVC, WebFlux,
// Spring Security, Reactor, fita-tracing) comes as optional, only to state the range: each part only turns on when
// the app has the library. Logback and Log4j2 are taken out of Fita's appenders (exclusion), so as not to bring
// in a log the app does not use. In here, it compiles with the minimum; the test app (spring-app) runs with the
// minimum and the newest.
plugins {
    `java-library`
    `maven-publish`
}

group = "sh.fita"
version = "0.1.0"
description = "Fita in Spring Boot: autoconfiguration for the Fita SDK for the JVM."
extra["moduleName"] = "sh.fita.spring"

val bootMin = "3.5.0"
val springMin = "6.2.7"
val securityMin = "6.5.0"

dependencies {
    api(project(":fita"))
    api(project(":fita-logback")) { exclude(group = "ch.qos.logback") }
    api(project(":fita-log4j2")) { exclude(group = "org.apache.logging.log4j") }
    api("org.springframework.boot:spring-boot-autoconfigure:$bootMin")

    compileOnly(project(":fita-tracing"))
    compileOnly("ch.qos.logback:logback-classic:1.5.18")
    compileOnly("org.apache.logging.log4j:log4j-core:2.24.3")
    compileOnly("org.springframework:spring-webmvc:$springMin")
    compileOnly("org.springframework:spring-webflux:$springMin")
    compileOnly("jakarta.servlet:jakarta.servlet-api:6.0.0")
    compileOnly("org.springframework.security:spring-security-core:$securityMin")
    compileOnly("io.micrometer:context-propagation:1.1.3")
    compileOnly("io.micrometer:micrometer-observation:1.14.7")
    compileOnly("io.projectreactor:reactor-core:3.7.6")
}

// Spring requires Java 17
tasks.withType<JavaCompile>().configureEach {
    options.release = 17
    // Spring annotates its classes with JSR-305, which does not come along, and javac would warn about each one
    options.compilerArgs.add("-Xlint:-classfile")
}

extra["pomRanges"] = mapOf("org.springframework.boot" to "[3.5.0,5.0.0)")
extra["pomOptional"] = mapOf(
    "sh.fita:fita-tracing" to "0.1.0",
    "org.springframework:spring-webmvc" to "[6.2.0,8.0.0)",
    "org.springframework:spring-webflux" to "[6.2.0,8.0.0)",
    "org.springframework.security:spring-security-core" to "[6.5.0,8.0.0)",
    "io.micrometer:context-propagation" to "[1.1.0,2.0.0)",
)
