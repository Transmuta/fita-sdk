package sh.fita.android.replay;

import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The events of a recording ({@code events} in {@code contract/device_replay.json}), which Fita only takes to the letter: a
 * page with a single image, that image being replaced, and what happened. Nothing else can be said here.
 */
final class Events {
    private static final int IMAGE = 6;

    private Events() {}

    static Map<String, Object> size(long at, int width, int height) {
        return event(4, at, map("href", "about:blank", "width", width, "height", height));
    }

    static Map<String, Object> snapshot(long at, String picture) {
        Map<String, Object> image = element(IMAGE, "img", map("src", picture, "style", "display:block;width:100vw;height:100vh;object-fit:contain"));
        Map<String, Object> body = element(5, "body", map("style", "margin:0;overflow:hidden;background:#000"), image);
        Map<String, Object> html = element(3, "html", map(), element(4, "head", map()), body);
        Map<String, Object> type = map("type", 1, "id", 2, "name", "html", "publicId", "", "systemId", "");
        Map<String, Object> page = map("type", 0, "id", 1, "childNodes", Arrays.asList(type, html));
        return event(2, at, map("node", page, "initialOffset", map("left", 0, "top", 0)));
    }

    static Map<String, Object> frame(long at, String picture) {
        List<Object> none = Collections.emptyList();
        Map<String, Object> change = map("id", IMAGE, "attributes", map("src", picture));
        return event(3, at, map("source", 0, "texts", none, "attributes", Collections.singletonList(change), "removes", none, "adds", none));
    }

    static Map<String, Object> screen(long at, String path) {
        return fact(at, map("kind", "nav", "path", path));
    }

    /** {@code times}: how many in the same place, from the third on. */
    static Map<String, Object> touch(long at, int x, int y, int width, int height, int times) {
        Map<String, Object> what = map("kind", times < 3 ? "click" : "rage", "x", x, "y", y, "pw", width, "ph", height, "vw", width, "vh", height);
        if (times >= 3) what.put("n", times);
        return fact(at, what);
    }

    static Map<String, Object> error(long at, String message, String where) {
        return fact(at, map("kind", "error", "message", message, "where", where));
    }

    private static Map<String, Object> fact(long at, Map<String, Object> payload) {
        return event(5, at, map("tag", "fita", "payload", payload));
    }

    private static Map<String, Object> event(int type, long at, Map<String, Object> data) {
        return map("type", type, "timestamp", at, "data", data);
    }

    private static Map<String, Object> element(int id, String tag, Map<String, Object> attributes, Object... children) {
        return map("type", 2, "id", id, "tagName", tag, "attributes", attributes, "childNodes", Arrays.asList(children));
    }

    static Map<String, Object> map(Object... pairs) {
        Map<String, Object> out = new LinkedHashMap<>();
        for (int i = 0; i < pairs.length; i += 2) out.put((String) pairs[i], pairs[i + 1]);
        return out;
    }
}
