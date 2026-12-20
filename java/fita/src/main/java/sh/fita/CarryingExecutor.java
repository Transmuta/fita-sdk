package sh.fita;

import java.util.ArrayList;
import java.util.Collection;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

/** The {@code ExecutorService} of {@link Fita#wrap(ExecutorService)}: each task carries the user of whoever submitted it. */
final class CarryingExecutor implements ExecutorService {
    private final ExecutorService inner;

    CarryingExecutor(ExecutorService inner) {
        this.inner = inner;
    }

    private static <T> List<Callable<T>> all(Collection<? extends Callable<T>> tasks) {
        if (tasks == null) return null;
        List<Callable<T>> out = new ArrayList<>(tasks.size());
        for (Callable<T> t : tasks) out.add(Fita.wrap(t));
        return out;
    }

    @Override
    public void execute(Runnable command) {
        inner.execute(Fita.wrap(command));
    }

    @Override
    public Future<?> submit(Runnable task) {
        return inner.submit(Fita.wrap(task));
    }

    @Override
    public <T> Future<T> submit(Runnable task, T result) {
        return inner.submit(Fita.wrap(task), result);
    }

    @Override
    public <T> Future<T> submit(Callable<T> task) {
        return inner.submit(Fita.wrap(task));
    }

    @Override
    public <T> List<Future<T>> invokeAll(Collection<? extends Callable<T>> tasks) throws InterruptedException {
        return inner.invokeAll(all(tasks));
    }

    @Override
    public <T> List<Future<T>> invokeAll(Collection<? extends Callable<T>> tasks, long timeout, TimeUnit unit)
            throws InterruptedException {
        return inner.invokeAll(all(tasks), timeout, unit);
    }

    @Override
    public <T> T invokeAny(Collection<? extends Callable<T>> tasks) throws InterruptedException, ExecutionException {
        return inner.invokeAny(all(tasks));
    }

    @Override
    public <T> T invokeAny(Collection<? extends Callable<T>> tasks, long timeout, TimeUnit unit)
            throws InterruptedException, ExecutionException, TimeoutException {
        return inner.invokeAny(all(tasks), timeout, unit);
    }

    @Override
    public void shutdown() {
        inner.shutdown();
    }

    @Override
    public List<Runnable> shutdownNow() {
        return inner.shutdownNow();
    }

    @Override
    public boolean isShutdown() {
        return inner.isShutdown();
    }

    @Override
    public boolean isTerminated() {
        return inner.isTerminated();
    }

    @Override
    public boolean awaitTermination(long timeout, TimeUnit unit) throws InterruptedException {
        return inner.awaitTermination(timeout, unit);
    }
}
