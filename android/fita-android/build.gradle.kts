// sh.fita:fita-android, the main SDK: only the Android framework and Java's standard library, without AndroidX
// and without Kotlin. The published POM has no dependencies (CI checks it), and the test ones stay in Gradle.
plugins {
    id("com.android.library")
    `maven-publish`
}

group = "sh.fita"
version = "0.1.0"
description = "The Fita SDK for Android: logs, errors, Analytics, Flags and device traces, with no dependencies."

android {
    namespace = "sh.fita.android"
    defaultConfig { consumerProguardFiles("consumer-rules.pro") }
    // the contract (contract/*.json) is checked by a single class, which runs in the JVM tests and, through the
    // end-to-end test app, on real Android (Android's regex is ICU's). The fakes and the server also serve the
    // other packages' tests.
    sourceSets["test"].java.directories.addAll(listOf("src/contract/java", "src/fakes/java", "src/server/java"))
}

// the SDK version, which goes in the User-Agent and in the envelope, comes from here and not from a repeated
// text (without BuildConfig, which would be one more public class in the package)
abstract class WriteVersion : DefaultTask() {
    @get:Input abstract val version: Property<String>
    @get:OutputDirectory abstract val outputDir: DirectoryProperty

    @TaskAction
    fun write() {
        val file = outputDir.file("sh/fita/android/Version.java").get().asFile
        file.parentFile.mkdirs()
        file.writeText(
            "package sh.fita.android;\n\n" +
                "/** The SDK version, written by the build. */\n" +
                "final class Version {\n    private Version() {}\n\n" +
                "    static final String VALUE = \"${version.get()}\";\n}\n"
        )
    }
}

val writeVersion = tasks.register<WriteVersion>("writeVersion") {
    version = project.version.toString()
}

androidComponents {
    onVariants { variant ->
        variant.sources.java?.addGeneratedSourceDirectory(writeVersion, WriteVersion::outputDir)
    }
}

publishing {
    // a Maven repository in the build folder (android/build/repo), so that the Flutter SDK can use this code
    // before it is on Maven Central: ./gradlew :fita-android:publishReleasePublicationToLocalRepository
    repositories {
        maven {
            name = "local"
            url = uri(rootProject.layout.buildDirectory.dir("repo"))
        }
    }
}
