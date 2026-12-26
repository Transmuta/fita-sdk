package sh.fita.log4j2;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.apache.logging.log4j.Level;
import org.apache.logging.log4j.LogManager;
import org.apache.logging.log4j.Logger;
import org.apache.logging.log4j.ThreadContext;
import org.apache.logging.log4j.core.Appender;
import org.apache.logging.log4j.core.LoggerContext;
import org.apache.logging.log4j.core.config.Configuration;
import org.apache.logging.log4j.core.config.ConfigurationSource;
import org.apache.logging.log4j.core.config.Configurator;
import org.apache.logging.log4j.core.config.LoggerConfig;
import org.apache.logging.log4j.core.config.xml.XmlConfiguration;
import org.apache.logging.log4j.core.impl.Log4jLogEvent;
import org.apache.logging.log4j.message.ObjectMessage;
import org.apache.logging.log4j.message.StringMapMessage;
import org.apache.logging.log4j.message.StructuredDataMessage;
import org.apache.logging.log4j.util.SortedArrayStringMap;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.MethodOrderer;
import org.junit.jupiter.api.Order;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.TestMethodOrder;
import sh.fita.FakeIngest;
import sh.fita.Fita;
import sh.fita.FitaOptions;

/** The appender against the real Log4j2 and a fake ingest, through the global SDK (one per JVM). */
@SuppressWarnings("unchecked")
@TestMethodOrder(MethodOrderer.OrderAnnotation.class)
class FitaAppenderTest {
    static FakeIngest ingest;
    static LoggerContext context;
    final Logger log = LogManager.getLogger("app.Orders");

    @BeforeAll
    static void start() throws Exception {
        ingest = new FakeIngest();
        Fita.init(new FitaOptions().key("fita_br_sec_test1234567890").host(ingest.url).logLevel("debug").julBridge(false)
                .flushOnExit(false).captureUncaught(false).service("shop"));
        context = (LoggerContext) LogManager.getContext(false);
        Configurator.setRootLevel(Level.ALL);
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

    static int fitaAppenders() {
        int n = 0;
        Configuration config = context.getConfiguration();
        for (LoggerConfig lc : config.getLoggers().values()) {
            for (Appender a : lc.getAppenders().values()) if (a instanceof FitaAppender) n++;
        }
        for (Appender a : config.getRootLogger().getAppenders().values()) if (a instanceof FitaAppender) n++;
        return n;
    }

    @Test
    @Order(1)
    void installPutsOneAppenderOnTheRoot() {
        assertTrue(FitaAppender.install());
        assertFalse(FitaAppender.install());
        assertEquals(1, fitaAppenders());
    }

    @Test
    @Order(2)
    void aJsonLineBecomesTheLogItDescribesAndALaterStepOfTheRequest() throws Exception {
        org.apache.logging.log4j.ThreadContext.put("tenant", "t1");
        Fita.withUser("ana", () -> {
            log.info("{\"level\":\"error\",\"message\":\"payment refused\",\"order\":7,\"password\":\"s3cret\"}");
            log.info("{\"order\":8}");
            Fita.captureError(new IllegalStateException("x"));
        });
        org.apache.logging.log4j.ThreadContext.remove("tenant");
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
        log.info(new User()); // the ObjectMessage
        log.info(Map.of("senha", "s3cret"));
        log.info(new ObjectMessage(new User()));
        log.info("login {}", new User());
        log.info(new StringMapMessage().with("body", new User().toString()).with("senha", "s3cret"));
        log.error("{\"senha\":\"s3cret\"}", new IllegalStateException("failed " + new User()));
        List<Map<String, Object>> logs = logs();
        assertEquals(6, logs.size());
        assertEquals("User(senha=[redacted], id=7)", logs.get(0).get("message"));
        assertEquals("{senha=[redacted]}", logs.get(1).get("message"));
        for (FakeIngest.Received r : ingest.at("/v1/logs")) assertFalse(r.body.contains("s3cret"), r.body);
    }

    @Test
    @Order(2)
    void theLogGoesWithThreadContextMapMessageErrorAndThePerson() throws Exception {
        ThreadContext.put("order", "88231");
        ThreadContext.put("token", "must-not-leak");
        try {
            Fita.withUser("u_4932", () -> log.warn("order {} late", 88231, new IllegalStateException("gateway down")));
            log.info(new StringMapMessage().with("attempt", "3").with("message", "x"));
        } finally {
            ThreadContext.clearMap();
        }
        List<Map<String, Object>> all = logs();
        Map<String, Object> l = all.get(0);
        assertEquals("order 88231 late", l.get("message"));
        assertEquals("warn", l.get("level"));
        assertEquals("app.Orders", l.get("logger"));
        assertEquals("u_4932", l.get("user_id"));
        assertEquals("88231", l.get("order"));
        assertEquals("[redacted]", l.get("token"));
        assertEquals("gateway down", ((Map<String, Object>) l.get("error")).get("message"));
        assertEquals("3", all.get(1).get("attempt"));
    }

    @Test
    @Order(3)
    void theLevelsAreTheFitaOnesAndTheSdkLoggerStaysOut() throws Exception {
        log.trace("tracing");
        log.info("information");
        log.fatal("fatal");
        LogManager.getLogger("sh.fita.anything").warn("from the SDK itself");
        List<String> levels = new ArrayList<>();
        for (Map<String, Object> l : logs()) levels.add(l.get("level") + " " + l.get("message"));
        assertEquals(List.of("debug tracing", "info information", "error fatal"), levels);
        assertNull(FitaAppender.level(Level.OFF));
    }

    @Test
    @Order(3)
    void theMessageBuiltFromThreadContextOrAMapMessageDoesNotLeakASecretField() throws Exception {
        ThreadContext.put("senha", "s3gr3d0");
        try {
            log.info("login with {}", "s3gr3d0");
        } finally {
            ThreadContext.clearMap();
        }
        // without a format, the MapMessage becomes the text senha="..." (the named parameters)
        log.info(new StringMapMessage().with("password", "p4ss-123").with("order", "1"));
        List<String> got = new ArrayList<>();
        for (Map<String, Object> l : logs()) got.add((String) l.get("message"));
        assertEquals("login with [redacted]", got.get(0));
        assertTrue(!got.get(1).contains("p4ss-123") && got.get(1).contains("[redacted]"), got.get(1));
    }

    @Test
    @Order(3)
    void theMessageOfItsOwnGoesAloneAndTheUnreadableOneGoesWithTheFields() throws Exception {
        StructuredDataMessage own = new StructuredDataMessage("purchase", "order paid", "audit");
        own.with("order", "7");
        log.info(own);
        Object broken = new Object() {
            @Override
            public String toString() {
                throw new IllegalStateException("the database session is already closed");
            }
        };
        // straight to the appender: before it, Log4j2 itself would throw the error into the app, with or without Fita
        FitaAppender a = FitaAppender.createAppender("direct", null);
        a.append(Log4jLogEvent.newBuilder().setLoggerName("app").setLevel(Level.INFO).setMessage(new ObjectMessage(broken))
                .setContextData(new SortedArrayStringMap(Map.of("order", "8"))).build());
        List<Map<String, Object>> all = logs();
        assertEquals("order paid", all.get(0).get("message"));
        assertEquals("7", all.get(0).get("order"));
        assertEquals("[unreadable]", all.get(1).get("message"));
        assertEquals("8", all.get(1).get("order"));
    }

    @Test
    @Order(4)
    void aNewConfigurationPutsTheAppenderBack() throws Exception {
        context.reconfigure();
        Configurator.setRootLevel(Level.ALL);
        assertEquals(1, fitaAppenders());
        log.info("after the change");
        assertEquals("after the change", logs().get(0).get("message"));
    }

    @Test
    @Order(5)
    void anAppenderInTheAppXmlWinsAndTheLogDoesNotGoTwice() throws Exception {
        String xml = "<Configuration packages='sh.fita.log4j2'><Appenders><Fita name='MINE'/></Appenders>"
                + "<Loggers><Root level='info'><AppenderRef ref='MINE'/></Root></Loggers></Configuration>";
        ConfigurationSource source = new ConfigurationSource(new java.io.ByteArrayInputStream(xml.getBytes(java.nio.charset.StandardCharsets.UTF_8)));
        context.reconfigure(new XmlConfiguration(context, source));
        assertTrue(fitaAppenders() >= 1);
        log.info("only once");
        List<Map<String, Object>> all = logs();
        assertEquals(1, all.size(), all.toString());
        assertFalse(FitaAppender.install());
    }

    @Test
    @Order(6)
    void anAppenderOnOneLoggerOnlyIsAlsoTheOneOfTheApp() {
        Configuration config = context.getConfiguration();
        LoggerConfig one = new LoggerConfig("app.only", Level.INFO, false);
        FitaAppender mine = FitaAppender.createAppender("ONLY", null);
        one.addAppender(mine, null, null);
        config.addLogger("app.only", one);
        config.getRootLogger().removeAppender("MINE");
        config.getAppenders().remove("MINE"); // the XML from the previous test
        assertFalse(FitaAppender.install());
        config.removeLogger("app.only");
        assertTrue(FitaAppender.install(), "with none, it adds its own");
    }

    @Test
    @Order(7)
    void theAppenderWithoutANameIsFitaAndItsStartAndStopCountOnce() {
        FitaAppender a = FitaAppender.createAppender(null, null);
        assertEquals(FitaAppender.NAME, a.getName());
        assertEquals("OTHER", FitaAppender.createAppender("OTHER", null).getName());
        a.start();
        a.start();
        a.append(null); // it must not throw
        a.stop();
        a.stop();
        assertTrue(a.isStopped());
    }
}
