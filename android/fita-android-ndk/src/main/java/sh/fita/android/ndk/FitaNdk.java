package sh.fita.android.ndk;

import android.util.Log;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.util.UUID;
import sh.fita.android.FitaBridge;

/**
 * The crash of the app's native code (C, C++, Rust): the signal that closes the process is recorded on the
 * device and sent on the next launch, with the stack, the user, the variants and the screen.
 *
 * <pre>{@code
 * Fita.init(this, "fita_br_pub_…");
 * FitaNdk.install();
 * }</pre>
 *
 * <p>The app closes as it would without the SDK: after recording, the signal goes to whoever had it before.
 */
public final class FitaNdk {
    private static final String TAG = "fita";

    private FitaNdk() {}

    /** Turns it on. Call it after {@code Fita.init}. {@code true} if it did; it never throws into the app. */
    public static synchronized boolean install() {
        try {
            File dir = FitaBridge.crashDir();
            if (dir == null) {
                Log.w(TAG, "FitaNdk.install with the SDK off: call it after Fita.init.");
                return false;
            }
            File[] old = dir.listFiles();
            if (old != null && old.length > 0) {
                Thread t = new Thread(() -> SavedCrashes.send(old), "fita-ndk");
                t.setDaemon(true);
                t.start();
            }
            System.loadLibrary("fita-ndk");
            boolean listening = FitaBridge.onScope(new FitaBridge.ScopeListener() {
                @Override
                public void changed(byte[] json) {
                    Native.scope(json);
                }

                @Override
                public void closed() {
                    Native.disable();
                }
            });
            // the name carries the event id: sent twice, it is the same error
            File next = new File(dir, UUID.randomUUID().toString().replace("-", "") + ".txt");
            return listening && Native.install(next.getPath().getBytes(StandardCharsets.UTF_8));
        } catch (Throwable e) {
            try {
                Log.w(TAG, "native crash recording did not turn on, the app carries on: " + e);
            } catch (Throwable ignored) {
                // not even the warning takes the app down
            }
            return false;
        }
    }
}
