// What applies to every project: Java 11 in the bytecode (--release 11), compiler warnings as errors, and the
// tests running on a chosen JDK (-PtestJavaHome=<JDK folder>, for CI to test the minimum and the current ones with
// the same Gradle).
subprojects {
    plugins.withType<JavaPlugin> {
        tasks.withType<JavaCompile>().configureEach {
            options.release = 11
            options.encoding = "UTF-8"
            options.compilerArgs.addAll(listOf("-Xlint:all,-options,-processing,-try", "-Werror"))
        }
        tasks.withType<Test>().configureEach {
            useJUnitPlatform()
            providers.gradleProperty("testJavaHome").orNull?.let { executable = "$it/bin/java" }
            // the contract is read from the file, and not from a copy
            systemProperty("fita.contract", rootProject.file("../contract").absolutePath)
            testLogging {
                events("failed")
                exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
            }
        }
        tasks.withType<Javadoc>().configureEach {
            (options as StandardJavadocDocletOptions).apply {
                encoding = "UTF-8"
                addStringOption("Xdoclint:all,-missing", "-quiet")
            }
        }
    }
}

// Each published package: the jar, the sources one and the javadoc one, with the license inside, and the module
// name its build.gradle.kts gives (extra["moduleName"]). In the POM, the usual data and, for the library that is
// the app's, the version range in place of the build's fixed version (extra["pomRanges"], group -> range) and the
// optional dependencies that only apply when the app has them (extra["pomOptional"], "group:artifact" -> range).
// The range applies in the POM; in here, the version is fixed: a range would make Gradle ask the registry for the
// newest version on every build, getting around the quarantine and the dependency verification.
subprojects {
    plugins.withType<MavenPublishPlugin> {
        // without Gradle's .module: it would carry the fixed version from here, and the user's Gradle would read it
        // instead of the POM, which has the range
        tasks.withType<GenerateModuleMetadata>().configureEach { enabled = false }
        extensions.configure<JavaPluginExtension> {
            withSourcesJar()
            withJavadocJar()
        }
        listOf("jar", "sourcesJar", "javadocJar").forEach { name ->
            tasks.named<Jar>(name) { from("LICENSE") { into("META-INF") } }
        }
        tasks.named<Jar>("jar") {
            manifest {
                attributes(
                    "Automatic-Module-Name" to project.extensions.extraProperties["moduleName"]!!,
                    "Implementation-Title" to project.name,
                    "Implementation-Version" to project.version,
                )
            }
        }
        extensions.configure<PublishingExtension> {
            publications.create<MavenPublication>("maven") {
                artifactId = project.name
                from(components["java"])
            }
            publications.withType<MavenPublication>().configureEach {
                pom {
                    name = project.name
                    description = project.provider { project.description }
                    url = "https://fita.sh/docs/sdk"
                    licenses {
                        license {
                            name = "MIT"
                            url = "https://opensource.org/licenses/MIT"
                        }
                    }
                    developers {
                        developer {
                            name = "Fita"
                            url = "https://fita.sh"
                        }
                    }
                    scm {
                        url = "https://github.com/Transmuta/fita-sdk"
                        connection = "scm:git:https://github.com/Transmuta/fita-sdk.git"
                    }
                }
                pom.withXml {
                    @Suppress("UNCHECKED_CAST")
                    val ranges = (project.extensions.extraProperties.properties["pomRanges"] as Map<String, String>?).orEmpty()
                    @Suppress("UNCHECKED_CAST")
                    val optional = (project.extensions.extraProperties.properties["pomOptional"] as Map<String, String>?).orEmpty()
                    val root = asNode()
                    val list = (root.get("dependencies") as groovy.util.NodeList).firstOrNull() as groovy.util.Node?
                        ?: root.appendNode("dependencies")
                    list.children().filterIsInstance<groovy.util.Node>().forEach { dep ->
                        val group = (dep.get("groupId") as groovy.util.NodeList).text()
                        val range = ranges[group]
                        val v = dep.get("version") as groovy.util.NodeList
                        if (range != null && v.isNotEmpty()) (v[0] as groovy.util.Node).setValue(range)
                    }
                    optional.forEach { (coordinates, range) ->
                        val (group, artifact) = coordinates.split(":")
                        val dep = list.appendNode("dependency")
                        dep.appendNode("groupId", group)
                        dep.appendNode("artifactId", artifact)
                        dep.appendNode("version", range)
                        dep.appendNode("scope", "compile")
                        dep.appendNode("optional", "true")
                    }
                    if (list.children().isEmpty()) root.remove(list)
                }
            }
        }
    }
}

// ----- development only: the analyzer and coverage, off in the build that publishes -----

// Error Prone (-Panalysis) is a plugin of javac itself: it finds the defect at compile time, and each of its
// warnings is an error, like javac's. It only comes in on request, so that no third-party code runs in the build
// that publishes. It reads the compiler's insides, and so javac runs separately, with its packages open.
val errorProne = "2.53.0"
val javacOpen = listOf("api", "file", "main", "model", "parser", "processing", "tree", "util", "code", "comp")

if (providers.gradleProperty("analysis").isPresent) {
    subprojects {
        plugins.withType<JavaPlugin> {
            tasks.named<JavaCompile>("compileJava") {
                options.compilerArgs.addAll(
                    listOf("-XDcompilePolicy=simple", "--should-stop=ifError=FLOW", "-Xplugin:ErrorProne"),
                )
                options.isFork = true
                options.forkOptions.jvmArgs!!.addAll(
                    javacOpen.map { "--add-opens=jdk.compiler/com.sun.tools.javac.$it=ALL-UNNAMED" },
                )
            }
            configurations.named("annotationProcessor") {
                dependencies.add(project.dependencies.create("com.google.errorprone:error_prone_core:$errorProne"))
            }
        }
    }
}

// JaCoCo (-Pcoverage) measures the lines the tests run, including those of ProcessTest's child apps
// (fita/build.gradle.kts passes them the agent). The starter is measured by spring-app, and so there is a single
// count, with everyone's tests. The floor is per package:
//
//   ./gradlew -Pcoverage coverage     # the report is in build/reports/jacoco/coverage/html
if (providers.gradleProperty("coverage").isPresent) {
    apply(plugin = "jacoco")
    val jacocoVersion = "0.8.16"
    extensions.configure<JacocoPluginExtension> { toolVersion = jacocoVersion }
    subprojects {
        apply(plugin = "jacoco")
        extensions.configure<JacocoPluginExtension> { toolVersion = jacocoVersion }
    }

    val published = listOf("fita", "fita-tracing", "fita-logback", "fita-log4j2", "fita-spring-boot-starter", "fita-ktor")
    val tested = published - "fita-spring-boot-starter" + "spring-app"
    val floors = mapOf(
        "sh.fita" to "0.96",
        "sh.fita.tracing" to "0.95",
        "sh.fita.logback" to "0.90",
        "sh.fita.log4j2" to "0.90",
        "sh.fita.spring" to "0.92",
        "sh.fita.ktor" to "0.95",
    )

    fun JacocoReportBase.measured() {
        dependsOn(tested.map { ":$it:test" })
        executionData.from(tested.map { project(it).layout.buildDirectory.file("jacoco/test.exec") })
        published.forEach { name ->
            classDirectories.from(project(name).layout.buildDirectory.dir("classes/java/main"), project(name).layout.buildDirectory.dir("classes/kotlin/main"))
            sourceDirectories.from(project(name).file("src/main/java"), project(name).file("src/main/kotlin"))
        }
    }

    tasks.register<JacocoReport>("coverage") {
        measured()
        reports {
            xml.required = true
            html.required = true
        }
        finalizedBy("coverageFloor")
    }
    tasks.register<JacocoCoverageVerification>("coverageFloor") {
        measured()
        violationRules {
            floors.forEach { (name, floor) ->
                rule {
                    element = "PACKAGE"
                    includes = listOf(name)
                    limit {
                        counter = "LINE"
                        minimum = floor.toBigDecimal()
                    }
                }
            }
        }
    }
}
