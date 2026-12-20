package sh.fita.android.ndk;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import sh.fita.android.FitaBridge;
import sh.fita.android.Recorder;

/** The records left on the device, sent on the next launch. */
class SavedCrashesTest {
    private static final String ID = "0123456789abcdef0123456789abcde";

    @TempDir File tmp;
    Recorder fita;
    File dir;

    @BeforeEach
    void start() {
        fita = new Recorder(tmp);
        dir = FitaBridge.crashDir();
    }

    @AfterEach
    void stop() {
        fita.close();
    }

    void record(String name, String text, long age) throws Exception {
        File f = new File(dir, name);
        Files.write(f.toPath(), text.getBytes(StandardCharsets.UTF_8));
        assertTrue(f.setLastModified(System.currentTimeMillis() - age));
    }

    static String crash(double time) {
        return CrashFileTest.TEXT.replace("1797000000.123", String.valueOf(time));
    }

    List<Object> ids() throws Exception {
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> e : fita.errors()) out.add(e.get("event_id"));
        return out;
    }

    @Test
    void eachProcessSendsItsCrashAndItLeavesTheDevice() throws Exception {
        record(ID + "0.txt", crash(100), 1000);
        record(ID + "1.txt", crash(100.5), 1000); // another thread crashed along with it
        record("f" + ID + ".txt", crash(50), 5000);
        record("something else.txt", crash(1), 0);
        record("a".repeat(32) + ".txt", "not a record", 0);
        SavedCrashes.send(dir.listFiles());
        List<Object> ids = ids();
        assertEquals(2, ids.size(), ids.toString());
        assertTrue(ids.contains(ID + "0") && ids.contains("f" + ID), ids.toString());
        assertEquals(0, dir.list().length);
        assertEquals("production", fita.errors().get(0).get("environment"));
    }

    @Test
    void pastTheCapTheyAreOnlyRemovedFromTheDevice() throws Exception {
        for (int i = 10; i < 25; i++) record(String.valueOf(i).repeat(16) + ".txt", crash(i), i * 1000L);
        SavedCrashes.send(dir.listFiles());
        List<Object> ids = ids();
        assertEquals(10, ids.size());
        assertTrue(ids.contains("10".repeat(16)) && !ids.contains("24".repeat(16)), "the newest ones: " + ids);
        assertEquals(0, dir.list().length);
    }

    @Test
    void aRecordThatCannotBeReadDoesNotHideTheOneNextToIt() throws Exception {
        assertTrue(new File(dir, ID + "0.txt").mkdir()); // a folder: opening it as a file fails
        record(ID + "1.txt", crash(100), 1000);
        SavedCrashes.send(dir.listFiles());
        assertEquals(List.of(ID + "1"), ids());
    }

    @Test
    void withTheSdkOffTheRecordStaysForTheNextLaunch() throws Exception {
        record(ID + "0.txt", crash(100), 0);
        File[] files = dir.listFiles();
        fita.close();
        SavedCrashes.send(files);
        assertEquals(1, dir.list().length);
        assertFalse(FitaNdk.install(), "with the SDK off, it does not turn on");
    }

    @Test
    void withoutTheNativeLibraryInstallDoesNotTakeTheAppDownAndSendsWhatWasLeft() throws Exception {
        record(ID + "0.txt", crash(100), 0);
        assertFalse(FitaNdk.install(), "there is no .so here");
        for (int i = 0; i < 300 && dir.list().length > 0; i++) Thread.sleep(10);
        assertEquals(List.of(ID + "0"), ids());
    }
}
