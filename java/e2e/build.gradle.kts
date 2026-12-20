// The end-to-end test app (e2e/README.md at the root of the repository): a customer's Spring Boot app with
// Fita's starter, tracing and OpenTelemetry, run with the real java (e2e/java.sh). It is not published.
// Spring Boot is the minimum of the starter's range, and comes in without the BOM, which would change the
// OpenTelemetry version.
plugins {
    java
}

val otelVersion: String = providers.gradleProperty("otelVersion").get()

dependencies {
    implementation(project(":fita-spring-boot-starter"))
    implementation("org.springframework.boot:spring-boot-starter-web:3.5.0")
    implementation(project(":fita-tracing"))
    implementation("io.opentelemetry:opentelemetry-sdk:$otelVersion")
}

// Spring requires Java 17
tasks.withType<JavaCompile>().configureEach {
    options.release = 17
    options.compilerArgs.add("-Xlint:-classfile")
}

// the folder with the jars of the app and of the dependencies, for java -cp
val install by tasks.registering(Sync::class) {
    from(tasks.jar)
    from(configurations.runtimeClasspath)
    into(layout.buildDirectory.dir("app"))
}
