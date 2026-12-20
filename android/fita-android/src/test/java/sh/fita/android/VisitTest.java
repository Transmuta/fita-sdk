package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.File;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** The device and the visit: when it goes on, when another starts, and what is saved. */
class VisitTest {
    private static final long MINUTE = 60_000;

    @TempDir File tmp;

    Visit visit(boolean consented) {
        Visit v = new Visit(new Store(tmp), consented);
        v.load();
        return v;
    }

    static String session(String id, long last) {
        return "{\"id\":\"" + id + "\",\"started\":1,\"last\":" + last + "}";
    }

    @Test
    void comingBackAfter30MinutesIsAnotherVisit() {
        Visit v = visit(true);
        String first = v.sessionId();
        long now = System.currentTimeMillis();
        assertFalse(v.resume(now + 29 * MINUTE));
        assertEquals(first, v.sessionId());
        assertTrue(v.resume(now + 29 * MINUTE + 31 * MINUTE), "it counts from the last time, and not from the start");
        assertNotEquals(first, v.sessionId());
        String second = v.sessionId();
        assertTrue(v.resume(now), "the clock went backwards");
        assertNotEquals(second, v.sessionId());
        assertEquals(visit(true).visitorId(), v.visitorId(), "the device is the same");
    }

    @Test
    void theLaunchContinuesTheRecentVisitAndOnlyThatOne() {
        Store store = new Store(tmp);
        long now = System.currentTimeMillis();
        store.write("session", session("abcdefgh12345678", now - 10 * MINUTE));
        assertEquals("abcdefgh12345678", visit(true).sessionId());
        for (String bad : new String[] {session("abcdefgh12345678", now - 31 * MINUTE), session("abcdefgh12345678", now + 10 * MINUTE),
            session("NOT AN ID", now), "{}", "[1", "7"}) {
            store.write("session", bad);
            assertNotEquals("abcdefgh12345678", visit(true).sessionId(), bad);
        }
    }

    @Test
    void aCorruptedIdOnTheDeviceGivesWayToAnother() {
        Store store = new Store(tmp);
        store.write("visitor", "../../etc");
        Visit v = visit(true);
        assertTrue(v.visitorId().matches("[a-z0-9]{22}"));
        assertEquals(v.visitorId(), store.read("visitor"));
        store.write("visitor", "x".repeat(100_000));
        assertNull(store.read("visitor"), "too large to be ours");
    }

    @Test
    void withoutConsentNothingIsSaved() {
        Visit v = visit(false);
        v.save();
        assertEquals(0, tmp.list().length);
        assertTrue(v.grant());
        assertFalse(v.grant(), "they had already allowed it");
        assertEquals(2, tmp.list().length);
        v.withdraw();
        assertEquals(0, tmp.list().length);
        v.save();
        assertEquals(0, tmp.list().length);
    }

    @Test
    void whatCannotBeSavedStaysInMemoryAndLeavesNoRemains() {
        // a folder with something inside where the file should be: replacing it with the temporary one fails
        assertTrue(new File(tmp, "visitor/x").mkdirs());
        assertFalse(Disk.write(tmp, "visitor", new byte[1], true));
        assertFalse(new File(tmp, "visitor" + Disk.HALF).exists());
        // and where the temporary one should be, which then does not even open
        assertTrue(new File(tmp, "session" + Disk.HALF + "/x").mkdirs());
        assertFalse(Disk.write(tmp, "session", new byte[1], false));
        Visit v = visit(true);
        assertTrue(v.visitorId().matches("[a-z0-9]{22}"));
    }
}
