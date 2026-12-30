package sh.fita.android.replay;

import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import sh.fita.android.FitaBridge;

/** The SDK's side of the recording: keeps what leaves. */
final class FakeLink implements FitaBridge.ReplayLink {
    final List<Map<String, Object>> sent = new ArrayList<>();
    Map<String, Object> saved = Collections.emptyMap();
    Boolean wifiOnly;

    @Override
    public void open(boolean wifiOnly) {
        this.wifiOnly = wifiOnly;
    }

    @Override
    public void send(Map<String, Object> chunk) {
        sent.add(chunk);
    }

    @Override
    public String personId() {
        return "";
    }

    @Override
    public String env() {
        return "production";
    }

    @Override
    public Map<String, Object> saved() {
        return saved;
    }

    @Override
    public void save(Map<String, Object> state) {
        saved = new LinkedHashMap<>(state);
    }

    @Override
    public void warn(String topic, String message) {}

    @SuppressWarnings("unchecked")
    static List<Map<String, Object>> events(Map<String, Object> chunk) {
        return (List<Map<String, Object>>) chunk.get("events");
    }

    /** What each event of a chunk is: size, page, frame, nav, click, rage or error. */
    @SuppressWarnings("unchecked")
    static List<String> kinds(Map<String, Object> chunk) {
        List<String> out = new ArrayList<>();
        for (Map<String, Object> e : events(chunk)) {
            int type = (Integer) e.get("type");
            Map<String, Object> data = (Map<String, Object>) e.get("data");
            out.add(type == 4 ? "size" : type == 2 ? "page" : type == 3 ? "frame" : (String) ((Map<String, Object>) data.get("payload")).get("kind"));
        }
        return out;
    }
}
