package sh.fita;

/**
 * Functions the platform freezes between calls (AWS Lambda and the like):
 *
 * <pre>{@code
 * public final class Billing implements RequestHandler<SQSEvent, Void> {
 *     static { Fita.init(new FitaOptions().service("billing")); }
 *
 *     public Void handleRequest(SQSEvent event, Context context) {
 *         return FitaLambda.handle(() -> charge(event));
 *     }
 * }
 * }</pre>
 *
 * <p>The process can be frozen as soon as the handler returns, with the queue still in memory: {@code handle} waits up
 * to 2 s for what the invocation sent to reach Fita before it returns. Each invocation is a request of its own (its
 * logs and steps go with its error), and an error that escapes goes as unhandled and comes out as it came. It needs no
 * AWS library.
 */
public final class FitaLambda {
    private FitaLambda() {}

    private static final long FLUSH_MS = 2000;

    /** The body of a handler that returns something; {@code E} is what it throws. */
    @FunctionalInterface
    public interface Handler<T, E extends Throwable> {
        /** Runs the body. */
        T run() throws E;
    }

    /** The body of a handler that returns nothing. */
    @FunctionalInterface
    public interface Task<E extends Throwable> {
        /** Runs the body. */
        void run() throws E;
    }

    /** Runs the body of a handler with Fita around it, and returns what it returns. */
    public static <T, E extends Throwable> T handle(Handler<T, E> body) throws E {
        return handle(Fita.client(), body);
    }

    /** Runs the body of a handler that returns nothing with Fita around it. */
    public static <E extends Throwable> void handle(Task<E> body) throws E {
        Object unused = handle(Fita.client(), () -> {
            body.run();
            return null;
        });
    }

    static <T, E extends Throwable> T handle(Client client, Handler<T, E> body) throws E {
        People.State previous = client.people().open(null, null);
        try {
            return body.run();
        } catch (Throwable e) {
            client.captureUnhandled(e, "aws-lambda", null);
            throw e;
        } finally {
            client.people().leave(previous);
            boolean unused = client.flush(FLUSH_MS);
        }
    }
}
