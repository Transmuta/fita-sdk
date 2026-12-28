package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNotSame;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CancellationException;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.CompletionStage;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;
import java.util.stream.Stream;
import org.junit.jupiter.api.Test;

/** What goes with a request: the user and what is known of them, the fields, the steps, the route and the device. */
@SuppressWarnings("unchecked")
class RequestTest extends WithClient {
    static List<Map<String, Object>> steps(Map<String, Object> event) {
        Map<String, Object> crumbs = (Map<String, Object>) event.get("breadcrumbs");
        return crumbs == null ? List.of() : (List<Map<String, Object>>) crumbs.get("values");
    }

    static List<Object> messages(Map<String, Object> event) {
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> s : steps(event)) out.add(s.get("message"));
        return out;
    }

    static <T> T run(Runnable body) {
        body.run();
        return null;
    }

    @Test
    void theFieldsGoInEveryLogAndErrorInsideAndTheClosestWins() throws Exception {
        Client c = start(options());
        c.withFields(Map.of("order", 7, "gateway", "pix"), () -> c.withFields(Map.of("gateway", "card", "service", "x"), () -> run(() -> {
            c.log("info", "inside", Map.of("order", 8));
            c.captureError(new IllegalStateException("a"), Map.of("attempt", 2));
        })));
        c.log("info", "outside", null);
        assertTrue(c.flush(3000));
        Map<String, Object> log = ingest.items("/v1/logs").get(0);
        assertEquals(8L, log.get("order"));
        assertEquals("card", log.get("gateway"));
        assertEquals("checkout", log.get("service"), "the SDK's names are not the app's");
        assertFalse(ingest.items("/v1/logs").get(1).containsKey("order"));
        assertEquals(Map.of("order", 7L, "gateway", "card", "service", "x", "attempt", 2L), ingest.errors().get(0).get("extra"));
    }

    @Test
    void theCopyOfAnErrorIsStillOfTheBlockTheFirstOneCameOutOf() throws Exception {
        Client c = start(options());
        IllegalStateException copy = assertThrows(IllegalStateException.class, () -> c.withUser("ana", null, () -> {
            try {
                return c.withFields(Map.of("order", 7), () -> {
                    throw new IllegalStateException("refused");
                });
            } catch (IllegalStateException first) {
                throw new IllegalStateException("refused", first); // as a coroutine does at each withContext
            }
        }));
        c.captureError(copy, null);
        assertTrue(c.flush(3000));
        assertEquals(Map.of("order", 7L), ingest.errors().get(0).get("extra"));
        assertEquals(Map.of("id", "ana"), ingest.errors().get(0).get("user"));
    }

    @Test
    void theStepsAreOfTheRequestAndNeverOfTheProcess() throws Exception {
        Client c = start(options());
        c.log("info", "outside a request, no step", null);
        c.captureError(new IllegalStateException("outside"), null);
        for (String who : new String[] {"ana", "bia"}) {
            c.withUser(who, null, () -> run(() -> {
                c.log("warn", who + " opened\n the   cart token=abc123", Map.of("password", "x"));
                c.captureError(new IllegalStateException(who), null);
            }));
        }
        assertTrue(c.flush(3000));
        Map<Object, Map<String, Object>> byUser = new java.util.HashMap<>();
        for (Map<String, Object> e : ingest.errors()) {
            byUser.put(e.get("user") == null ? "nobody" : ((Map<String, Object>) e.get("user")).get("id"), e);
        }
        assertEquals(List.of(), steps(byUser.get("nobody")));
        assertEquals(List.of("ana opened the cart token=[redacted]"), messages(byUser.get("ana")));
        assertEquals(List.of("bia opened the cart token=[redacted]"), messages(byUser.get("bia")));
        Map<String, Object> step = steps(byUser.get("ana")).get(0);
        assertEquals("warning", step.get("level"));
        assertEquals("log", step.get("category"));
        assertFalse(step.containsKey("data"), "the step has no fields");
    }

    @Test
    void theStepsKeepTheLastFiftyAndTheOptionTurnsThemOff() throws Exception {
        Client c = start(options());
        c.withUser("u_1", null, () -> run(() -> {
            for (int i = 0; i < 60; i++) c.log("info", "step " + i, null);
            c.captureError(new IllegalStateException("a"), null);
        }));
        c.close(3000);
        List<Object> got = messages(ingest.errors().get(0));
        assertEquals(50, got.size());
        assertEquals("step 10", got.get(0));
        Client off = start(options().breadcrumbs(false));
        off.withUser("u_1", null, () -> run(() -> {
            off.log("info", "x", null);
            off.captureError(new IllegalStateException("b"), null);
        }));
        off.flush(3000);
        assertEquals(List.of(), steps(ingest.errors().get(1)));
    }

    @Test
    void theErrorTakesItsUserFieldsAndStepsOutOfTheBlock() throws Exception {
        Client c = start(options());
        IllegalStateException boom = new IllegalStateException("boom");
        assertSame(boom, assertThrows(IllegalStateException.class, () -> c.withUser("u_1", null, () -> c.withFields(Map.of("order", 7), () -> {
            c.log("info", "charging", null);
            throw boom;
        }))));
        // the framework's handler, outside, and with the error inside another
        c.captureUnhandled(new RuntimeException("wrapper", boom), "spring", null, "POST", "/orders/{id}");
        c.flush(3000);
        Map<String, Object> event = ingest.errors().get(0);
        assertEquals(Map.of("id", "u_1"), event.get("user"));
        assertEquals(7L, ((Map<String, Object>) event.get("extra")).get("order"));
        assertEquals(List.of("charging"), messages(event));
        assertEquals(Map.of("method", "POST", "url", "/orders/{id}"), event.get("request"));
    }

    @Test
    void aFutureThatFailsLaterStillHasTheUserAndTheFields() throws Exception {
        Client c = start(options());
        CompletableFuture<String> work = new CompletableFuture<>();
        CompletableFuture<String> got = c.withUser("u_1", null, () -> c.withFields(Map.of("order", 7), () -> work));
        CompletableFuture<Void> after = got.handle((v, e) -> {
            c.captureUnhandled(e, "async", null);
            return null;
        });
        Thread t = new Thread(() -> work.completeExceptionally(new IllegalStateException("late")));
        t.start();
        after.join();
        t.join();
        c.flush(3000);
        Map<String, Object> event = ingest.errors().get(0);
        assertEquals(Map.of("id", "u_1"), event.get("user"));
        assertEquals(7L, ((Map<String, Object>) event.get("extra")).get("order"));
        assertNull(c.people().request(), "the thread that made it went back to outside");
    }

    /** The app's future ended in another thread, which has not come to this one yet. */
    @Test
    void aFutureIsDoneWhenItsCancelReturns() throws Exception {
        CompletableFuture<String> source = new CompletableFuture<>();
        CountDownLatch ending = new CountDownLatch(1);
        CountDownLatch go = new CountDownLatch(1);
        CompletableFuture<String> given = Following.mirror(source, (value, error) -> {
            ending.countDown();
            await(go);
        });
        Thread other = new Thread(() -> source.cancel(true));
        other.start();
        await(ending);
        boolean cancelled = given.cancel(true);
        boolean done = given.isDone();
        go.countDown();
        other.join();
        assertTrue(cancelled && done);
        assertTrue(given.isCancelled());
    }

    private static void await(CountDownLatch latch) {
        try {
            assertTrue(latch.await(10, TimeUnit.SECONDS));
        } catch (InterruptedException e) {
            throw new AssertionError(e);
        }
    }

    @Test
    void theFutureTheAppGetsBehavesLikeItsOwn() throws Exception {
        List<String> order = new ArrayList<>();
        CompletableFuture<String> source = new CompletableFuture<>();
        CompletableFuture<String> got = Following.follow(source, e -> order.add("ended " + e));
        got.thenAccept(v -> order.add("app " + v));
        source.complete("x");
        assertEquals(List.of("ended null", "app x"), order);
        assertEquals("x", got.join());

        IllegalStateException boom = new IllegalStateException("boom");
        CompletableFuture<String> failed = Following.follow(CompletableFuture.failedFuture(boom), e -> assertSame(boom, e));
        assertSame(boom, assertThrows(CompletionException.class, failed::join).getCause());

        // cancelling or completing it reaches the app's
        CompletableFuture<String> running = new CompletableFuture<>();
        assertTrue(Following.follow(running, e -> {}).cancel(true));
        assertTrue(running.isCancelled());
        CompletableFuture<String> early = new CompletableFuture<>();
        assertTrue(Following.follow(early, e -> {}).complete("app"));
        assertEquals("app", early.join());
        CompletableFuture<String> broken = new CompletableFuture<>();
        assertTrue(Following.follow(broken, e -> {}).completeExceptionally(boom));
        assertTrue(broken.isCompletedExceptionally());
        assertNotSame(Following.follow(early, e -> {}).thenApply(v -> v).getClass(), Following.follow(early, e -> {}).getClass());

        // one of another library is the same object
        CompletionStage<String> stage = early.minimalCompletionStage();
        boolean[] seen = new boolean[1];
        assertSame(stage, Following.follow(stage, e -> seen[0] = true));
        assertTrue(seen[0]);
    }

    @Test
    void theContextGoesToAPoolThreadAndLeavesIt() throws Exception {
        Client c = start(options());
        ExecutorService pool = Executors.newFixedThreadPool(1);
        try {
            People.Carried carried = c.withUser("u_1", Map.of("email", "ana@example.com"), () -> c.withFields(Map.of("order", 7), () -> c.people().carry()));
            assertThrows(Exception.class, () -> pool.submit(() -> carried.call(() -> {
                c.log("info", "in the pool", null);
                throw new java.io.IOException("disk");
            })).get());
            pool.submit(() -> c.log("info", "another request", null)).get();
            c.flush(3000);
            List<Map<String, Object>> logs = ingest.items("/v1/logs");
            assertEquals("u_1", logs.get(0).get("user_id"));
            assertEquals(7L, logs.get(0).get("order"));
            assertFalse(logs.get(1).containsKey("user_id"));
            assertFalse(logs.get(1).containsKey("order"));
        } finally {
            pool.shutdownNow();
        }
    }

    @Test
    void theTraitsDecideFlagsAndOnlyWhatTheAppChoseIsKept() throws Exception {
        Client c = start(options().keepProperties("plan"));
        c.withUser("u_1", Map.of("email", "ana@example.com", "properties", Map.of("plan", "pro", "phone", "11")), () -> run(() -> {
            c.identify("u_1", Map.of("name", "Ana", "properties", Map.of("seats", 3)));
            c.identify("u_1", Map.of("properties", Map.of("plan", "max", "phone", "11")));
            assertEquals(Map.of("plan", "max", "seats", 3, "phone", "11"), c.people().current().user().get("properties"));
            c.captureError(new IllegalStateException("a"), null);
        }));
        c.identify(" ", null);
        c.identify("null", null);
        assertTrue(warnings().contains("identify needs the user's id"));
        c.flush(3000);
        assertEquals(Map.of("id", "u_1", "email", "ana@example.com"), ingest.errors().get(0).get("user"));
        List<Map<String, Object>> events = ingest.items("/v1/events");
        assertEquals(2, events.size());
        assertEquals(Map.of(), events.get(0).get("traits"), "the name is never sent");
        assertEquals(Map.of("properties", Map.of("plan", "max")), events.get(1).get("traits"));
    }

    @Test
    void nobodySignedInIsNobody() throws Exception {
        Client c = start(options());
        for (String id : new String[] {null, "", " ", "null", "undefined", "NaN"}) c.withUser(id, null, () -> run(() -> c.log("info", "x", null)));
        c.withUser("u_1", null, () -> c.withUser("null", null, () -> run(() -> c.log("info", "inside", null))));
        c.flush(3000);
        List<Map<String, Object>> logs = ingest.items("/v1/logs");
        for (Map<String, Object> l : logs.subList(0, 6)) assertFalse(l.containsKey("user_id"), l.toString());
        assertEquals("u_1", logs.get(6).get("user_id"));
    }

    @Test
    void aRequestGivesItsRouteToTheEventsAndItsDeviceToTheFlags() throws Exception {
        Client c = start(options());
        String[] route = new String[1];
        People.State before = c.people().open("Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X)", () -> route[0]);
        c.track("early", null);
        route[0] = "/orders/{id}";
        c.track("paid", null);
        assertEquals("mobile", c.people().request().device);
        c.people().leave(before);
        c.track("later", null);
        c.flush(3000);
        List<Map<String, Object>> events = ingest.items("/v1/events");
        assertNull(events.get(0).get("path"));
        assertEquals("/orders/{id}", events.get(1).get("path"));
        assertNull(events.get(2).get("path"));
    }

    @Test
    void theOutgoingCallBecomesAStepWithoutItsQuery() throws Exception {
        Client c = start(options());
        HttpClient http = new SteppingHttpClient(HttpClient.newHttpClient(), c);
        HttpRequest ok = HttpRequest.newBuilder(URI.create(ingest.url.replace("127.0.0.1", "localhost") + "/v1/pay/7?token=abc")).build();
        HttpRequest down = HttpRequest.newBuilder(URI.create("http://localhost:1/x")).build();
        c.withUser("u_1", null, () -> run(() -> {
            try {
                assertEquals(202, http.send(ok, HttpResponse.BodyHandlers.ofString()).statusCode());
                assertThrows(java.io.IOException.class, () -> http.send(down, HttpResponse.BodyHandlers.ofString()));
                http.sendAsync(ok, HttpResponse.BodyHandlers.ofString()).join();
                // the SDK's own address is not a step of the app
                http.send(HttpRequest.newBuilder(URI.create(ingest.url + "/v1/x")).build(), HttpResponse.BodyHandlers.discarding());
            } catch (Exception e) {
                throw new AssertionError(e);
            }
            c.captureError(new IllegalStateException("a"), null);
        }));
        http.send(ok, HttpResponse.BodyHandlers.discarding()); // outside a request, no step
        c.flush(3000);
        List<Map<String, Object>> steps = steps(ingest.errors().get(0));
        String url = ingest.url.replace("127.0.0.1", "localhost") + "/v1/pay/7";
        assertEquals(3, steps.size(), steps.toString());
        assertEquals(Map.of("method", "GET", "url", url, "status_code", 202L), steps.get(0).get("data"));
        assertEquals(Map.of("method", "GET", "url", "http://localhost:1/x"), steps.get(1).get("data"));
        assertEquals("http", steps.get(2).get("type"));
        assertSame(http, Fita.wrap(http));
        assertNull(Fita.wrap((HttpClient) null));
    }

    @Test
    void theStepOfAnAsyncCallComesBeforeWhatTheAppDoesWithTheAnswer() throws Exception {
        Client c = start(options());
        HttpClient http = new SteppingHttpClient(HttpClient.newHttpClient(), c);
        HttpRequest request = HttpRequest.newBuilder(URI.create(ingest.url.replace("127.0.0.1", "localhost") + "/pay")).build();
        c.withUser("u_1", null, () -> {
            ingest.delayMs = 800; // the app chains, and gives up, before the answer
            People.Carried carried = c.people().carry();
            CompletableFuture<Void> all = http.sendAsync(request, HttpResponse.BodyHandlers.discarding()).thenAccept(answer -> {
                try {
                    carried.call(() -> c.captureError(new IllegalStateException("answered " + answer.statusCode()), null));
                } catch (Exception e) {
                    throw new AssertionError(e);
                }
            });
            all.join();
            ingest.delayMs = 60_000; // no answer before the cancel, however slow the machine
            CompletableFuture<?> given = http.sendAsync(request, HttpResponse.BodyHandlers.discarding());
            assertTrue(given.cancel(true));
            assertTrue(given.isDone());
            // from Java 16 on, the client may end the call itself first, and the cancellation comes as a cause
            Exception end = assertThrows(Exception.class, given::get);
            assertTrue(end instanceof CancellationException || end.getCause() instanceof CancellationException, end.toString());
            return null;
        });
        ingest.delayMs = 0;
        c.flush(3000);
        assertEquals(1, steps(ingest.errors().get(0)).size());
    }

    @Test
    void theWrappedHttpClientIsTheAppsOwnInTheRest() throws Exception {
        HttpClient inner = HttpClient.newBuilder().connectTimeout(java.time.Duration.ofSeconds(3)).followRedirects(HttpClient.Redirect.NORMAL).build();
        SteppingHttpClient http = new SteppingHttpClient(inner, start(options()));
        assertEquals(inner.connectTimeout(), http.connectTimeout());
        assertEquals(inner.followRedirects(), http.followRedirects());
        assertEquals(inner.version(), http.version());
        assertEquals(inner.cookieHandler(), http.cookieHandler());
        assertEquals(inner.proxy(), http.proxy());
        assertEquals(inner.authenticator(), http.authenticator());
        assertEquals(inner.executor(), http.executor());
        assertSame(inner.sslContext(), http.sslContext());
        assertNotNull(http.sslParameters());
        assertNotNull(http.newWebSocketBuilder());
        assertEquals(202, http.sendAsync(HttpRequest.newBuilder(URI.create(ingest.url + "/x")).build(), HttpResponse.BodyHandlers.discarding(), null)
                .join().statusCode());
        assertFalse(http.isTerminated());
        http.shutdown();
        http.shutdownNow();
        assertNotNull((Boolean) http.awaitTermination(java.time.Duration.ofSeconds(2)));
        http.close();
    }

    @Test
    void theHeartbeatSaysHowTheJobWent() throws Exception {
        Client c = start(options());
        assertEquals("done", c.withHeartbeat("nightly", () -> "done"));
        IllegalStateException boom = new IllegalStateException("boom");
        assertSame(boom, assertThrows(IllegalStateException.class, () -> c.withHeartbeat("nightly", () -> {
            throw boom;
        })));
        CompletableFuture<String> later = new CompletableFuture<>();
        CompletableFuture<String> got = c.withHeartbeat("later", () -> later);
        c.flush(3000);
        assertEquals(2, ingest.errors().size(), "the job has not ended");
        later.complete("x");
        assertEquals("x", got.join());
        c.heartbeat(" ", HeartbeatStatus.OK, null);
        assertTrue(warnings().contains("needs the heartbeat's slug"));
        c.flush(3000);
        List<Map<String, Object>> sent = ingest.errors();
        sent.sort(java.util.Comparator.comparing(e -> e.get("monitor_slug") + " " + e.get("status")));
        assertEquals(3, sent.size());
        assertEquals("later", sent.get(0).get("monitor_slug"));
        assertEquals("error", sent.get(1).get("status"));
        assertEquals("ok", sent.get(2).get("status"));
        assertTrue(sent.get(2).get("duration") instanceof Number);
        assertTrue(ingest.at("/api/1/envelope/").get(0).body.contains("{\"type\":\"check_in\"}"));
    }

    @Test
    void whatHasNotRunIsNeverRunForTheAppNorSaidToHaveRun() throws Exception {
        Client c = start(options());
        boolean[] ran = new boolean[1];
        Stream<String> lazy = Stream.of("x").peek(x -> ran[0] = true);
        assertSame(lazy, c.withHeartbeat("lazy", () -> lazy));
        assertSame(lazy, c.withUser("u_1", null, () -> lazy));
        assertSame(lazy, c.span("lazy", null, () -> lazy));
        Future<String> future = new java.util.concurrent.FutureTask<>(() -> "x");
        assertSame(future, c.withHeartbeat("future", () -> future));
        c.flush(3000);
        assertFalse(ran[0]);
        assertEquals(List.of(), ingest.errors());
        assertTrue(warnings().contains("whose end it cannot see: nothing was sent for lazy"), warnings());
        assertFalse(Following.unknownEnd("a value"));
    }

    @Test
    void theSpanWrapsTheBodyAndEndsWithIt() throws Exception {
        List<String> seen = new ArrayList<>();
        Consumer<Throwable> end = e -> seen.add("end " + (e == null ? "ok" : e.getMessage()));
        Function<Supplier<Object>, Object> within = body -> {
            seen.add("in");
            return body.get();
        };
        Function<Object[], Object[]> span = args -> {
            seen.add("open " + ((String) args[0]).length() + " " + args[1]);
            return new Object[] {within, end};
        };
        Client c = start(options());
        assertEquals("plain", c.span("a", null, () -> "plain"), "without tracing, only the body");
        Bridge.tracingBox().set(Map.of("span", span));
        assertEquals("x", c.span("charge".repeat(50), Map.of("order", 7), () -> "x"));
        Exception boom = new Exception("boom");
        assertSame(boom, assertThrows(Exception.class, () -> c.span("b", null, () -> {
            throw Client.<RuntimeException>same(boom);
        })));
        CompletableFuture<String> later = new CompletableFuture<>();
        c.span("c", null, () -> later);
        seen.add("returned");
        later.complete("x");
        assertEquals(List.of("open 200 {order=7}", "in", "end ok", "open 1 {}", "in", "end boom", "open 1 {}", "in", "returned", "end ok"), seen);
        Bridge.tracingBox().set(Map.of("span", (Function<Object[], Object[]>) args -> {
            throw new IllegalStateException("defect");
        }));
        assertEquals("ran", c.span("d", null, () -> "ran"));
    }

    @Test
    void theFunctionOfThePlatformSendsBeforeItIsFrozen() throws Exception {
        Client c = start(options());
        String got = FitaLambda.handle(c, () -> {
            c.log("info", "invoked", null);
            return "ok";
        });
        assertEquals("ok", got);
        assertEquals(1, ingest.items("/v1/logs").size(), "it is already in Fita");
        java.io.IOException boom = new java.io.IOException("boom");
        assertSame(boom, assertThrows(java.io.IOException.class, () -> FitaLambda.handle(c, () -> {
            c.log("info", "again", null);
            throw boom;
        })));
        Map<String, Object> event = ingest.errors().get(0);
        assertEquals(List.of("again"), messages(event), "each invocation has its own steps");
        Map<String, Object> value = ContractTest.list((Map<String, Object>) event.get("exception"), "values").get(0);
        assertEquals(Map.of("type", "aws-lambda", "handled", false), value.get("mechanism"));
    }
}
