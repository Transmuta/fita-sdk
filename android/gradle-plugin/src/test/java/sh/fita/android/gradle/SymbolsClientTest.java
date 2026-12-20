package sh.fita.android.gradle;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.IOException;
import java.net.ServerSocket;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import sh.fita.android.gradle.FakeFita.Reply;

/** The upload to the symbols entry point, against a server on the machine itself. */
class SymbolsClientTest {
    static final String SECRET = "fita_br_sec_test1234567890";

    @TempDir Path tmp;
    FakeFita fita;
    final List<Long> slept = new ArrayList<>();

    @BeforeEach
    void start() throws Exception {
        fita = new FakeFita();
    }

    @AfterEach
    void stop() {
        fita.close();
    }

    SymbolsClient client(String key, String host) throws SymbolsException {
        return SymbolsClient.open(key, host, ms -> slept.add(ms));
    }

    String send(SymbolsClient c) throws Exception {
        Path file = Files.writeString(tmp.resolve("mapping.gz"), "body");
        Map<String, String> params = new LinkedHashMap<>();
        params.put("debug_id", "a1");
        params.put("release", "2.14.1+88 beta");
        params.put("empty", "");
        return c.send(file, params);
    }

    @Test
    void sendsWithTheKeyInTheHeaderAndTheParametersInTheUrl() throws Exception {
        assertEquals("ready", send(client(SECRET, fita.url() + "/")));
        FakeFita.Sent s = fita.sent.get(0);
        assertEquals("POST", s.method());
        assertEquals("/v1/symbols", s.path());
        assertEquals(Map.of("debug_id", "a1", "release", "2.14.1+88 beta"), s.query());
        assertEquals("Bearer " + SECRET, s.authorization());
        assertTrue(s.agent().startsWith("fita-sh-android-gradle/"), s.agent());
        assertEquals("body", new String(s.body(), "UTF-8"));
    }

    @Test
    void a202KeepsAskingUntilItIsReady() throws Exception {
        fita.replies.add(new Reply(202, "{\"id\":\"e1\",\"state\":\"processing\"}"));
        fita.replies.add(new Reply(200, "{\"id\":\"e1\",\"state\":\"processing\"}"));
        fita.replies.add(FakeFita.READY);
        assertEquals("ready", send(client(SECRET, fita.url())));
        assertEquals(List.of("/v1/symbols", "/v1/symbols/e1", "/v1/symbols/e1"), fita.sent.stream().map(FakeFita.Sent::path).toList());
        assertEquals(List.of(2000L, 2000L), slept);
    }

    @Test
    void a202ThatEndsBadlySaysTheMessage() throws Exception {
        fita.replies.add(new Reply(202, "{\"id\":\"e1\",\"state\":\"processing\"}"));
        fita.replies.add(new Reply(200, "{\"id\":\"e1\",\"state\":\"failed\",\"error\":{\"code\":\"not_a_mapping\",\"message\":\"not a mapping.txt\"}}"));
        SymbolsException e = assertThrows(SymbolsException.class, () -> send(client(SECRET, fita.url())));
        assertEquals("not_a_mapping", e.code());
        assertTrue(e.getMessage().contains("not a mapping.txt"), e.getMessage());
    }

    @Test
    void whatNeverFinishesDoesNotHoldTheBuild() throws Exception {
        for (int i = 0; i < 400; i++) fita.replies.add(new Reply(i == 0 ? 202 : 200, "{\"id\":\"e1\",\"state\":\"processing\"}"));
        assertEquals("processing", send(client(SECRET, fita.url())));
        assertEquals(5 * 60_000L, slept.stream().mapToLong(Long::longValue).sum());
    }

    @Test
    void a422SaysTheMessageAndIsNotRepeated() {
        fita.replies.add(new Reply(422, "{\"id\":\"e1\",\"state\":\"failed\",\"error\":{\"code\":\"no_symbols\",\"message\":\"no symbols\"}}"));
        SymbolsException e = assertThrows(SymbolsException.class, () -> send(client(SECRET, fita.url())));
        assertEquals("no_symbols", e.code());
        assertEquals(1, fita.sent.size());
        assertFalse(e.getMessage().contains(SECRET));
    }

    @Test
    void a401SaysFitasMessage() {
        fita.replies.add(new Reply(401, "{\"error\":{\"code\":\"invalid_key\",\"message\":\"the key does not exist\"}}"));
        SymbolsException e = assertThrows(SymbolsException.class, () -> send(client(SECRET, fita.url())));
        assertEquals("the key does not exist", e.getMessage());
        assertEquals(1, fita.sent.size());
    }

    @Test
    void a503WaitsForRetryAfterAndTriesUpTo3Times() throws Exception {
        fita.replies.add(new Reply(503, "", "7", null));
        assertEquals("ready", send(client(SECRET, fita.url())));
        assertEquals(List.of(7000L), slept);
        slept.clear();
        fita.sent.clear();
        for (int i = 0; i < 5; i++) fita.replies.add(new Reply(503, ""));
        assertThrows(SymbolsException.class, () -> send(client(SECRET, fita.url())));
        assertEquals(3, fita.sent.size());
        assertEquals(2, slept.size());
    }

    @Test
    void offlineItRetriesAndSaysWhatHappenedWithoutTheKey() throws Exception {
        int port;
        try (ServerSocket s = new ServerSocket(0)) {
            port = s.getLocalPort();
        }
        SymbolsException e = assertThrows(SymbolsException.class, () -> send(client(SECRET, "http://127.0.0.1:" + port)));
        assertEquals(2, slept.size());
        assertFalse(e.getMessage().contains(SECRET), e.getMessage());
    }

    @Test
    void doesNotFollowRedirects() throws Exception {
        try (FakeFita other = new FakeFita()) {
            fita.replies.add(new Reply(307, "", null, other.url() + "/v1/symbols"));
            assertThrows(SymbolsException.class, () -> send(client(SECRET, fita.url())));
            assertTrue(other.sent.isEmpty(), "the key does not go to another host");
            assertEquals(1, fita.sent.size());
        }
    }

    @Test
    void thePublicKeyAMalformedOneAndRemoteHttpAreRejectedBeforeSending() throws Exception {
        for (String key : new String[] {"fita_br_pub_test1234567890", "fita_br_api_test1234567890", "x"}) {
            SymbolsException e = assertThrows(SymbolsException.class, () -> client(key, fita.url()));
            assertFalse(e.getMessage().contains(key + " "), e.getMessage());
        }
        assertThrows(SymbolsException.class, () -> client(SECRET, "http://fita.example.com"));
        assertTrue(fita.sent.isEmpty());
        assertEquals("https://in-br.fita.sh", client(SECRET, null).host());
    }

    @Test
    void aFileLargerThanTheCapDoesNotGo() throws IOException {
        Path big = tmp.resolve("large");
        try (java.io.RandomAccessFile f = new java.io.RandomAccessFile(big.toFile(), "rw")) {
            f.setLength(SymbolsClient.MAX_BYTES + 1);
        }
        SymbolsException e = assertThrows(SymbolsException.class, () -> client(SECRET, fita.url()).send(big, Map.of()));
        assertTrue(e.getMessage().contains("sentry-cli"), e.getMessage());
        assertTrue(fita.sent.isEmpty());
    }
}
