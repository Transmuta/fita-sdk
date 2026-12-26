package sh.fita.android.timber;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.File;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import sh.fita.android.Recorder;
import timber.log.Timber;

@SuppressWarnings("unchecked")
class FitaTreeTest {
    @TempDir
    File tmp;

    Recorder fita;

    @BeforeEach
    void plant() {
        fita = new Recorder(tmp);
        Timber.plant(new FitaTree());
    }

    @AfterEach
    void uproot() {
        Timber.uprootAll();
        fita.close();
    }

    @Test
    void timberBecomesAFitaLogWithTheLevelAndTheTag() throws Exception {
        Timber.tag("Checkout").i("order %d confirmed", 88231);
        Timber.w("low stock");
        Timber.d("detail");
        Timber.tag("Payment").e(new IllegalStateException("gateway down"), "did not charge senha=%s", "must-not-leak");
        List<Map<String, Object>> logs = fita.logs();
        assertEquals(4, logs.size());
        assertEquals("order 88231 confirmed", logs.get(0).get("message"));
        assertEquals("info", logs.get(0).get("level"));
        assertEquals("Checkout", logs.get(0).get("logger"));
        assertEquals("warn", logs.get(1).get("level"));
        assertEquals("debug", logs.get(2).get("level"));
        Map<String, Object> error = logs.get(3);
        assertEquals("error", error.get("level"));
        assertEquals("Payment", error.get("logger"));
        // the stack is not repeated in the message, and the secret in the text leaves hidden
        assertEquals("did not charge senha=[redacted]", error.get("message"));
        Map<String, Object> e = (Map<String, Object>) error.get("error");
        assertEquals("IllegalStateException", e.get("name"));
        assertEquals("gateway down", e.get("message"));
        assertTrue(((String) e.get("stack")).contains("FitaTreeTest"));
        assertFalse(logs.toString().contains("must-not-leak"));
    }

    /** The toString of a Kotlin data class. {@code senha} is Portuguese for password. */
    static final class User {
        @Override
        public String toString() {
            return "User(senha=s3cret, id=7)";
        }
    }

    @Test
    void anObjectsPasswordDoesNotLeaveThroughTimber() throws Exception {
        Timber.i("login %s", new User());
        Timber.i("login {\"senha\":\"s3cret\"}");
        Timber.e(new IllegalStateException("failed " + new User()));
        List<Map<String, Object>> logs = fita.logs();
        assertEquals("login User(senha=[redacted], id=7)", logs.get(0).get("message"));
        assertEquals("login {\"senha\":\"[redacted]\"}", logs.get(1).get("message"));
        assertEquals("failed User(senha=[redacted], id=7)", logs.get(2).get("message"));
        assertFalse(logs.toString().contains("s3cret"));
    }

    @Test
    void anErrorWithoutAMessageCarriesOnlyTheError() throws Exception {
        Timber.e(new RuntimeException("only the error"));
        Map<String, Object> log = fita.logs().get(0);
        assertEquals("only the error", log.get("message"));
    }

    @Test
    void anObjectAmongTheArgumentsLosesItsSecretsBeforeItIsText() throws Exception {
        Map<String, Object> login = new LinkedHashMap<>();
        login.put("user", "ana");
        login.put("password", "a, b) c");
        Timber.i("login %s, order %d, %s", login, 88231, new Object[] {login});
        assertEquals("login {user=ana, password=[redacted]}, order 88231, [{user=ana, password=[redacted]}]", fita.logs().get(0).get("message"));
        assertFalse(fita.logs().toString().contains("b) c"));
        // the app's own object stays as it was
        assertEquals("a, b) c", login.get("password"));
    }

    @Test
    void aLogBelowTheLevelIsNotEvenWritten() throws Exception {
        fita.close();
        fita = new Recorder(tmp, "info");
        AtomicInteger written = new AtomicInteger();
        Object counts = new Object() {
            @Override
            public String toString() {
                written.incrementAndGet();
                return "x";
            }
        };
        Timber.d("detail %s", counts);
        Timber.v("detail %s", counts);
        assertEquals(0, written.get());
        Timber.i("info %s", counts);
        assertEquals(1, written.get());
        assertEquals(1, fita.logs().size());
    }

    @Test
    void anErrorWithNoMessageAtAllStillSaysWhichOne() throws Exception {
        Timber.e(new NullPointerException());
        assertEquals("java.lang.NullPointerException", fita.logs().get(0).get("message"));
    }
}
