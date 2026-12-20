package sh.fita.android.gradle;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;

import java.io.IOException;
import java.io.StringReader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Properties;
import java.util.Set;
import java.util.stream.Stream;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import org.gradle.testkit.runner.BuildResult;
import org.gradle.testkit.runner.GradleRunner;
import org.gradle.testkit.runner.TaskOutcome;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** The plugin in a real app, with the real Android Gradle Plugin and the real R8. */
class FitaPluginTest {
    static final String SECRET = "fita_br_sec_test1234567890";
    static final String UPLOAD = ":uploadFitaSymbolsRelease";

    @TempDir Path app;
    FakeFita fita;
    final Map<String, String> env = new HashMap<>(System.getenv());

    @BeforeEach
    void create() throws Exception {
        fita = new FakeFita();
        env.keySet().removeIf(k -> k.startsWith("FITA_") || k.startsWith("ORG_GRADLE_PROJECT_"));
        boolean lenient = Boolean.getBoolean("fita.lenientVerification");
        write("gradle.properties", """
                org.gradle.jvmargs=-Xmx1536m -Dfile.encoding=UTF-8
                org.gradle.configuration-cache=true
                org.gradle.caching=true
                org.gradle.welcome=never
                android.builder.sdkDownload=false
                android.builtInKotlin=false
                """ + (lenient ? "org.gradle.dependency.verification=lenient\n" : ""));
        Files.createDirectories(app.resolve("gradle"));
        Files.copy(Path.of(System.getProperty("fita.verification")), app.resolve("gradle/verification-metadata.xml"));
        write("settings.gradle", """
                dependencyResolutionManagement { repositories { google(); mavenCentral() } }
                buildCache { local { directory = file('cache') } }
                rootProject.name = 'shop'
                """);
        build("");
        write("src/main/AndroidManifest.xml", """
                <manifest xmlns:android="http://schemas.android.com/apk/res/android">
                    <application><activity android:name="com.shop.app.MainActivity" android:exported="false"/></application>
                </manifest>
                """);
        write("src/main/java/com/shop/app/MainActivity.java", """
                package com.shop.app;
                public class MainActivity extends android.app.Activity {
                    @Override protected void onCreate(android.os.Bundle b) { super.onCreate(b); new Payment().charge(b); }
                }
                """);
        write("src/main/java/com/shop/app/Payment.java", """
                package com.shop.app;
                class Payment {
                    void charge(Object order) { if (order == null) throw new IllegalStateException("no order"); }
                }
                """);
    }

    @AfterEach
    void stop() {
        fita.close();
    }

    void build(String fitaBlock) throws IOException {
        write("build.gradle", """
                plugins { id 'com.android.application'; id 'sh.fita.android' }
                android {
                    namespace = 'com.shop.app'
                    compileSdk = 36
                    buildToolsVersion = '36.0.0'
                    defaultConfig { minSdk = 21; versionCode = 88; versionName = '2.14.1' }
                    buildTypes { release {
                        minifyEnabled = true
                        versionNameSuffix = '+88'
                        proguardFiles getDefaultProguardFile('proguard-android-optimize.txt')
                    } }
                    compileOptions { sourceCompatibility = 11; targetCompatibility = 11 }
                    lint { checkReleaseBuilds = false }
                }
                """ + fitaBlock);
    }

    void write(String path, String text) throws IOException {
        Path file = app.resolve(path);
        Files.createDirectories(file.getParent());
        Files.writeString(file, text);
    }

    GradleRunner gradle(String... args) {
        List<String> all = new ArrayList<>(Arrays.asList(args));
        all.add("--stacktrace");
        GradleRunner runner = GradleRunner.create();
        String version = System.getProperty("fita.gradle", "");
        if (!version.isEmpty()) runner = runner.withGradleVersion(version);
        return runner.withProjectDir(app.toFile()).withPluginClasspath()
                .withTestKitDir(new java.io.File(System.getProperty("fita.gradleHome"))).withEnvironment(env).withArguments(all);
    }

    void withKey() {
        env.put("FITA_KEY", SECRET);
        env.put("FITA_HOST", fita.url());
    }

    Path apk() {
        return app.resolve("build/outputs/apk/release/shop-release-unsigned.apk");
    }

    static byte[] entry(Path zip, String name) throws IOException {
        try (ZipFile z = new ZipFile(zip.toFile())) {
            ZipEntry e = z.getEntry(name);
            return e == null ? null : z.getInputStream(e).readAllBytes();
        }
    }

    String uuid(Path zip, String name) throws IOException {
        byte[] raw = entry(zip, name);
        assertTrue(raw != null, "the app carries " + name);
        Properties p = new Properties();
        p.load(new StringReader(new String(raw, StandardCharsets.ISO_8859_1)));
        return p.getProperty("proguard.uuid");
    }

    @Test
    void theAppCarriesTheSameIdAsTheMappingThatWasSent() throws Exception {
        withKey();
        byte[] so = "not an ELF, but the plugin does not look".getBytes(StandardCharsets.UTF_8);
        for (String abi : new String[] {"arm64-v8a", "x86_64"}) {
            Files.createDirectories(app.resolve("src/main/jniLibs/" + abi));
            Files.write(app.resolve("src/main/jniLibs/" + abi + "/libcheckout.so"), so);
        }
        BuildResult first = gradle("assembleRelease", "bundleRelease").build();
        assertEquals(TaskOutcome.SUCCESS, first.task(UPLOAD).getOutcome());

        String id = uuid(apk(), "assets/fita-symbols.properties");
        assertTrue(id.matches("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}"), id);
        assertEquals(id, uuid(app.resolve("build/outputs/bundle/release/shop-release.aab"), "base/assets/fita-symbols.properties"));

        assertEquals(2, fita.posts().size(), "mapping.txt and the .so files, once each");
        FakeFita.Sent mapping = fita.posts().get(0);
        assertEquals(Map.of("debug_id", id, "release", "2.14.1+88", "name", "mapping.txt"), mapping.query());
        assertEquals(Files.readString(app.resolve("build/outputs/mapping/release/mapping.txt")), mapping.text());
        assertTrue(mapping.text().contains("com.shop.app.Payment -> "), "R8 ran and shrank it");
        FakeFita.Sent libs = fita.posts().get(1);
        assertEquals(Map.of("release", "2.14.1+88", "name", "native-libs.zip"), libs.query(), "a .so is found by its own build id");
        assertEquals(Set.of("arm64-v8a/libcheckout.so", "x86_64/libcheckout.so"), libs.zip().keySet());
        assertArrayEquals(so, libs.zip().get("x86_64/libcheckout.so"));

        // the key is nowhere in the APK, in the store bundle, or in the build's output
        for (Path out : List.of(apk(), app.resolve("build/outputs/bundle/release/shop-release.aab"))) noKey(out);
        assertFalse(first.getOutput().contains(SECRET));
        try (Stream<Path> files = Files.walk(app)) {
            for (Path f : files.filter(Files::isRegularFile).toList()) {
                assertFalse(contains(Files.readAllBytes(f), SECRET), "the key stayed in " + app.relativize(f));
            }
        }

        // the second build uses the stored configuration, with the current key, and not the previous one
        env.put("FITA_KEY", SECRET + "new");
        BuildResult second = gradle("assembleRelease", "bundleRelease").build();
        assertTrue(second.getOutput().contains("Reusing configuration cache"), second.getOutput());
        assertEquals("Bearer " + SECRET + "new", fita.posts().get(2).authorization());
        assertEquals(TaskOutcome.UP_TO_DATE, second.task(":minifyReleaseWithR8").getOutcome());

        // and, when clean, the build cache works: the id does not change from one build to the next
        BuildResult cached = gradle("clean", "assembleRelease").build();
        assertEquals(TaskOutcome.FROM_CACHE, cached.task(":minifyReleaseWithR8").getOutcome());
        assertEquals(TaskOutcome.FROM_CACHE, cached.task(":fitaSymbolsIdRelease").getOutcome());
        assertEquals(id, uuid(apk(), "assets/fita-symbols.properties"));
    }

    /**
     * Where the key could end up: the configuration cache (without Gradle's encryption, so that it can be
     * read), the build cache (each entry is a tar.gz), the output with {@code --info} and everything Gradle
     * tells whoever listens to the build, which is where the build scan plugin gets what it sends. Nothing goes
     * to scans.gradle.com. The control is a text that has to show up in each place: without it, not finding the
     * key would prove nothing.
     *
     * <p>One exception, which is Gradle's: in 9.5, it stores the value of every property it receives (the
     * {@code -P} one and the {@code ORG_GRADLE_PROJECT_} one) in the configuration cache's fingerprint,
     * encrypted outside this test. Through {@code FITA_KEY}, the key stays nowhere, in any version.
     */
    @Test
    void theKeyStaysNeitherInTheCachesNorInWhatTheBuildScanReads() throws Exception {
        boolean gradle95 = System.getProperty("fita.gradle", "").startsWith("9.5");
        String control = "control-9f2c";
        List<String> leaks = new ArrayList<>();
        for (String way : new String[] {"FITA_KEY", "ORG_GRADLE_PROJECT_fitaKey", "-PfitaKey"}) {
            fita.sent.clear();
            env.remove("FITA_KEY");
            env.remove("ORG_GRADLE_PROJECT_fitaKey");
            env.put("FITA_HOST", fita.url());
            String key = SECRET + way.replaceAll("[^A-Za-z]", "");
            List<String> args = new ArrayList<>(List.of("assembleRelease", "--info", "-Dorg.gradle.internal.configuration-cache.encryption=false",
                    "-Dorg.gradle.internal.operations.trace=" + app.resolve("trace/ops")));
            if (way.startsWith("-P")) args.add(way + "=" + key);
            else env.put(way, key);
            for (String dir : new String[] {".gradle", "cache", "trace", "build"}) delete(app.resolve(dir));
            Files.createDirectories(app.resolve("trace"));
            build("fita { release = '" + control + "' }\nandroid.defaultConfig.resValue 'string', 'x', '" + control + "'\nandroid.buildFeatures.resValues = true\n");

            BuildResult stored = gradle(args.toArray(new String[0])).build();
            BuildResult reused = gradle(args.toArray(new String[0])).build();
            assertTrue(reused.getOutput().contains("Reusing configuration cache"), way);
            assertEquals(2, fita.posts().size(), way);
            for (FakeFita.Sent sent : fita.posts()) assertEquals("Bearer " + key, sent.authorization(), way);

            Map<String, Boolean> seen = new java.util.TreeMap<>(Map.of(".gradle/configuration-cache", false, "cache", false, "trace", false));
            try (Stream<Path> files = Files.walk(app)) {
                for (Path f : files.filter(Files::isRegularFile).toList()) {
                    String name = app.relativize(f).toString();
                    byte[] raw = Files.readAllBytes(f);
                    if (raw.length > 2 && raw[0] == 0x1f && raw[1] == (byte) 0x8b) {
                        raw = new java.util.zip.GZIPInputStream(new java.io.ByteArrayInputStream(raw)).readAllBytes();
                    }
                    boolean gradlesOwn = gradle95 && !way.equals("FITA_KEY") && name.startsWith(".gradle/configuration-cache/")
                            && name.endsWith("/buildfingerprint.bin");
                    if (holds(raw, key) && !gradlesOwn) leaks.add(way + ": " + name);
                    for (String place : seen.keySet()) if (name.startsWith(place) && holds(raw, control)) seen.put(place, true);
                }
            }
            assertFalse(seen.containsValue(false), way + ", the control did not show up everywhere: " + seen);
            for (BuildResult r : List.of(stored, reused)) if (r.getOutput().contains(key)) leaks.add(way + ": the output with --info");
        }
        assertEquals(List.of(), leaks);
    }

    // In UTF-8 and in UTF-16, and without the last character: Gradle writes an ASCII text with one extra bit on it.
    private static boolean holds(byte[] data, String text) {
        String most = text.substring(0, text.length() - 1);
        return contains(data, most) || contains(data, new String(most.getBytes(StandardCharsets.UTF_16LE), StandardCharsets.ISO_8859_1))
                || contains(data, new String(most.getBytes(StandardCharsets.UTF_16BE), StandardCharsets.ISO_8859_1));
    }

    private static void delete(Path dir) throws IOException {
        if (!Files.exists(dir)) return;
        try (Stream<Path> files = Files.walk(dir)) {
            for (Path f : files.sorted(java.util.Comparator.reverseOrder()).toList()) Files.delete(f);
        }
    }

    private static boolean contains(byte[] data, String text) {
        return new String(data, StandardCharsets.ISO_8859_1).contains(text);
    }

    private static void noKey(Path zip) throws IOException {
        try (ZipFile z = new ZipFile(zip.toFile())) {
            for (ZipEntry e : z.stream().toList()) {
                assertFalse(contains(z.getInputStream(e).readAllBytes(), "fita_br_sec_"), e.getName());
            }
        }
    }

    @Test
    void withoutAKeyTheBuildPassesAndWarns() throws Exception {
        env.put("FITA_HOST", fita.url());
        BuildResult r = gradle("assembleRelease").build();
        assertTrue(r.getOutput().contains("without FITA_KEY"), r.getOutput());
        assertTrue(fita.sent.isEmpty());
        uuid(apk(), "assets/fita-symbols.properties");
        // in debug, without R8, nothing: no id, no upload, no warning
        BuildResult debug = gradle("assembleDebug").build();
        assertNull(debug.task(":uploadFitaSymbolsDebug"));
        assertFalse(debug.getOutput().contains("FITA_KEY"), debug.getOutput());
        assertNull(entry(app.resolve("build/outputs/apk/debug/shop-debug.apk"), "assets/fita-symbols.properties"));
    }

    @Test
    void aFailedUploadOnlyBreaksTheBuildWhenAsked() throws Exception {
        withKey();
        fita.replies.add(new FakeFita.Reply(401, "{\"error\":{\"code\":\"invalid_key\",\"message\":\"the key does not exist\"}}"));
        BuildResult r = gradle("assembleRelease").build();
        assertTrue(r.getOutput().contains("the key does not exist"), r.getOutput());

        build("fita { failOnError = true }\n");
        fita.replies.clear();
        fita.replies.add(new FakeFita.Reply(401, "{\"error\":{\"code\":\"invalid_key\",\"message\":\"the key does not exist\"}}"));
        BuildResult broken = gradle("assembleRelease").buildAndFail();
        assertEquals(TaskOutcome.FAILED, broken.task(UPLOAD).getOutcome());
        assertTrue(broken.getOutput().contains("the key does not exist"), broken.getOutput());
        assertFalse(broken.getOutput().contains(SECRET));

        // the public key is rejected too, before sending
        fita.sent.clear();
        env.put("FITA_KEY", "fita_br_pub_test1234567890");
        assertTrue(gradle("assembleRelease").buildAndFail().getOutput().contains("secret key"));
        assertTrue(fita.sent.isEmpty());
    }

    @Test
    void theOptionsChangeTheVersionTheIdAndWhatGoes() throws Exception {
        env.put("FITA_HOST", fita.url());
        Files.createDirectories(app.resolve("src/main/jniLibs/x86_64"));
        Files.write(app.resolve("src/main/jniLibs/x86_64/libcheckout.so"), new byte[] {1, 2, 3});
        String own = "0f0e0d0c-0b0a-4908-8706-050403020100";
        build("fita { release = 'shop 3'; symbolsId = '" + own + "'; uploadNativeSymbols = false }\n");
        // the key also comes from a CI property (ORG_GRADLE_PROJECT_fitaKey)
        env.put("ORG_GRADLE_PROJECT_fitaKey", SECRET);
        gradle("assembleRelease").build();
        assertEquals(1, fita.posts().size());
        assertEquals(Map.of("debug_id", own, "release", "shop 3", "name", "mapping.txt"), fita.posts().get(0).query());
        assertEquals(own, uuid(apk(), "assets/fita-symbols.properties"));

        fita.sent.clear();
        build("fita { upload = false }\n");
        BuildResult off = gradle("assembleRelease").build();
        assertTrue(fita.sent.isEmpty());
        assertFalse(off.getOutput().contains("FITA_KEY"));
        assertNotEquals(own, uuid(apk(), "assets/fita-symbols.properties"));

        build("fita { symbolsId = 'malformed' }\n");
        assertTrue(gradle("assembleRelease").buildAndFail().getOutput().contains("symbolsId"));

        // offline by choice (--offline), the plugin does not use the network either
        build("fita { failOnError = true }\n");
        BuildResult offline = gradle("assembleRelease", "--offline").build();
        assertTrue(fita.sent.isEmpty());
        assertTrue(offline.getOutput().contains("--offline"), offline.getOutput());
        if (offline.getOutput().contains(SECRET)) fail("the key showed up in the output");
    }
}
