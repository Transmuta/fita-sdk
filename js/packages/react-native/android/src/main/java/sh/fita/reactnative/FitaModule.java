package sh.fita.reactnative;

import android.content.Context;
import android.content.pm.PackageInfo;
import android.os.Build;
import android.os.Process;
import android.os.SystemClock;
import android.util.Log;
import androidx.annotation.Nullable;
import com.facebook.react.bridge.Promise;
import com.facebook.react.bridge.ReactApplicationContext;
import com.facebook.react.module.annotations.ReactModule;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.Collections;
import java.util.HashMap;
import java.util.Iterator;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.Executor;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.regex.Pattern;
import org.json.JSONObject;
import sh.fita.android.Fita;
import sh.fita.android.FitaBridge;
import sh.fita.android.FitaOptions;

/**
 * The native module of {@code @fita-sh/react-native} (https://fita.sh/docs/sdk): what the JavaScript SDK
 * asks of the device.
 *
 * <ul>
 *   <li><b>storage:</b> small files in {@code no_backup/fita-rn}, outside backups (a backup restored on
 *       another device does not take this one's id or queue). Writing is synchronous, to a temporary file
 *       that is then renamed: the error that brings the app down reaches the disk whole before the end;
 *   <li><b>sending:</b> through the system's {@code HttpURLConnection}, on a background thread, without
 *       following redirects (the key does not go to another address) and only under the host given in
 *       {@code init};
 *   <li><b>the device:</b> the app's id and version, the system, when the process was born and random bytes
 *       from {@code SecureRandom};
 *   <li><b>the app's start:</b> what {@link FitaStartProvider} measured, for the device traces;
 *   <li><b>native crashes:</b> Fita's Android SDK, started by {@code FitaBridge} only for unhandled errors
 *       in Java and Kotlin and for app hangs (ANR): without Analytics, device id, flags or screens. The
 *       Analytics, the visit, the flags and the queue belong to the JavaScript SDK, and the device does not
 *       show up twice; JavaScript passes the user, the variants and the screen through {@code scope}, and
 *       the crash arrives with them. The JavaScript error that brings the app down reaches Java as a
 *       {@code JavascriptException}, and JavaScript has already sent it, with its own stack: the
 *       {@code beforeSend} here does not send it again.
 * </ul>
 *
 * <p>Nothing here throws in the app: a failure becomes {@code null}, {@code false} or status 0.
 */
@ReactModule(name = FitaModule.NAME)
public final class FitaModule extends NativeFitaReactNativeSpec {
    public static final String NAME = "FitaReactNative";
    static final String TAG = "fita";

    private static final Pattern FILE_NAME = Pattern.compile("[a-z0-9-]{1,64}");
    private static final int MAX_FILE = 8 * 1024 * 1024;
    private static final int TIMEOUT_MS = 10_000;
    private static final SecureRandom RANDOM = new SecureRandom();
    private static final AtomicBoolean FIRST_START = new AtomicBoolean(true);
    private static final ExecutorService SENDER = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "fita-rn-send");
        t.setDaemon(true);
        return t;
    });

    // the host given in init: requests only go under it
    private static volatile String allowedHost;
    private static volatile boolean nativeStarted;
    // the user, the variants already read and the screen, which a native crash carries
    private static volatile String person;
    private static volatile Map<String, String> flags = Collections.emptyMap();
    private static volatile String screen;

    private final Context app;

    public FitaModule(ReactApplicationContext context) {
        super(context);
        this.app = context.getApplicationContext();
    }

    @Override
    public String getName() {
        return NAME;
    }

    // ----- storage -----

    private @Nullable File dir() {
        File base = app.getNoBackupFilesDir();
        return base == null ? null : new File(base, "fita-rn");
    }

    private @Nullable File file(String name) {
        if (name == null || !FILE_NAME.matcher(name).matches()) return null;
        File d = dir();
        return d == null ? null : new File(d, name);
    }

    @Override
    public @Nullable String read(String name) {
        File f = file(name);
        if (f == null || !f.isFile()) return null;
        try (InputStream in = new FileInputStream(f)) {
            byte[] raw = readAll(in, MAX_FILE + 1);
            return raw.length > MAX_FILE ? null : new String(raw, StandardCharsets.UTF_8);
        } catch (IOException | RuntimeException e) {
            return null;
        }
    }

    @Override
    public boolean write(String name, String text) {
        File f = file(name);
        if (f == null || text == null) return false;
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        if (bytes.length > MAX_FILE) return false;
        File d = f.getParentFile();
        File tmp = new File(d, name + ".tmp");
        try {
            if (!d.isDirectory() && !d.mkdirs() && !d.isDirectory()) return false;
            try (FileOutputStream out = new FileOutputStream(tmp)) {
                out.write(bytes);
                out.getFD().sync();
            }
            if (tmp.renameTo(f)) return true;
            tmp.delete();
            return false;
        } catch (IOException | RuntimeException e) {
            tmp.delete();
            return false;
        }
    }

    @Override
    public boolean remove(String name) {
        File f = file(name);
        try {
            return f != null && (!f.exists() || f.delete());
        } catch (RuntimeException e) {
            return false;
        }
    }

    // ----- the device -----

    @Override
    public String info() {
        try {
            JSONObject out = new JSONObject();
            out.put("app", app.getPackageName());
            PackageInfo pi = packageInfo();
            if (pi != null && pi.versionName != null) out.put("version", pi.versionName);
            out.put("os", "android");
            out.put("processStart", processStart());
            out.put("firstStart", FIRST_START.getAndSet(false));
            out.put("contexts", contexts(pi));
            return out.toString();
        } catch (Exception e) {
            return "{}";
        }
    }

    /** When the process was born, in ms since 1970. */
    private static long processStart() {
        long since = SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime();
        return since >= 0 ? System.currentTimeMillis() - since : 0;
    }

    @SuppressWarnings("deprecation")
    private @Nullable PackageInfo packageInfo() {
        try {
            return app.getPackageManager().getPackageInfo(app.getPackageName(), 0);
        } catch (Exception e) {
            return null;
        }
    }

    // the same `contexts` the Android SDK sends with errors
    @SuppressWarnings("deprecation")
    private JSONObject contexts(@Nullable PackageInfo pi) throws Exception {
        JSONObject contexts = new JSONObject();
        JSONObject os = new JSONObject();
        os.put("name", "Android");
        os.put("version", Build.VERSION.RELEASE);
        os.put("api_level", Build.VERSION.SDK_INT);
        contexts.put("os", os);
        JSONObject device = new JSONObject();
        device.put("family", "Android");
        device.put("manufacturer", Build.MANUFACTURER);
        device.put("brand", Build.BRAND);
        device.put("model", Build.MODEL);
        String[] abis = Build.SUPPORTED_ABIS;
        if (abis != null && abis.length > 0) device.put("arch", abis[0]);
        contexts.put("device", device);
        JSONObject application = new JSONObject();
        application.put("app_identifier", app.getPackageName());
        if (pi != null) {
            if (pi.versionName != null) application.put("app_version", pi.versionName);
            application.put("app_build", Build.VERSION.SDK_INT >= 28 ? Long.toString(pi.getLongVersionCode()) : Integer.toString(pi.versionCode));
        }
        contexts.put("app", application);
        JSONObject runtime = new JSONObject();
        runtime.put("name", "React Native");
        contexts.put("runtime", runtime);
        return contexts;
    }

    @Override
    public String random(double bytes) {
        int n = (int) Math.max(1, Math.min(1024, bytes));
        byte[] raw = new byte[n];
        RANDOM.nextBytes(raw);
        StringBuilder sb = new StringBuilder(n * 2);
        for (byte b : raw) sb.append(String.format(Locale.ROOT, "%02x", b & 0xff));
        return sb.toString();
    }

    // ----- the app's start -----

    /** The next start that ends: {@code {"start", "at", "ms"}}, as JSON. See {@link FitaStartProvider}. */
    @Override
    public void nextStart(Promise promise) {
        FitaStartProvider.next(promise);
    }

    /** The SDK's own thread. */
    static Executor background() {
        return SENDER;
    }

    // ----- the Android SDK, for native crashes -----

    /**
     * Stores the host, the only address {@link #send} goes to, and starts the Android SDK only for crashes.
     * With {@code nativeCrashes: false}, the key comes empty: the Android SDK rejects it, with a warning in the
     * device log, and only the host applies. With the session recording in the app too, the key comes, and {@code crashes}
     * is {@code false}.
     */
    @Override
    public boolean startNative(String options) {
        try {
            JSONObject o = new JSONObject(options);
            String host = o.optString("host", "");
            if (host.isEmpty()) return false;
            allowedHost = host;
            if (nativeStarted) return true;
            nativeStarted = true;
            boolean crashes = o.optBoolean("crashes", true);
            FitaOptions forCrashes = new FitaOptions()
                    .key(o.optString("key", ""))
                    .host(host)
                    .env(o.optString("env", "production"))
                    .service(o.optString("service", app.getPackageName()))
                    .captureUncaught(crashes)
                    .anr(crashes)
                    .beforeSend(FitaModule::onlyNativeErrors);
            String release = o.optString("release", "");
            if (!release.isEmpty()) forCrashes.release(release);
            // only crashes and ANRs: the Analytics, the visit, the flags and the screens belong to JavaScript
            FitaBridge.start(app, forCrashes);
            shareScope();
            return true;
        } catch (Throwable e) {
            Log.w(TAG, "the Android SDK did not start for native crashes, the app carries on: " + e);
            return false;
        }
    }

    /** Only native errors go out through the Android SDK: JavaScript ones already went out through JavaScript. */
    @SuppressWarnings("unchecked")
    static Map<String, Object> onlyNativeErrors(Map<String, Object> item) {
        if (!"error".equals(item.get("type")) || !(item.get("data") instanceof Map)) return null;
        Map<String, Object> data = (Map<String, Object>) item.get("data");
        Object exception = data.get("exception");
        if (exception instanceof Map) {
            Object values = ((Map<String, Object>) exception).get("values");
            if (values instanceof List && !((List<?>) values).isEmpty()) {
                Object last = ((List<?>) values).get(((List<?>) values).size() - 1);
                // the JavaScript error that brought the app down: the JavaScript SDK already sent it, with its own stack
                if (last instanceof Map && "JavascriptException".equals(((Map<String, Object>) last).get("type"))) return null;
            }
        }
        return item;
    }

    private static void shareScope() {
        if (nativeStarted) FitaBridge.scope(person, flags, screen);
    }

    @Override
    public void identify(String personId) {
        try {
            person = personId == null || personId.isEmpty() ? null : personId;
            shareScope();
        } catch (Throwable e) {
            // the app carries on
        }
    }

    /** The variants ({@code flag.<name>}) and the screen ({@code screen}) JavaScript saw. */
    @Override
    public void setContext(String context) {
        try {
            JSONObject tags = new JSONObject(context).optJSONObject("tags");
            Map<String, String> next = new HashMap<>();
            String current = null;
            if (tags != null) {
                Iterator<String> keys = tags.keys();
                while (keys.hasNext() && next.size() < 100) {
                    String k = keys.next();
                    if (k.startsWith("flag.") && k.length() > 5) next.put(k.substring(5), tags.optString(k, ""));
                    else if ("screen".equals(k)) current = tags.optString(k, "");
                }
            }
            flags = Collections.unmodifiableMap(next);
            screen = current;
            shareScope();
        } catch (Throwable e) {
            // carry on with what we had
        }
    }

    @Override
    public void close() {
        if (!nativeStarted) return;
        SENDER.execute(() -> {
            try {
                Fita.close(2000);
            } catch (Throwable e) {
                // the app carries on
            }
        });
    }

    // ----- sending -----

    /** Does the URL go under the host given in init? (the JavaScript SDK has already checked for HTTPS) */
    static boolean allowed(String url, String host) {
        return host != null && url != null && url.startsWith(host + "/") && !url.contains("@") && !url.contains("\\");
    }

    @Override
    public void send(String url, String headers, String body, double maxResponseBytes, Promise promise) {
        final String host = allowedHost;
        if (!allowed(url, host)) {
            promise.resolve("{\"status\":0}");
            return;
        }
        final int max = (int) Math.max(0, Math.min(4 * 1024 * 1024, maxResponseBytes));
        try {
            SENDER.execute(() -> promise.resolve(post(url, headers, body, max)));
        } catch (RuntimeException e) {
            promise.resolve("{\"status\":0}");
        }
    }

    private static String post(String url, String headers, String body, int max) {
        HttpURLConnection c = null;
        try {
            c = (HttpURLConnection) new URL(url).openConnection();
            c.setInstanceFollowRedirects(false);
            c.setUseCaches(false);
            c.setConnectTimeout(TIMEOUT_MS);
            c.setReadTimeout(TIMEOUT_MS);
            c.setRequestMethod("POST");
            c.setDoOutput(true);
            JSONObject h = new JSONObject(headers == null ? "{}" : headers);
            Iterator<String> keys = h.keys();
            while (keys.hasNext()) {
                String k = keys.next();
                c.setRequestProperty(k, h.optString(k, ""));
            }
            byte[] bytes = (body == null ? "" : body).getBytes(StandardCharsets.UTF_8);
            c.setFixedLengthStreamingMode(bytes.length);
            try (OutputStream out = c.getOutputStream()) {
                out.write(bytes);
            }
            int status = c.getResponseCode();
            JSONObject r = new JSONObject();
            r.put("status", status);
            String retry = c.getHeaderField("Retry-After");
            if (retry != null) r.put("retryAfter", retry);
            InputStream in = status >= 400 ? c.getErrorStream() : c.getInputStream();
            if (in != null) {
                try (InputStream stream = in) {
                    byte[] raw = readAll(stream, max);
                    if (raw.length > 0) r.put("body", new String(raw, StandardCharsets.UTF_8));
                }
            }
            return r.toString();
        } catch (Exception e) {
            return "{\"status\":0}";
        } finally {
            if (c != null) c.disconnect();
        }
    }

    /** Reads up to {@code max} bytes (the rest is left out). */
    static byte[] readAll(InputStream in, int max) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while (out.size() < max && (n = in.read(buf, 0, Math.min(buf.length, max - out.size()))) > 0) out.write(buf, 0, n);
        return out.toByteArray();
    }
}
