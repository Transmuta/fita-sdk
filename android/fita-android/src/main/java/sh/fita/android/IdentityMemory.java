package sh.fita.android;

import java.lang.ref.ReferenceQueue;
import java.lang.ref.WeakReference;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ConcurrentMap;

/**
 * What is known of some errors, without keeping them in memory. It compares the object itself, not its {@code equals}
 * (two equal errors are two errors, and {@code equals} is app code).
 */
final class IdentityMemory<V> {
    // a value may hold its own error (a field with it), which would then never go: past the cap, start over
    private static final int MAX = 10_000;

    private final ReferenceQueue<Throwable> gone = new ReferenceQueue<>();
    private final ConcurrentMap<Ref, V> known = new ConcurrentHashMap<>();

    private static final class Ref extends WeakReference<Throwable> {
        private final int hash;

        Ref(Throwable error, ReferenceQueue<Throwable> queue) {
            super(error, queue);
            hash = System.identityHashCode(error);
        }

        @Override
        public int hashCode() {
            return hash;
        }

        @Override
        @SuppressWarnings("ReferenceEquality") // the same object, on purpose
        public boolean equals(Object other) {
            if (this == other) return true; // one already collected still finds itself, to be removed
            Throwable mine = get();
            return mine != null && other instanceof Ref && mine == ((Ref) other).get();
        }
    }

    V get(Throwable error) {
        return known.get(new Ref(error, null));
    }

    /** Of the error or, without it, of the nearest of its causes. */
    V ofChain(Throwable error) {
        for (Throwable t : Errors.chain(error, 32)) {
            V v = get(t);
            if (v != null) return v;
        }
        return null;
    }

    /** Remembers, if nothing was known. */
    void put(Throwable error, V value) {
        for (Object old = gone.poll(); old != null; old = gone.poll()) known.remove(old);
        if (known.size() >= MAX) known.clear();
        known.putIfAbsent(new Ref(error, gone), value);
    }

    int size() {
        return known.size();
    }
}
