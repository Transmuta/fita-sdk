// A real Spring Boot app, for tests only (nothing here is published): the starter, Logback, Spring Security,
// Micrometer Tracing with OpenTelemetry and fita-tracing, against the fake ingest. Spring Boot comes from its own
// BOM, in the version of -PspringBootVersion: the minimum of the starter's range (3.5.0, the one in
// verification-metadata.xml) or the newest that is past the quarantine (CI).
plugins {
    java
}

val bootVersion: String = providers.gradleProperty("springBootVersion").getOrElse("3.5.0")
val boot4 = !bootVersion.startsWith("3.")

dependencies {
    testImplementation(platform("org.springframework.boot:spring-boot-dependencies:$bootVersion"))
    testImplementation(project(":fita-spring-boot-starter"))
    testImplementation(project(":fita-tracing"))
    testImplementation(testFixtures(project(":fita")))
    testImplementation("org.springframework.boot:spring-boot-starter-web")
    testImplementation("org.springframework.boot:spring-boot-starter-webflux")
    testImplementation("org.springframework.boot:spring-boot-starter-security")
    testImplementation("io.micrometer:context-propagation")
    if (boot4) {
        testImplementation("org.springframework.boot:spring-boot-starter-opentelemetry")
        // the builders of the HTTP clients, which 3.5 brings with the web starters
        testImplementation("org.springframework.boot:spring-boot-starter-restclient")
        testImplementation("org.springframework.boot:spring-boot-starter-webclient")
    } else {
        testImplementation("org.springframework.boot:spring-boot-starter-actuator")
        testImplementation("io.micrometer:micrometer-tracing-bridge-otel")
    }
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

// the OpenTelemetry is Spring Boot's (the BOM), and not the minimum fita-tracing compiles with
tasks.withType<JavaCompile>().configureEach {
    options.release = 17
    options.compilerArgs.add("-Xlint:-classfile")
}

tasks.test {
    // the SDK is one per JVM, and each class starts an app
    forkEvery = 1
    // the machine's environment does not get in: only what the test says
    environment.keys.filter { it.startsWith("FITA_") || it.startsWith("OTEL_") }.forEach { environment.remove(it) }
}
