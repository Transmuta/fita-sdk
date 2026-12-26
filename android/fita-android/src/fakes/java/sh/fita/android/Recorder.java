package sh.fita.android;

import java.io.File;
import java.util.List;
import java.util.Map;

/** A real SDK with the fake network, set in {@link Fita}, for the other packages' tests. */
public final class Recorder implements AutoCloseable {
    private final Fakes.FakeTransport net = new Fakes.FakeTransport();
    private final Client client;

    public Recorder(File dir) {
        this(dir, "debug");
    }

    public Recorder(File dir, String logLevel) {
        client = new Client(new Fakes.FakePlatform(dir), net);
        client.init(new FitaOptions().key("fita_br_pub_test1234567890").host("http://127.0.0.1:9").logLevel(logLevel));
        Fita.swap(client);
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

    @Override
    public void close() {
        client.close(0);
        Fita.swap(null);
    }
}
