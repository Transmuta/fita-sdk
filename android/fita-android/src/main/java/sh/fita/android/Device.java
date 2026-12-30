package sh.fita.android;

import java.io.File;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * The {@link Platform} that never throws: what the device does not answer becomes null (or empty), and the SDK
 * carries on without it. The rest of the core only talks to the device through here.
 */
final class Device {
    private final Platform platform;

    Device(Platform platform) {
        this.platform = platform;
    }

    private static <T> T ask(Guard.Body<T> question, T otherwise) {
        try {
            return question.run();
        } catch (Throwable e) {
            return otherwise;
        }
    }

    /** The SDK's folder, or {@code null}: without it, the queue stays in memory. */
    File dir() {
        return ask(platform::dir, null);
    }

    String packageName() {
        return ask(platform::packageName, null);
    }

    String appVersion() {
        return ask(platform::appVersion, null);
    }

    String symbolsId() {
        return ask(platform::symbolsId, null);
    }

    Map<String, Object> contexts() {
        return ask(platform::contexts, new LinkedHashMap<>());
    }

    /** Is there surely no network now? In doubt, no. */
    boolean isOffline() {
        return ask(platform::isOffline, false);
    }

    /** Is the network in use surely Wi-Fi, or a cable? */
    boolean isOnWifi() {
        return ask(platform::isOnWifi, false);
    }

    void print(int priority, String message) {
        ask(() -> {
            platform.print(priority, message);
            return null;
        }, null);
    }

    /** Marks the caller's thread as one of the SDK's sending threads. */
    void senderThread() {
        ask(() -> {
            platform.senderThread();
            return null;
        }, null);
    }

    /**
     * Runs {@code body} with disk access allowed on the caller's thread: an app that turns on
     * {@code StrictMode} does not take the blame (or the kill) for the SDK's small file.
     */
    void onDisk(Runnable body) {
        Object token = ask(platform::allowDisk, null);
        try {
            body.run();
        } finally {
            ask(() -> {
                platform.restoreDisk(token);
                return null;
            }, null);
        }
    }
}
