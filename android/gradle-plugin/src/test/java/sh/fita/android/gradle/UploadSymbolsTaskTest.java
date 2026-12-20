package sh.fita.android.gradle;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.File;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.gradle.api.GradleException;
import org.gradle.api.InvalidUserDataException;
import org.gradle.api.Project;
import org.gradle.testfixtures.ProjectBuilder;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import sh.fita.android.gradle.FakeFita.Reply;

/**
 * The tasks on their own, without the Android Gradle Plugin: what they send, when they do not, and what a
 * failure does.
 */
class UploadSymbolsTaskTest {
    @TempDir Path tmp;
    FakeFita fita;
    Project project;
    UploadSymbolsTask task;

    @BeforeEach
    void start() throws Exception {
        fita = new FakeFita();
        project = ProjectBuilder.builder().withProjectDir(Files.createDirectory(tmp.resolve("app")).toFile()).build();
        task = project.getTasks().register("upload", UploadSymbolsTask.class).get();
        task.getFailOnError().set(true);
        task.getOffline().set(false);
        task.getKey().set(SymbolsClientTest.SECRET);
        task.getHost().set(fita.url());
        task.getRelease().set("2.14.1");
    }

    @AfterEach
    void stop() {
        fita.close();
    }

    File file(String path, String text) throws IOException {
        Path f = tmp.resolve(path);
        Files.createDirectories(f.getParent());
        return Files.writeString(f, text).toFile();
    }

    static Reply refused(String code) {
        return new Reply(422, "{\"state\":\"failed\",\"error\":{\"code\":\"" + code + "\",\"message\":\"Fita's message\"}}");
    }

    @Test
    void sendsTheMappingAndTheSoFilesAndNothingStaysInTheBuildFolder() throws Exception {
        task.getMapping().from(file("mapping.txt", "com.shop.A -> a:"));
        task.getSymbolsId().set("an-id");
        task.getNativeLibs().from(file("lib/arm64-v8a/libcheckout.so", "x").getParentFile().getParentFile());
        file("lib/arm64-v8a/readme.txt", "not a .so");
        task.upload();
        assertEquals(2, fita.sent.size());
        assertEquals(Map.of("debug_id", "an-id", "release", "2.14.1", "name", "mapping.txt"), fita.sent.get(0).query());
        assertEquals("com.shop.A -> a:", fita.sent.get(0).text());
        assertEquals(List.of("arm64-v8a/libcheckout.so"), List.copyOf(fita.sent.get(1).zip().keySet()));
        assertEquals(0, task.getTemporaryDir().list().length);
    }

    @Test
    void withNothingToSendWithoutTheKeyOrOfflineItDoesNotSend() throws Exception {
        task.upload(); // the variant without R8 and without native code
        task.getMapping().from(file("mapping.txt", "x"));
        task.getKey().set(" ");
        task.upload();
        task.getKey().set(SymbolsClientTest.SECRET);
        task.getOffline().set(true);
        task.upload();
        assertTrue(fita.sent.isEmpty());
    }

    @Test
    void aFailureOnlyBreaksTheBuildWhenAsked() throws Exception {
        task.getMapping().from(file("mapping.txt", "x"));
        fita.replies.add(refused("not_a_mapping"));
        GradleException e = assertThrows(GradleException.class, task::upload);
        assertTrue(e.getMessage().contains("Fita's message"), e.getMessage());
        assertFalse(e.getMessage().contains(SymbolsClientTest.SECRET));
        task.getFailOnError().set(false);
        fita.replies.add(refused("not_a_mapping"));
        task.upload();
        assertEquals(0, task.getTemporaryDir().list().length, "the upload's file is removed even on failure");
    }

    @Test
    void aPrebuiltLibraryWithoutSymbolsIsNotABuildDefect() throws Exception {
        task.getNativeLibs().from(file("lib/x86_64/libprebuilt.so", "x").getParentFile());
        for (String code : new String[] {"no_symbols", "no_debug_id"}) {
            fita.replies.add(refused(code));
            task.upload();
        }
        assertEquals(2, fita.sent.size());
        fita.replies.add(refused("invalid_zip"));
        assertThrows(GradleException.class, task::upload);
    }

    @Test
    void theSoFilesAreSplitIntoUploadsWithinTheCap() throws Exception {
        List<File> files = new ArrayList<>();
        long[] megabytes = {60, 20, 20, 120, 1};
        for (int i = 0; i < megabytes.length; i++) {
            File f = file("so/" + i + ".so", "");
            try (RandomAccessFile big = new RandomAccessFile(f, "rw")) {
                big.setLength(megabytes[i] * 1024 * 1024); // without taking up disk space
            }
            files.add(f);
        }
        List<List<File>> parts = UploadSymbolsTask.parts(files);
        assertEquals(List.of(files.subList(0, 2), files.subList(2, 3), files.subList(3, 4), files.subList(4, 5)), parts);
        assertEquals(List.of(), UploadSymbolsTask.parts(List.of()));
    }

    @Test
    void theIdGoesIntoTheAssetTheWayTheSdkReadsIt() throws Exception {
        SymbolsIdTask write = project.getTasks().register("id", SymbolsIdTask.class).get();
        write.getOutputDir().set(tmp.resolve("assets").toFile());
        write.getSymbolsId().set(" 0F0E0D0C-0B0A-4908-8706-050403020100 ");
        write.write();
        assertEquals("proguard.uuid=0f0e0d0c-0b0a-4908-8706-050403020100\n", Files.readString(tmp.resolve("assets/fita-symbols.properties")));
        write.getSymbolsId().set("malformed");
        assertThrows(InvalidUserDataException.class, write::write);
    }
}
