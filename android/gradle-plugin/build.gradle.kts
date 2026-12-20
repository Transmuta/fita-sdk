// sh.fita:fita-android-gradle-plugin, the Gradle plugin (id sh.fita.android): for each variant with R8, it puts
// the id of mapping.txt in the app's assets and sends the file to Fita, with the native code's .so files. It
// runs in the user's build and does not go in the APK. It has no dependency of its own: the Android Gradle
// Plugin is the app's, and HTTP, zip and JSON come from Java and Gradle.
plugins {
    `java-gradle-plugin`
    `maven-publish`
}

// the analyzer (-Panalysis) and the coverage (-Pcoverage), the same as the packages'
apply(from = "../gradle/quality.gradle.kts")

group = "sh.fita"
version = "0.1.0"
description = "R8's mapping.txt and the native code symbols going to Fita, in the app's build."

// the Android Gradle Plugin version for the tests (CI also runs with the minimum: -PagpVersion=...)
val agpVersion: String = providers.gradleProperty("agpVersion").getOrElse("9.5.3")

java {
    withSourcesJar()
    withJavadocJar()
}

// The rule for the key and the host (contract/keys.json) is a single one: the code is the SDK's, with the
// package from here.
val sharedSources = tasks.register<Sync>("sharedSources") {
    from("../fita-android/src/main/java/sh/fita/android") { include("Keys.java") }
    into(layout.buildDirectory.dir("generated/shared/sh/fita/android/gradle"))
    filter { it.replace("package sh.fita.android;", "package sh.fita.android.gradle;") }
    filteringCharset = "UTF-8"
}
sourceSets["main"].java.srcDir(files(layout.buildDirectory.dir("generated/shared")).builtBy(sharedSources))

tasks.withType<JavaCompile>().configureEach {
    options.encoding = "UTF-8"
    // the Java that the Android Gradle Plugin 8 already asks for
    options.release = 17
    options.compilerArgs.addAll(listOf("-Xlint:all,-options,-processing,-try,-classfile,-serial", "-Werror"))
}

// the getters of the extension and of the tasks already say everything in the first sentence
tasks.withType<Javadoc>().configureEach { (options as StandardJavadocDocletOptions).addStringOption("Xdoclint:all,-missing", "-quiet") }

// the plugin and the Android Gradle Plugin share classes in the user's build; in the test, TestKit puts both in
// the same place
val agpUnderTest = configurations.create("agpUnderTest") { isCanBeConsumed = false }

dependencies {
    compileOnly("com.android.tools.build:gradle-api:9.5.3")
    agpUnderTest("com.android.tools.build:gradle:$agpVersion")
    testImplementation("org.junit.jupiter:junit-jupiter:5.14.5")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher:1.14.5")
}

tasks.pluginUnderTestMetadata { pluginClasspath.from(agpUnderTest) }

tasks.test {
    useJUnitPlatform()
    systemProperty("fita.verification", file("../gradle/verification-metadata.xml").absolutePath)
    // the test build uses this machine's dependency cache, and does not download the Android Gradle Plugin again
    systemProperty("fita.gradleHome", gradle.gradleUserHomeDir.absolutePath)
    // a version other than the one in verification-metadata.xml runs with lenient verification (CI)
    systemProperty("fita.lenientVerification", providers.gradleProperty("agpVersion").isPresent)
    // the Android Gradle Plugin 8 does not run on today's Gradle (-PgradleUnderTest=9.5.0)
    systemProperty("fita.gradle", providers.gradleProperty("gradleUnderTest").getOrElse(""))
    testLogging {
        events("failed")
        exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
    }
}

// The coverage (-Pcoverage :gradle-plugin:coverage). FitaPluginTest is left out: it runs the plugin in the
// process of another Gradle, with the configuration cache, which does not accept the JaCoCo agent. So
// FitaPlugin and FitaExtension, which only exist there, are not counted. Keys is the SDK's, measured there.
if (providers.gradleProperty("coverage").isPresent) {
    tasks.test { filter { excludeTestsMatching("*FitaPluginTest") } }
    val measured = sourceSets.main.get().output.asFileTree.matching {
        exclude("**/FitaPlugin*.class", "**/FitaExtension*.class", "**/Keys*.class")
    }
    tasks.named<JacocoReport>("jacocoTestReport") {
        dependsOn(tasks.test)
        classDirectories.setFrom(measured)
        reports { xml.required = true }
    }
    val floor = tasks.named<JacocoCoverageVerification>("jacocoTestCoverageVerification") {
        dependsOn(tasks.test)
        classDirectories.setFrom(measured)
        violationRules { rule { limit { counter = "LINE"; minimum = "0.98".toBigDecimal() } } }
    }
    tasks.register("coverage") { dependsOn("jacocoTestReport", floor) }
}

// the MIT license goes inside each jar, and the version in the manifest, where the upload reads it from
tasks.withType<Jar>().configureEach { from("LICENSE") { into("META-INF") } }
tasks.jar { manifest { attributes("Implementation-Version" to project.version.toString()) } }

gradlePlugin {
    plugins {
        create("fita") {
            id = "sh.fita.android"
            implementationClass = "sh.fita.android.gradle.FitaPlugin"
            displayName = "Fita for Android"
            description = project.description
        }
    }
}

publishing {
    publications.withType<MavenPublication>().configureEach {
        pom {
            name = "fita-android-gradle-plugin"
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
        }
    }
}
