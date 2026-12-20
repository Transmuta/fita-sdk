package sh.fita.android.ndk;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

class CrashFileTest {
    static final String TEXT = "fita-crash 1\nsignal 11\ncode 1\naddr 0x10\ntime 1797000000.123\nthread shop worker\n"
            + "scope {\"env\":\"production\"}\n"
            + "frame 0x7a00001234\nframe 0x7a00001400\nframe 0xb400007b00000010\n"
            + "image 0x7a00000000 0x5000 00ab12 libcheckout.so /data/app/~~x==/com.shop-y==/base.apk\n"
            + "image 0xb400007b00000000 0x1000 - - /apex/com.android.runtime/lib64/bionic/libc.so\nend\n";

    @Test
    @SuppressWarnings("unchecked")
    void theRecordBecomesASentryError() {
        CrashFile c = CrashFile.parse(TEXT);
        assertEquals(1797000000.123, c.time);
        assertEquals("{\"env\":\"production\"}", c.scope);
        Map<String, Object> e = c.exception();
        assertEquals("SIGSEGV", e.get("type"));
        assertEquals("the app closed on signal SIGSEGV", e.get("value"));
        Map<String, Object> mechanism = (Map<String, Object>) e.get("mechanism");
        assertEquals("signal", mechanism.get("type"));
        assertEquals(false, mechanism.get("handled"));
        // the oldest line first; the last one is where it stopped
        List<Map<String, Object>> frames = (List<Map<String, Object>>) ((Map<String, Object>) e.get("stacktrace")).get("frames");
        assertEquals(Map.of("instruction_addr", "0xb400007b00000010", "package", "libc.so", "in_app", false), frames.get(0));
        assertEquals(Map.of("instruction_addr", "0x7a00001234", "package", "libcheckout.so", "in_app", true), frames.get(2));
        // only the image with the build id is good for finding the symbols
        assertEquals(List.of(Map.of("type", "elf", "code_id", "00ab12", "image_addr", "0x7a00000000", "image_size", 0x5000L,
                "code_file", "libcheckout.so")), c.debugImages());
        assertEquals(Map.of("thread", "shop worker", "address", "0x10"), c.extra());
    }

    @Test
    void aCutRecordCountsAsFarAsItGot() {
        for (int n = 0; n <= TEXT.length(); n++) {
            CrashFile c = CrashFile.parse(TEXT.substring(0, n));
            assertEquals(n >= "fita-crash 1\nsignal 1".length(), c != null, "cut at " + n);
            if (c != null) c.exception();
        }
        assertNull(CrashFile.parse(""));
        assertNull(CrashFile.parse("something else\nsignal 11\n"));
    }

    @Test
    void eachSignalHasItsOwnName() {
        String[][] names = {{"4", "SIGILL"}, {"5", "SIGTRAP"}, {"6", "SIGABRT"}, {"7", "SIGBUS"}, {"8", "SIGFPE"}, {"11", "SIGSEGV"},
            {"31", "SIGSYS"}, {"42", "SIG42"}};
        for (String[] n : names) assertEquals(n[1], CrashFile.parse("fita-crash 1\nsignal " + n[0] + "\n").signalName());
    }

    private static CrashFile at(double time) {
        return CrashFile.parse(TEXT.replace("1797000000.123", String.valueOf(time)));
    }

    @Test
    void ofTwoRecordsFromTheSameProcessTheCrashCounts() {
        CrashFile first = at(100);
        CrashFile together = at(100.4);
        assertSame(first, CrashFile.pick(List.of(together, first)), "two threads crashed together");
        CrashFile later = at(900);
        assertSame(later, CrashFile.pick(List.of(first, later)), "the first one recovered, and the app carried on");
        assertSame(later, CrashFile.pick(List.of(later, first, together)));
        assertNull(CrashFile.pick(List.of()));
    }

    @Test
    void whatBelongsToTheApp() {
        assertTrue(CrashFile.inApp("libcheckout.so", "/data/app/x/lib/arm64/libcheckout.so"));
        assertTrue(CrashFile.inApp("libcheckout.so", "/mnt/expand/1/app/x/base.apk"));
        assertFalse(CrashFile.inApp("libc.so", "/apex/com.android.runtime/lib64/bionic/libc.so"));
        assertFalse(CrashFile.inApp("libc++_shared.so", "/data/app/x/base.apk"));
        assertFalse(CrashFile.inApp("base.odex", "/data/app/x/oat/arm64/base.odex"));
    }
}
