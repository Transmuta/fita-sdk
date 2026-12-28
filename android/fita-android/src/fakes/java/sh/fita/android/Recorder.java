package sh.fita.android;

import android.app.Application;
import java.io.File;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

/** A real SDK with the fake network, set in {@link Fita}, for the other packages' tests. */
public final class Recorder implements AutoCloseable {
    private final Fakes.FakeTransport net = new Fakes.FakeTransport();
    private final Client client;
    private Application.ActivityLifecycleCallbacks hooks;

    public Recorder(File dir) {
        this(dir, "debug");
    }

    public Recorder(File dir, String logLevel) {
        this(dir, new FitaOptions().logLevel(logLevel));
    }

    public Recorder(File dir, FitaOptions options) {
        client = new Client(new Fakes.FakePlatform(dir), net);
        client.init(options.key("fita_br_pub_test1234567890").host("http://127.0.0.1:9").captureUncaught(false).anr(false));
        Fita.swap(client);
        Hooks.install(new Application() {
            @Override
            public void registerActivityLifecycleCallbacks(ActivityLifecycleCallbacks callback) {
                hooks = callback;
            }
        }, client, options);
    }

    /** The logs that left. */
    public List<Map<String, Object>> logs() throws Exception {
        client.flush(3000);
        return net.items("/v1/logs");
    }

    /** The errors that left. */
    public List<Map<String, Object>> errors() throws Exception {
        client.flush(3000);
        return net.errors();
    }

    /** The screens that left, in order. */
    public List<Object> screens() throws Exception {
        client.flush(3000);
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> e : net.items("/v1/events")) if ("pageview".equals(e.get("type"))) out.add(e.get("path"));
        return out;
    }

    /** The app's {@code Activity}s, as Android would report them. */
    public Application.ActivityLifecycleCallbacks activities() {
        return hooks;
    }

    /** Turned off, as {@code Fita.close} does. */
    public void off() {
        client.close(0);
    }

    @Override
    public void close() {
        client.close(0);
        Fita.swap(null);
    }
}
