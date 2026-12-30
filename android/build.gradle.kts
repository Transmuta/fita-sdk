import com.android.build.api.dsl.LibraryExtension

// What holds for every package; each one's build.gradle.kts only says what is its own.
//
// The Android Gradle Plugin is a build tool: it goes in no package. Its version is fixed and has passed the
// 7-day quarantine (scripts/quarantine.sh checks everything the build downloads).
plugins {
    id("com.android.library") version "9.5.3" apply false
    id("com.android.application") version "9.5.3" apply false
}

subprojects {
    plugins.withId("com.android.library") {
        apply(plugin = "maven-publish")
        apply(from = rootProject.file("gradle/quality.gradle.kts"))

        extensions.configure<LibraryExtension> {
            compileSdk = 37
            defaultConfig {
                // the same minimum as Sentry's SDK: an app that already uses Sentry does not need to raise its own
                minSdk = 21
                // AGP 9 writes in the AAR that the app must compile against the same API (37), and an app with
                // compileSdk 36 (Flutter's default today) did not build: the SDK uses nothing past API 21 (lint
                // checks it), so the app compiles against whichever it wants
                aarMetadata { minCompileSdk = 21 }
            }
            compileOptions {
                sourceCompatibility = JavaVersion.VERSION_11
                targetCompatibility = JavaVersion.VERSION_11
            }
            // the android.jar of the JVM tests only has the shell: instead of throwing, each method does nothing
            testOptions { unitTests.isReturnDefaultValues = true }
            lint {
                // a call that does not exist on minSdk takes down the app using it: it is an error, and not a warning
                error += listOf("NewApi", "InlinedApi")
                warningsAsErrors = true
                abortOnError = true
                // the version of the dependencies is decided by the quarantine and by the POM's range, and not by lint
                disable += listOf("NewerVersionAvailable", "GradleDependency", "AndroidGradlePluginVersion")
            }
            publishing {
                singleVariant("release") {
                    withSourcesJar()
                    withJavadocJar()
                }
            }
        }

        tasks.withType<JavaCompile>().configureEach {
            options.encoding = "UTF-8"
            options.compilerArgs.addAll(listOf("-Xlint:all,-options,-processing,-try,-classfile", "-Werror"))
        }
        tasks.withType<Test>().configureEach {
            useJUnitPlatform()
            // A thread of the SDK may still write to the folder of the test that ended, and deleting it at that
            // moment made the test fail: the folders stay in the build, and each run starts without the
            // previous one's
            systemProperty("junit.jupiter.tempdir.cleanup.mode.default", "NEVER")
            systemProperty("java.io.tmpdir", temporaryDir.absolutePath)
            doFirst { temporaryDir.listFiles()?.forEach { it.deleteRecursively() } }
            // the contract is read from the contract/ folder, and not from a copy
            systemProperty("fita.contract", rootProject.file("../contract").absolutePath)
            testLogging {
                events("failed")
                exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
            }
        }
        dependencies {
            "testImplementation"("org.junit.jupiter:junit-jupiter:5.14.5")
            "testRuntimeOnly"("org.junit.platform:junit-platform-launcher:1.14.5")
        }

        // the MIT license goes inside each package: at the root of the AAR (outside classes.jar, so as not to
        // clash with the META-INF/LICENSE of other libraries in the user's APK) and in the META-INF of the
        // source and documentation jars
        tasks.withType<Zip>().configureEach {
            val license = file("LICENSE")
            if (Regex("bundle.*Aar").matches(name)) from(license)
            else if (Regex("(source|javaDoc)ReleaseJar").matches(name)) from(license) { into("META-INF") }
        }

        // Each package's POM: the usual data and, for a library that belongs to the app, the version range in
        // place of the build's fixed version (extra["pomRange"], group to range). One the app may not have goes as
        // optional (extra["pomOptional"], group:artifact to range).
        afterEvaluate {
            val range = extra.properties["pomRange"] as Pair<*, *>?
            val optional = extra.properties["pomOptional"] as Map<*, *>?
            // without Gradle's .module: it would carry the fixed version from here, and the user's Gradle would
            // read it instead of the POM, which has the range
            if (range != null || optional != null) tasks.withType<GenerateModuleMetadata>().configureEach { enabled = false }
            extensions.configure<PublishingExtension> {
                publications.create<MavenPublication>("release") {
                    artifactId = project.name
                    from(components["release"])
                    pom {
                        name = project.name
                        description = project.description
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
                        if (range != null) withXml { putRange(asNode(), range) }
                        if (optional != null) withXml { putOptional(asNode(), optional) }
                    }
                }
            }
        }
    }
}

fun putRange(pom: groovy.util.Node, range: Pair<*, *>) {
    fun groovy.util.Node.all(name: String) = (get(name) as groovy.util.NodeList).map { it as groovy.util.Node }
    pom.all("dependencies").flatMap { it.all("dependency") }
        .filter { it.all("groupId").single().text() == range.first }
        .forEach { it.all("version").single().setValue(range.second) }
}

fun putOptional(pom: groovy.util.Node, optional: Map<*, *>) {
    val dependencies = (pom.get("dependencies") as groovy.util.NodeList).first() as groovy.util.Node
    optional.forEach { (library, range) ->
        val (group, artifact) = library.toString().split(":")
        dependencies.appendNode("dependency").apply {
            appendNode("groupId", group)
            appendNode("artifactId", artifact)
            appendNode("version", range)
            appendNode("scope", "compile")
            appendNode("optional", "true")
        }
    }
}

// The coverage of the JVM tests (-Pcoverage), measured together, with a floor per package:
//
//   ./gradlew -Pcoverage coverage     # the report is in build/reports/jacoco/coverage/html
//
// The Gradle plugin is another build, and has its own measure (gradle-plugin/build.gradle.kts).
if (providers.gradleProperty("coverage").isPresent) {
    apply(from = "gradle/quality.gradle.kts")
    val floors = mapOf(
        "sh.fita.android" to "0.97",
        "sh.fita.android.androidx" to "0.91",
        "sh.fita.android.ndk" to "0.92",
        "sh.fita.android.okhttp" to "0.94",
        "sh.fita.android.timber" to "0.93",
    )
    val packages = listOf("fita-android", "fita-android-androidx", "fita-android-ndk", "fita-android-okhttp", "fita-android-replay", "fita-android-timber")
        .filter { findProject(":$it") != null } // -ndk is left out without the NDK

    fun JacocoReportBase.measured() {
        dependsOn(packages.map { ":$it:testDebugUnitTest" })
        executionData.from(packages.map { project(it).layout.buildDirectory.file("jacoco/testDebugUnitTest.exec") })
        packages.forEach { name ->
            classDirectories.from(project(name).layout.buildDirectory.dir("intermediates/javac/debug/compileDebugJavaWithJavac/classes"))
            sourceDirectories.from(project(name).file("src/main/java"))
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
            // What decides what is recorded, and what a block tells, runs here. The rest of the package only exists with a
            // real screen, and is tested on the emulator (e2e/android.sh replay).
            rule {
                element = "CLASS"
                includes = listOf("Area", "Block", "Events", "Inbox", "Keypads", "Lines", "Pace", "Palette", "Recorder", "Scene", "Wanted")
                    .map { "sh.fita.android.replay.$it" }
                limit {
                    counter = "LINE"
                    minimum = "0.95".toBigDecimal()
                }
            }
        }
    }
}
