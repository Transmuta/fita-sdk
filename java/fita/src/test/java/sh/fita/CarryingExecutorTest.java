package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.Executor;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.function.Supplier;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;

/** The executor of {@code Fita.wrap}: each way of submitting a task carries the submitter's user, and the rest is the app executor's. */
class CarryingExecutorTest {
    final ExecutorService inner = Executors.newSingleThreadExecutor();
    final ExecutorService pool = Fita.wrap(inner);

    @AfterEach
    void tearDown() {
        inner.shutdownNow();
    }

    /** Runs {@code body} as the user, and returns what it returns. */
    static <T> T as(String person, Callable<T> body) {
        return Fita.withUser(person, (Supplier<T>) () -> {
            try {
                return body.call();
            } catch (Exception e) {
                throw new AssertionError(e);
            }
        });
    }

    @Test
    void everyWayOfSendingATaskTakesThePerson() {
        Callable<String> who = FitaIntegration::userId;
        assertEquals("u_1", as("u_1", () -> {
            CompletableFuture<String> got = new CompletableFuture<>();
            pool.execute(() -> got.complete(FitaIntegration.userId()));
            return got.get(5, TimeUnit.SECONDS);
        }));
        assertEquals("u_2", as("u_2", () -> {
            String[] got = new String[1];
            pool.submit((Runnable) () -> got[0] = FitaIntegration.userId()).get();
            return got[0];
        }));
        assertEquals("u_3 ready", as("u_3", () -> {
            String[] got = new String[1];
            return pool.submit(() -> got[0] = FitaIntegration.userId(), " ready").get().replaceFirst("^", got[0]);
        }));
        assertEquals("u_4", as("u_4", () -> pool.invokeAll(List.of(who)).get(0).get()));
        assertEquals("u_5", as("u_5", () -> pool.invokeAll(List.of(who), 5, TimeUnit.SECONDS).get(0).get()));
        assertEquals("u_6", as("u_6", () -> pool.invokeAny(List.of(who))));
        assertEquals("u_7", as("u_7", () -> pool.invokeAny(List.of(who), 5, TimeUnit.SECONDS)));
        assertNull(as(null, () -> pool.submit(who).get()), "the user does not stay on the pool's thread");
    }

    @Test
    void theWrongTaskFailsAsInTheExecutorOfTheApp() {
        assertThrows(NullPointerException.class, () -> pool.invokeAll(null));
        assertThrows(NullPointerException.class, () -> pool.execute(null));
    }

    @Test
    void theEndOfTheExecutorIsTheOneOfTheApp() throws Exception {
        assertFalse(pool.isShutdown());
        pool.submit(() -> "a").get();
        pool.shutdown();
        assertTrue(inner.isShutdown() && pool.isShutdown());
        assertTrue(pool.awaitTermination(5, TimeUnit.SECONDS));
        assertTrue(pool.isTerminated());
        assertEquals(List.of(), pool.shutdownNow());
    }

    @Test
    void wrapAcceptsAnyExecutorAndDoesNotWrapTwice() {
        assertSame(pool, Fita.wrap(pool));
        assertNull(Fita.wrap((Executor) null));
        assertNull(Fita.wrap((ExecutorService) null));
        assertNull(Fita.wrap((Callable<String>) null));
        assertNull(Fita.wrap((Supplier<String>) null));
        assertTrue(Fita.wrap((Executor) inner) instanceof ExecutorService, "an ExecutorService is still one");
        String[] got = new String[1];
        Executor direct = Fita.wrap((Executor) Runnable::run);
        as("u_8", () -> {
            direct.execute(() -> got[0] = FitaIntegration.userId());
            return null;
        });
        assertEquals("u_8", got[0]);
    }

    @Test
    void theErrorOfTheTaskPassesAsItCame() {
        IllegalStateException boom = new IllegalStateException("from the app");
        assertSame(boom, assertThrows(IllegalStateException.class, Fita.wrap((Runnable) () -> {
            throw boom;
        })::run));
        assertSame(boom, assertThrows(IllegalStateException.class, Fita.wrap((Supplier<String>) () -> {
            throw boom;
        })::get));
        Exception checked = new Exception("checked");
        Future<String> failed = pool.submit(() -> {
            throw checked;
        });
        assertSame(checked, assertThrows(java.util.concurrent.ExecutionException.class, failed::get).getCause());
        // a Runnable that throws a checked exception without declaring it (Kotlin and Scala allow it)
        Throwable sneaky = assertThrows(java.lang.reflect.UndeclaredThrowableException.class, Fita.wrap((Runnable) () -> sneak(checked))::run);
        assertSame(checked, sneaky.getCause());
        sneaky = assertThrows(java.lang.reflect.UndeclaredThrowableException.class, Fita.wrap((Supplier<String>) () -> sneak(checked))::get);
        assertSame(checked, sneaky.getCause());
    }

    @SuppressWarnings("unchecked")
    static <T, E extends Throwable> T sneak(Throwable t) throws E {
        throw (E) t;
    }
}
