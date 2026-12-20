// The analyzer and the coverage, for development only: they come in on request, so that no third-party code
// runs in the build that publishes. It serves the packages (build.gradle.kts) and the Gradle plugin, which is
// another build.

// Error Prone (-Panalysis) is a plugin of javac itself: it finds the defect at compile time, and each of its
// warnings is an error, like javac's. It reads inside the compiler, and so javac runs separately, with its
// packages open.
if (providers.gradleProperty("analysis").isPresent) {
    val javacOpen = listOf("api", "file", "main", "model", "parser", "processing", "tree", "util", "code", "comp")
    tasks.withType<JavaCompile>().matching { !it.name.contains("Test") }.configureEach {
        options.compilerArgs.addAll(
            listOf(
                "-XDcompilePolicy=simple",
                "--should-stop=ifError=FLOW",
                // it asks for java.time instead of Date, and java.time only exists on Android from API 26 on
                "-Xplugin:ErrorProne -Xep:JavaUtilDate:OFF",
            ),
        )
        options.isFork = true
        options.forkOptions.jvmArgs!!.addAll(javacOpen.map { "--add-opens=jdk.compiler/com.sun.tools.javac.$it=ALL-UNNAMED" })
    }
    configurations.matching { it.name == "annotationProcessor" }.configureEach {
        dependencies.add(project.dependencies.create("com.google.errorprone:error_prone_core:2.53.0"))
    }
}

// JaCoCo (-Pcoverage)
if (providers.gradleProperty("coverage").isPresent) {
    apply(plugin = "jacoco")
    extensions.configure<JacocoPluginExtension> { toolVersion = "0.8.16" }
}
