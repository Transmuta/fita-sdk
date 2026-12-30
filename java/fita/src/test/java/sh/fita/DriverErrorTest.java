package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

/** The error of a database driver: its code and names go, and the values of the row never do. */
@SuppressWarnings("unchecked")
class DriverErrorTest extends WithClient {
    private static final String DUPLICATE = "ERROR: duplicate key value violates unique constraint \"users_email_key\"";
    private static final String DETAIL = "Key (email)=(ana@example.com) already exists.";

    /** What Postgres's driver keeps of the server's answer. */
    public static final class Server {
        public String getSeverity() {
            return "ERROR";
        }

        public String getConstraint() {
            return "users_email_key";
        }

        public String getTable() {
            return "users";
        }

        public String getSchema() {
            return "public";
        }

        public String getColumn() {
            return null;
        }

        public String getDetail() {
            return DETAIL;
        }

        public String getWhere() {
            throw new IllegalStateException("a getter that fails");
        }
    }

    /** An error like {@code org.postgresql.util.PSQLException}. */
    public static final class PSQLException extends SQLException {
        private static final long serialVersionUID = 1L;

        PSQLException(String message) {
            super(message, "23505");
        }

        public Server getServerErrorMessage() {
            return new Server();
        }
    }

    private static String clean(String text) {
        return DriverText.clean(text, false, DriverText.Known.NOTHING);
    }

    @Test
    void theValuesOfTheRowLeaveTheTextOfPostgres() {
        String at = "\n\tat org.postgresql.core.v3.QueryExecutorImpl.receive(QueryExecutorImpl.java:1)";
        assertEquals(DUPLICATE, clean(DUPLICATE + "\n  Detail: " + DETAIL));
        assertEquals(DUPLICATE, Errors.message(new SQLException(DUPLICATE + "\n  Detail: " + DETAIL)), "any driver's error, before any redaction");
        assertEquals("PSQLException: " + DUPLICATE + at, clean("PSQLException: " + DUPLICATE + "\n  Detail: " + DETAIL + at));
        assertEquals("ERROR: bad\n  Hint: Try again.\n  Position: 12",
                clean("ERROR: bad\n  Detail: Failing row contains (1, ana@example.com).\n  Hint: Try again.\n  Position: 12\n  Where: PL/pgSQL function f(ana)"));
        assertEquals("could not execute statement [" + DUPLICATE + "] [insert into users (email) values (?)]",
                clean("could not execute statement [" + DUPLICATE + "\n  Detail: " + DETAIL + "] [insert into users (email) values (?)]"));
        for (String line : new String[] {"  Détail : ", "  Detalhe: ", "  詳細: ", "  详细：", "  Подробности: ", "  Szczegóły: "}) {
            assertEquals("x", clean("x\n" + line + "Chave (email)=(ana@example.com) já existe."), line);
        }
        // the app's own text with these words is the app's
        assertEquals("Order\nDetail: two boxes", clean("Order\nDetail: two boxes"));
        assertEquals("Order\n  Details: two boxes", clean("Order\n  Details: two boxes"));
    }

    @Test
    void theValuesOfTheRowLeaveTheOtherTexts() {
        assertEquals("Key (email)=([redacted]) already exists.", clean(DETAIL));
        assertEquals("a Key (a)=([redacted]) already exists. b Key (c)=([redacted]", clean("a Key (a)=(1) already exists. b Key (c)=(2"));
        assertEquals("Failing row contains ([redacted]).", clean("Failing row contains (1, ana, (x))."));
        assertEquals("Duplicate entry '[redacted]' for key 'users.email'", clean("Duplicate entry 'o'ana@example.com' for key 'users.email'"));
        assertEquals("Duplicate entry '[redacted]", clean("Duplicate entry 'x"), "without the end, the rest");
        assertEquals("Batch entry 0 [redacted] was aborted: ERROR", clean("Batch entry 0 insert into users values ('ana') was aborted: ERROR"));
        assertEquals("Batch entry 0 insert", clean("Batch entry 0 insert"), "without the end, it is not the driver's");
        assertEquals("Batch entry 0 [redacted]", DriverText.clean("Batch entry 0 insert", true, DriverText.Known.NOTHING), "cut in the middle, it is");
        assertEquals("Key (a) is good", clean("Key (a) is good"));
    }

    @Test
    void theSearchIsLinearInTheText() {
        for (String piece : new String[] {"Key (", "Key (a)=(", "\n  Detail: ", "Batch entry ", "Duplicate entry '", "\n ", "Failing row contains ("}) {
            String text = piece.repeat(200_000 / piece.length());
            long started = System.nanoTime();
            clean(text);
            assertTrue(System.nanoTime() - started < 500_000_000L, piece);
        }
    }

    @Test
    void theCodeAndTheNamesGoInTheEventTheLogAndNoValueOfTheRow() throws Exception {
        Client c = start(options());
        PSQLException error = new PSQLException(DUPLICATE + "\n  Detalle: " + DETAIL);
        RuntimeException wrapper = new RuntimeException("could not save; " + error.getMessage(), error);
        c.log("error", "not saved", Map.of("error", wrapper));
        c.log("error", error.getMessage(), null);
        c.captureError(wrapper, Map.of("error.table", "the app's"));
        assertTrue(c.flush(3000));
        Map<String, Object> event = ingest.errors().get(0);
        assertEquals(Map.of("error.code", "23505", "error.severity", "ERROR", "error.schema", "public", "error.table", "the app's",
                "error.constraint", "users_email_key"), event.get("extra"));
        Map<String, Object> field = (Map<String, Object>) ingest.items("/v1/logs").get(0).get("error");
        Map<String, Object> cause = (Map<String, Object>) field.get("cause");
        assertEquals("23505", cause.get("code"));
        assertEquals("users_email_key", cause.get("constraint"));
        for (FakeIngest.Received r : ingest.received) assertFalse(r.body.contains("ana@example.com"), r.body);
    }

    @Test
    void anotherDriverKeepsItsNumberAndTheStateApart() {
        Map<String, Object> mysql = ErrorDetails.of(new SQLException("Duplicate", "23000", 1062));
        assertEquals(Map.of("errno", 1062, "sqlState", "23000"), mysql);
        assertEquals(Map.of("code", "57014"), ErrorDetails.of(new SQLException("cancelled", "57014")));
        assertEquals(Map.of(), ErrorDetails.of(new SQLException("none")));
    }

    /** A client's error, with an enum and a status that is an object. */
    static final class HttpFailure extends RuntimeException {
        private static final long serialVersionUID = 1L;

        enum Kind { TIMEOUT }

        public Kind getErrorCode() {
            return Kind.TIMEOUT;
        }

        public Status getStatusCode() {
            return new Status();
        }

        public String getHostname() {
            return "h".repeat(300);
        }

        public Object getPort() {
            throw new IllegalStateException("broken");
        }
    }

    /** Spring's {@code HttpStatusCode}. */
    public static final class Status {
        public int value() {
            return 503;
        }
    }

    @Test
    void theErrorOfAnHttpClientSaysItsStatus() {
        Map<String, Object> got = ErrorDetails.of(new HttpFailure());
        assertEquals("TIMEOUT", got.get("code"));
        assertEquals(503, got.get("statusCode"));
        assertEquals(200, ((String) got.get("hostname")).length());
        assertNull(got.get("port"));
    }

    @Test
    void theErrorsInsideGoBeforeItAndTheNextOnesOfSqlToo() {
        SQLException batch = new SQLException("batch failed", "08006");
        batch.setNextException(new SQLException("row 1 failed", "23505"));
        batch.addSuppressed(new IllegalStateException("close failed too"));
        RuntimeException error = new RuntimeException("could not save", batch);
        List<Object> got = new ArrayList<>();
        for (Map<String, Object> v : Errors.exceptionValues(error)) got.add(v.get("value"));
        assertEquals(List.of("row 1 failed", "close failed too", "batch failed", "could not save"), got);
        assertEquals("08006", ErrorDetails.of(error).get("code"), "the cause, and not what failed after it");
        Map<String, Object> field = (Map<String, Object>) Errors.field(error).get("cause");
        assertEquals(2, ((List<Object>) field.get("errors")).size());
        // a cycle ends
        RuntimeException a = new RuntimeException("a");
        RuntimeException b = new RuntimeException("b", a);
        a.addSuppressed(b);
        assertEquals(2, Errors.exceptionValues(a).size());
        assertEquals("a", Errors.field(a).get("message"));
        for (int i = 0; i < 50; i++) a.addSuppressed(new RuntimeException("n" + i));
        assertEquals(Errors.MAX_VALUES, Errors.exceptionValues(a).size());
        assertEquals("a", Errors.exceptionValues(a).get(Errors.MAX_VALUES - 1).get("value"));
    }
}
