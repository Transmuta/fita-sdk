package sh.fita;

import java.util.ArrayDeque;
import java.util.Collections;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;

/**
 * The "cohort" rule of flags, which only the api can answer ({@code POST /v1/flags}). The question goes out
 * on another thread, and the answer is good for 60 s; until it arrives, the flag decides without the cohort.
 *
 * <p>There are only a few threads, which are born with the queue and end with it: one per user, with Fita not
 * answering, would add up to a hundred stuck until the timeout. With Fita down, the questions stop for a
 * time that doubles (1 s, 2 s… 5 min), like the requests.
 */
final class Cohorts {
    static final int MAX_THREADS = 4;
    private static final int MAX_PENDING = 100;
    private static final int MAX_ANSWERS = 10_000;
    private static final long ANSWER_NANOS = 60_000_000_000L;
    private static final int MAX_BYTES = 1024 * 1024;
    private static final int MAX_DEPTH = 32;

    private final Config config;
    private final Transport transport;
    private final CountDownLatch stop;

    private final Map<String, Answer> answers = new ConcurrentHashMap<>();
    // the questions waiting for an answer, guarded by the lock
    private final Object lock = new Object();
    private final Set<String> pending = new HashSet<>();
    private final ArrayDeque<Question> queue = new ArrayDeque<>();
    private int threads;
    private double backoff;
    private long resumeAt = System.nanoTime();

    /** For a flag without a cohort rule. */
    static final Answer NOT_NEEDED = new Answer(Collections.emptyMap());

    /** One user's flags, and when the api reported them. */
    static final class Answer {
        final Map<?, ?> flags;
        final long at = System.nanoTime();

        Answer(Map<?, ?> flags) {
            this.flags = flags;
        }

        /** The {@code variant} and the {@code value} of the flag, like {@link Flags#evaluate}, or {@code null}. */
        Map<String, String> decision(Object key) {
            Object flag = flags.get(key);
            if (!(flag instanceof Map)) return null;
            Object variant = ((Map<?, ?>) flag).get("variant");
            Object value = ((Map<?, ?>) flag).get("value");
            if (!(variant instanceof String)) return null;
            Map<String, String> out = new LinkedHashMap<>();
            out.put("variant", (String) variant);
            out.put("value", value instanceof String ? (String) value : "");
            return out;
        }
    }

    /** One question: the user's whole context, which is what the answer is for. */
    private static final class Question {
        final String key;
        final Map<String, Object> context;

        Question(String key, Map<String, Object> context) {
            this.key = key;
            this.context = context;
        }
    }

    Cohorts(Config config, Transport transport, CountDownLatch stop) {
        this.config = config;
        this.transport = transport;
        this.stop = stop;
    }

    /**
     * What the api said about the user in {@code context}, or {@code null} if it has not said yet. An expired answer is
     * used until the new one arrives. The same user on another plan or device may get another one: the answer is for
     * the whole context.
     */
    Answer answer(Map<String, Object> context) {
        if (!(context.get("id") instanceof String)) return NOT_NEEDED; // nobody is in no cohort
        String key = Json.write(context);
        Answer known = answers.get(key);
        if (known == null || System.nanoTime() - known.at >= ANSWER_NANOS) ask(new Question(key, context));
        return known;
    }

    /** Puts the question in the queue and returns right away. */
    private void ask(Question question) {
        synchronized (lock) {
            if (stop.getCount() == 0 || pending.size() >= MAX_PENDING || System.nanoTime() - resumeAt < 0) return;
            if (!pending.add(question.key)) return;
            queue.add(question);
            if (threads >= MAX_THREADS) return;
            if (Threads.start(this::work, "fita-cohort") != null) threads++;
            else if (threads == 0) forgetQueue();
        }
    }

    private void forgetQueue() {
        queue.clear();
        pending.clear();
    }

    private void work() {
        while (true) {
            Question question;
            synchronized (lock) {
                question = queue.poll();
                if (question == null) {
                    threads--;
                    return;
                }
            }
            boolean ok = false;
            try {
                Map<?, ?> flags = fetch(question.context);
                if (answers.size() > MAX_ANSWERS) answers.clear();
                answers.put(question.key, new Answer(flags));
                ok = true;
            } catch (Throwable e) {
                // without the answer, the cohort rule does not match
            }
            synchronized (lock) {
                pending.remove(question.key);
                if (ok) {
                    backoff = 0;
                } else if (System.nanoTime() - resumeAt >= 0) {
                    // others that were in flight and also fail do not double the backoff again
                    backoff = Transport.nextBackoff(backoff);
                    resumeAt = System.nanoTime() + (long) (backoff * 1e9);
                    forgetQueue();
                }
            }
        }
    }

    private Map<?, ?> fetch(Map<String, Object> context) throws Json.ParseException {
        if (stop.getCount() == 0) throw new IllegalStateException("closed");
        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("env", config.env);
        payload.put("context", context);
        Transport.Response r = transport.quietCall(config.host + "/v1/flags", Transport.bearer(config.key, "application/json"),
                Json.writeBytes(payload), MAX_BYTES);
        Object flags = r.flags(MAX_BYTES, MAX_DEPTH);
        return flags instanceof Map ? (Map<?, ?>) flags : Collections.emptyMap();
    }
}
