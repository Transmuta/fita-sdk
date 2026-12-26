package sh.fita.logback;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.LoggerContext;
import ch.qos.logback.classic.joran.JoranConfigurator;
import ch.qos.logback.core.Appender;
import java.io.ByteArrayInputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.MethodOrderer;
import org.junit.jupiter.api.Order;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.TestMethodOrder;
import org.slf4j.LoggerFactory;
import org.slf4j.MDC;
import org.slf4j.bridge.SLF4JBridgeHandler;
import sh.fita.FakeIngest;
import sh.fita.Fita;
import sh.fita.FitaOptions;

/** The appender against the real Logback and a fake ingest, through the global SDK (one per JVM). */
@SuppressWarnings("unchecked")
@TestMethodOrder(MethodOrderer.OrderAnnotation.class)
class FitaAppenderTest {
    static FakeIngest ingest;
    static LoggerContext context;
    final org.slf4j.Logger log = LoggerFactory.getLogger("app.Orders");

    @BeforeAll
    static void start() throws Exception {
        ingest = new FakeIngest();
        Fita.init(new FitaOptions().key("fita_br_sec_test1234567890").host(ingest.url).logLevel("debug")
                .flushOnExit(false).captureUncaught(false).service("shop"));
        context = (LoggerContext) LoggerFactory.getILoggerFactory();
    }

    @AfterAll
    static void stop() {
        Fita.close(1000);
        ingest.close();
    }

    @BeforeEach
    void clean() {
        Fita.flush(3000);
        synchronized (ingest.received) {
            ingest.received.clear();
        }
    }

    static List<Map<String, Object>> logs() throws Exception {
        Fita.flush(3000);
        return ingest.items("/v1/logs");
    }

    static List<String> messages() throws Exception {
        List<String> out = new ArrayList<>();
        for (Map<String, Object> l : logs()) out.add((String) l.get("message"));
        return out;
    }

    static int fitaAppenders() {
        int n = 0;
        for (Logger logger : context.getLoggerList()) {
            for (Iterator<Appender<ch.qos.logback.classic.spi.ILoggingEvent>> it = logger.iteratorForAppenders(); it.hasNext(); ) {
                if (it.next() instanceof FitaAppender) n++;
            }
        }
        return n;
    }

    @Test
    @Order(1)
    void installPutsOneAppenderOnTheRoot() {
        assertTrue(FitaAppender.install());
        assertFalse(FitaAppender.install(), "the second time, it does not add another");
        assertEquals(1, fitaAppenders());
        context.getLogger(Logger.ROOT_LOGGER_NAME).setLevel(ch.qos.logback.classic.Level.TRACE);
    }

    @Test
    @Order(2)
    void aJsonLineBecomesTheLogItDescribesAndALaterStepOfTheRequest() throws Exception {
        org.slf4j.MDC.put("tenant", "t1");
        Fita.withUser("ana", () -> {
            log.info("{\"level\":\"error\",\"message\":\"payment refused\",\"order\":7,\"password\":\"s3cret\"}");
            log.info("{\"order\":8}");
            Fita.captureError(new IllegalStateException("x"));
        });
        org.slf4j.MDC.remove("tenant");
        Map<String, Object> refused = logs().get(0);
        assertEquals("payment refused", refused.get("message"));
        assertEquals("error", refused.get("level"));
        assertEquals(7L, ((Number) refused.get("order")).longValue());
        assertEquals("[redacted]", refused.get("password"));
        assertEquals("t1", refused.get("tenant"), "the MDC goes too");
        assertEquals("app.Orders", refused.get("logger"));
        assertEquals("info", logs().get(1).get("level"), "without a level of its own, the logger's");
        assertTrue(ingest.errors().get(0).get("breadcrumbs").toString().contains("payment refused"));
    }

    /** The toString of an app class with the password, like Lombok's. */
    static final class User {
        @Override
        public String toString() {
            return "User(senha=s3cret, id=7)";
        }
    }

    @Test
    @Order(2)
    void thePasswordOfAnObjectInTheMessageDoesNotLeave() throws Exception {
        log.info("login {}", new User());
        log.info(String.valueOf(new User()));
        log.info("login {}", Map.of("senha", "s3cret"));
        log.atInfo().addKeyValue("body", new User()).setCause(new IllegalStateException("failed " + new User())).log("{\"senha\":\"s3cret\"}");
        assertEquals(List.of("login User(senha=[redacted], id=7)", "User(senha=[redacted], id=7)", "login {senha=[redacted]}",
                "{\"senha\":\"[redacted]\"}"), messages());
        for (FakeIngest.Received r : ingest.at("/v1/logs")) assertFalse(r.body.contains("s3cret"), r.body);
    }

    @Test
    @Order(2)
    void theLogGoesWithMdcPairsLoggerErrorAndThePerson() throws Exception {
        MDC.put("order", "88231");
        MDC.put("senha", "must-not-leak");
        try {
            Fita.withUser("u_4932", () -> log.atWarn().addKeyValue("attempt", 3).setCause(new IllegalStateException("gateway down"))
                    .log("order {} late", 88231));
        } finally {
            MDC.clear();
        }
        Map<String, Object> l = logs().get(0);
        assertEquals("order 88231 late", l.get("message"));
        assertEquals("warn", l.get("level"));
        assertEquals("app.Orders", l.get("logger"));
        assertEquals("shop", l.get("service"));
        assertEquals("u_4932", l.get("user_id"));
        assertEquals("88231", l.get("order"));
        assertEquals("[redacted]", l.get("senha"));
        assertEquals(3L, l.get("attempt"));
        Map<String, Object> error = (Map<String, Object>) l.get("error");
        assertEquals("IllegalStateException", error.get("name"));
        assertEquals("gateway down", error.get("message"));
        assertTrue(((String) l.get("dt")).endsWith("Z"));
    }

    @Test
    @Order(3)
    void theLevelsAreTheFitaOnesAndTheSdkLoggerStaysOut() throws Exception {
        log.trace("tracing");
        log.debug("debugging");
        log.info("information");
        log.error("failure");
        LoggerFactory.getLogger("sh.fita.anything").warn("from the SDK itself");
        List<String> levels = new ArrayList<>();
        for (Map<String, Object> l : logs()) levels.add(l.get("level") + " " + l.get("message"));
        assertEquals(List.of("debug tracing", "debug debugging", "info information", "error failure"), levels);
        assertEquals("debug", FitaAppender.level(ch.qos.logback.classic.Level.TRACE));
        assertNull(FitaAppender.level(ch.qos.logback.classic.Level.OFF));
    }

    @Test
    @Order(3)
    void theMessageBuiltFromMdcOrPairsDoesNotLeakASecretField() throws Exception {
        MDC.put("senha", "s3gr3d0");
        try {
            log.info("login with {}", "s3gr3d0");
        } finally {
            MDC.clear();
        }
        log.atInfo().addKeyValue("token", "tk-777").log("token {} accepted", "tk-777");
        List<String> got = messages();
        assertEquals(List.of("login with [redacted]", "token [redacted] accepted"), got);
    }

    @Test
    @Order(4)
    void whatTheAppWritesByJulGoesOnceWithTheJulToSlf4jBridge() throws Exception {
        // Fita's JUL bridge is on (the default); with jul-to-slf4j at the root, the JUL log arrives through Logback
        SLF4JBridgeHandler.install();
        try {
            java.util.logging.Logger.getLogger("app.jul").warning("through JUL");
        } finally {
            SLF4JBridgeHandler.uninstall();
        }
        List<Map<String, Object>> all = logs();
        assertEquals(1, all.size(), all.toString());
        assertEquals("app.jul", all.get(0).get("logger"));
    }

    @Test
    @Order(5)
    void aResetOfLogbackPutsTheAppenderBack() throws Exception {
        context.reset();
        assertEquals(1, fitaAppenders(), "the reset (Spring Boot's reconfiguration, the scan) does not remove Fita");
        log.info("after the reset");
        assertEquals(List.of("after the reset"), messages());
    }

    @Test
    @Order(6)
    void anAppenderInTheAppXmlWinsAndTheLogDoesNotGoTwice() throws Exception {
        context.reset();
        JoranConfigurator joran = new JoranConfigurator();
        joran.setContext(context);
        String xml = "<configuration><appender name='MINE' class='sh.fita.logback.FitaAppender'><mdc>false</mdc></appender>"
                + "<root level='INFO'><appender-ref ref='MINE'/></root></configuration>";
        joran.doConfigure(new ByteArrayInputStream(xml.getBytes(StandardCharsets.UTF_8)));
        assertEquals(2, fitaAppenders(), "the one from the reset and the one from the XML");
        MDC.put("order", "1");
        try {
            log.info("only once");
        } finally {
            MDC.clear();
        }
        List<Map<String, Object>> all = logs();
        assertEquals(1, all.size(), all.toString());
        assertNull(all.get(0).get("order"), "the XML said <mdc>false</mdc>");
        assertFalse(FitaAppender.install());
    }

    @Test
    @Order(7)
    void aDefectNeverReachesTheLog() {
        FitaAppender a = new FitaAppender();
        a.setContext(context);
        a.start();
        a.start();
        a.doAppend(null);
        a.stop();
        a.stop();
    }
}
