package sh.fita;

import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionStage;
import java.util.concurrent.Future;
import java.util.function.BiConsumer;
import java.util.function.Consumer;
import java.util.stream.BaseStream;

/**
 * What the app's function gave back, followed to its end: a value has already ended, and a {@link CompletionStage} ends
 * later, on another thread.
 *
 * <p>What only runs when someone asks for it (a {@code Stream}, Reactor's {@code Mono} and {@code Flux}, a Kotlin
 * {@code Flow}) is never run here: running it for the app would repeat the query, or run it in the app's place. It counts
 * as what it is, a value that has already been given. A plain {@code Future} cannot be followed either, without a
 * thread waiting for it.
 */
final class Following {
    private Following() {}

    /**
     * Calls {@code ended} when {@code result} ends, with its error or {@code null}, before anyone who waits for what
     * this returns knows it. Returns what the app gets in the place of {@code result}: the same value or, for a
     * {@code CompletableFuture}, one that ends the same way.
     */
    @SuppressWarnings("unchecked")
    static <T> T follow(T result, Consumer<Throwable> ended) {
        if (result != null && result.getClass() == CompletableFuture.class) {
            CompletableFuture<Object> source = (CompletableFuture<Object>) result;
            return (T) mirror(source, (value, error) -> ended.accept(error));
        }
        if (result instanceof CompletionStage) {
            // another library's: the app may need its own type back, so the same object goes, and is only watched
            ((CompletionStage<Object>) result).whenComplete((value, error) -> ended.accept(error));
            return result;
        }
        ended.accept(null);
        return result;
    }

    /** A future that ends as {@code source} does, after {@code ended} has run. */
    @SuppressWarnings("unchecked")
    static <T> CompletableFuture<T> mirror(CompletableFuture<T> source, BiConsumer<T, Throwable> ended) {
        return (CompletableFuture<T>) new Mirror((CompletableFuture<Object>) source, (BiConsumer<Object, Throwable>) ended);
    }

    /** Can the end of {@code result} not be known (a lazy value, or a {@code Future} nobody can listen to)? */
    static boolean unknownEnd(Object result) {
        if (result == null || result instanceof CompletionStage) return false;
        return result instanceof Future || result instanceof BaseStream || isLazy(result.getClass());
    }

    private static final ClassValue<Boolean> LAZY = new ClassValue<Boolean>() {
        @Override
        protected Boolean computeValue(Class<?> type) {
            if (type.getName().equals("org.reactivestreams.Publisher") || type.getName().equals("kotlinx.coroutines.flow.Flow")) return true;
            for (Class<?> i : type.getInterfaces()) if (isLazy(i)) return true;
            return type.getSuperclass() != null && isLazy(type.getSuperclass());
        }
    };

    private static boolean isLazy(Class<?> type) {
        return LAZY.get(type);
    }

    /**
     * Ends as the app's future ends, after {@code ended}: a callback on the app's own future would run after those the
     * app adds later, and {@code join} would return before it. Whoever cancels or completes this one does it to the
     * app's.
     */
    private static final class Mirror extends CompletableFuture<Object> {
        private final CompletableFuture<Object> source;

        Mirror(CompletableFuture<Object> source, BiConsumer<Object, Throwable> ended) {
            this.source = source;
            CompletableFuture<Object> unused = source.whenComplete((value, error) -> {
                try {
                    ended.accept(value, error);
                } finally {
                    if (error != null) super.completeExceptionally(error);
                    else super.complete(value);
                }
            });
        }

        @Override
        public boolean complete(Object value) {
            return source.complete(value);
        }

        @Override
        public boolean completeExceptionally(Throwable error) {
            return source.completeExceptionally(error);
        }

        @Override
        public boolean cancel(boolean mayInterruptIfRunning) {
            if (!source.cancel(mayInterruptIfRunning)) return isCancelled();
            // another thread may be the one that ended the app's future, and be about to end this one
            super.cancel(mayInterruptIfRunning);
            return true;
        }

        @Override
        public <U> CompletableFuture<U> newIncompleteFuture() {
            return new CompletableFuture<>(); // what the app chains on it is an ordinary future
        }
    }
}
