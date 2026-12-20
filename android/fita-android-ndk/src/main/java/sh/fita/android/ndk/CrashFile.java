package sh.fita.android.ndk;

import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * The record {@code record.c} writes inside the signal, read on the next launch. A record cut in the middle
 * (the process died while recording) counts as far as it got.
 */
final class CrashFile {
    /** A file loaded in the app's memory. */
    static final class Image {
        long base;
        long size;
        String buildId;
        String name;
        boolean app;

        boolean holds(long address) {
            return Long.compareUnsigned(address, base) >= 0 && Long.compareUnsigned(address - base, size) < 0;
        }
    }

    private static final double TOGETHER_S = 5;

    String id;
    int signal;
    int code;
    String address = "0x0";
    double time;
    String thread = "";
    String scope = "";
    final List<Long> frames = new ArrayList<>();
    final List<Image> images = new ArrayList<>();

    private CrashFile() {}

    /** The record, or {@code null} if it is not one. */
    static CrashFile parse(String text) {
        String[] lines = text.split("\n", -1);
        if (!"fita-crash 1".equals(lines[0])) return null;
        CrashFile c = new CrashFile();
        for (String line : lines) {
            int space = line.indexOf(' ');
            if (space < 0) continue;
            String value = line.substring(space + 1);
            try {
                c.field(line.substring(0, space), value);
            } catch (NumberFormatException e) {
                // the cut line
            }
        }
        return c.signal > 0 ? c : null;
    }

    private void field(String name, String value) {
        switch (name) {
            case "signal":
                signal = Integer.parseInt(value);
                break;
            case "code":
                code = Integer.parseInt(value);
                break;
            case "addr":
                address = hex(number(value));
                break;
            case "time":
                time = Double.parseDouble(value);
                break;
            case "thread":
                thread = value;
                break;
            case "scope":
                scope = value;
                break;
            case "frame":
                frames.add(number(value));
                break;
            case "image":
                String[] p = value.split(" ", 5);
                if (p.length < 5) break;
                Image i = new Image();
                i.base = number(p[0]);
                i.size = number(p[1]);
                i.buildId = "-".equals(p[2]) ? null : p[2];
                i.name = "-".equals(p[3]) ? p[4].substring(p[4].lastIndexOf('/') + 1) : p[3];
                i.app = inApp(i.name, p[4]);
                images.add(i);
                break;
            default:
        }
    }

    private static long number(String hex) {
        if (!hex.startsWith("0x")) throw new NumberFormatException(hex);
        return Long.parseUnsignedLong(hex.substring(2), 16);
    }

    static String hex(long address) {
        return "0x" + Long.toHexString(address);
    }

    /**
     * What came in the APK belongs to the app, except the NDK's C++, the SDK itself and the Java compiled by
     * Android.
     */
    static boolean inApp(String name, String path) {
        if (!path.startsWith("/data/") && !path.startsWith("/mnt/")) return false;
        return !name.equals("libc++_shared.so") && !name.equals("libfita-ndk.so")
                && !name.endsWith(".odex") && !name.endsWith(".oat") && !name.endsWith(".jar");
    }

    /**
     * The record that counts, among those of one process. Two threads that crash together leave two, and the
     * crash is the first one. One much older than the next is from a thread that recovered: the process would
     * not spend seconds between one crash and another.
     */
    static CrashFile pick(List<CrashFile> records) {
        List<CrashFile> sorted = new ArrayList<>(records);
        Collections.sort(sorted, (a, b) -> Double.compare(a.time, b.time));
        int i = sorted.size() - 1;
        while (i > 0 && sorted.get(i).time - sorted.get(i - 1).time <= TOGETHER_S) i--;
        return i < 0 ? null : sorted.get(i);
    }

    /** The signal name. The numbers are Linux's on ARM and on x86. */
    String signalName() {
        switch (signal) {
            case 4:
                return "SIGILL";
            case 5:
                return "SIGTRAP";
            case 6:
                return "SIGABRT";
            case 7:
                return "SIGBUS";
            case 8:
                return "SIGFPE";
            case 11:
                return "SIGSEGV";
            case 31:
                return "SIGSYS";
            default:
                return "SIG" + signal;
        }
    }

    private Image imageOf(long address) {
        for (Image i : images) if (i.holds(address)) return i;
        return null;
    }

    private static Map<String, Object> map(Object... pairs) {
        Map<String, Object> m = new LinkedHashMap<>();
        for (int i = 0; i + 1 < pairs.length; i += 2) m.put((String) pairs[i], pairs[i + 1]);
        return m;
    }

    /** The exception in Sentry's format, with the oldest line first. */
    Map<String, Object> exception() {
        List<Object> stack = new ArrayList<>();
        for (int i = frames.size() - 1; i >= 0; i--) {
            long at = frames.get(i);
            Image image = imageOf(at);
            Map<String, Object> frame = map("instruction_addr", hex(at));
            if (image != null) frame.put("package", image.name);
            frame.put("in_app", image != null && image.app);
            stack.add(frame);
        }
        String name = signalName();
        Map<String, Object> value = map("type", name, "value", "the app closed on signal " + name);
        if (!stack.isEmpty()) value.put("stacktrace", map("frames", stack));
        value.put("mechanism", map("type", "signal", "handled", false,
                "meta", map("signal", map("number", signal, "code", code, "name", name))));
        return value;
    }

    /** The stack's images, for {@code debug_meta}. */
    List<Map<String, Object>> debugImages() {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Image i : images) {
            if (i.buildId == null) continue;
            out.add(map("type", "elf", "code_id", i.buildId.toLowerCase(Locale.ROOT), "image_addr", hex(i.base),
                    "image_size", i.size, "code_file", i.name));
        }
        return out;
    }

    /** What helps the reader the most: the thread and the address that failed. */
    Map<String, Object> extra() {
        Map<String, Object> m = map("thread", thread);
        if (code > 0) m.put("address", address);
        return m;
    }
}
