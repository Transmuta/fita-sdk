package sh.fita.flutter;

import android.app.Application;
import android.content.Context;
import android.content.pm.PackageInfo;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.os.SystemClock;
import android.util.Log;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.renderer.FlutterRenderer;
import io.flutter.embedding.engine.renderer.FlutterUiDisplayListener;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import java.io.File;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.Map;
import sh.fita.android.Fita;
import sh.fita.android.FitaBridge;
import sh.fita.android.FitaOptions;

/**
 * The Android part of fita_sh. Dart asks here for what only Android knows (the app's folder outside the backup, the
 * app's version, the device, when the process started) and turns on Fita's Android SDK only for crashes in the Java
 * part of the app and the ANR ({@link FitaBridge}). It also tells Dart how long the app took to open
 * ({@link FitaStartProvider}). No call here returns an error to Dart: what fails becomes an empty answer.
 */
public final class FitaShPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler, FlutterUiDisplayListener {
    private static final String TAG = "fita";
    private MethodChannel channel;
    private Context context;
    private FlutterRenderer renderer;
    // Dart waits for the next start of the app
    private MethodChannel.Result nextStart;

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        context = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), "sh.fita/flutter");
        channel.setMethodCallHandler(this);
        try {
            // Flutter's own: the binding only has it as TextureRegistry
            Object textures = binding.getTextureRegistry();
            if (!(textures instanceof FlutterRenderer)) return;
            FlutterRenderer it = (FlutterRenderer) textures;
            // one that is already on the screen calls the listener right away
            if (it.isDisplayingFlutterUi()) FitaStartProvider.drawnBefore();
            it.addIsDisplayingFlutterUiListener(this);
            renderer = it;
        } catch (Throwable e) {
            // no start is measured, and the app carries on
        }
    }

    @Override
    public void onFlutterUiDisplayed() {
        try {
            FitaStartProvider.drawn(this::started);
        } catch (Throwable e) {
            // this start is not measured
        }
    }

    @Override
    public void onFlutterUiNoLongerDisplayed() {}

    // without Dart waiting, the start is thrown away
    private void started(boolean cold, long at, long ms) {
        MethodChannel.Result waiting = nextStart;
        nextStart = null;
        if (waiting == null) return;
        Map<String, Object> start = new HashMap<>();
        start.put("cold", cold);
        start.put("at", at);
        start.put("ms", ms);
        waiting.success(start);
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        if (channel != null) channel.setMethodCallHandler(null);
        channel = null;
        nextStart = null;
        if (renderer != null) renderer.removeIsDisplayingFlutterUiListener(this);
        renderer = null;
    }

    @Override
    public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        try {
            switch (call.method) {
                case "info":
                    result.success(info());
                    return;
                case "start":
                    start(call);
                    result.success(null);
                    return;
                case "scope":
                    scope(call);
                    result.success(null);
                    return;
                case "close":
                    close(call, result);
                    return;
                case "nextStart":
                    nextStart = result;
                    return;
                case "online":
                    online(result);
                    return;
                case "drawn":
                    // here the engine itself says when its first frame is on the screen
                    result.success(null);
                    return;
                default:
                    result.notImplemented();
            }
        } catch (Throwable e) {
            Log.w(TAG, "internal error in " + call.method + ", the app carries on: " + e);
            result.success(null);
        }
    }

    private static String text(Object value) {
        return value instanceof String && !((String) value).isEmpty() ? (String) value : null;
    }

    @SuppressWarnings("deprecation")
    private Map<String, Object> info() {
        Map<String, Object> m = new HashMap<>();
        // outside the backup: a backup restored on another device does not bring this one's id or queue along
        File base = context.getNoBackupFilesDir();
        if (base != null) m.put("dir", new File(base, "fita-flutter" + processSuffix()).getAbsolutePath());
        m.put("os", "Android");
        m.put("osVersion", Build.VERSION.RELEASE);
        m.put("apiLevel", Build.VERSION.SDK_INT);
        m.put("family", "Android");
        m.put("manufacturer", Build.MANUFACTURER);
        m.put("brand", Build.BRAND);
        m.put("model", Build.MODEL);
        String[] abis = Build.SUPPORTED_ABIS;
        if (abis != null && abis.length > 0) m.put("arch", abis[0]);
        m.put("appId", context.getPackageName());
        try {
            PackageInfo p = context.getPackageManager().getPackageInfo(context.getPackageName(), 0);
            m.put("appVersion", p.versionName);
            m.put("appBuild", Build.VERSION.SDK_INT >= 28 ? Long.toString(p.getLongVersionCode()) : Integer.toString(p.versionCode));
        } catch (Exception e) {
            // without the app's version
        }
        if (Build.VERSION.SDK_INT >= 24) {
            long since = SystemClock.uptimeMillis() - Process.getStartUptimeMillis();
            if (since >= 0) m.put("processStart", System.currentTimeMillis() - since);
        }
        return m;
    }

    // the app's process (an app with android:process has more than one, and each one keeps its own queue)
    private String processSuffix() {
        if (Build.VERSION.SDK_INT < 28) return "";
        String process = Application.getProcessName();
        if (process == null || process.equals(context.getPackageName())) return "";
        int colon = process.indexOf(':');
        return "-" + (colon >= 0 ? process.substring(colon + 1) : process).replaceAll("[^A-Za-z0-9_.-]", "_");
    }

    private void start(MethodCall call) {
        Boolean crashes = call.argument("crashes");
        Boolean hangs = call.argument("hangs");
        FitaOptions o = new FitaOptions()
                .key(text(call.argument("key")))
                .host(text(call.argument("host")))
                .env(text(call.argument("env")))
                .release(text(call.argument("release")))
                .service(text(call.argument("service")))
                .captureUncaught(!Boolean.FALSE.equals(crashes))
                .anr(!Boolean.FALSE.equals(hangs));
        FitaBridge.start(context, o);
    }

    private void scope(MethodCall call) {
        Map<String, String> flags = new LinkedHashMap<>();
        Object raw = call.argument("flags");
        if (raw instanceof Map) {
            for (Map.Entry<?, ?> e : ((Map<?, ?>) raw).entrySet()) {
                if (e.getKey() instanceof String && e.getValue() instanceof String) {
                    flags.put((String) e.getKey(), (String) e.getValue());
                }
            }
        }
        FitaBridge.scope(text(call.argument("userId")), flags, text(call.argument("screen")));
    }

    // the Android SDK's close waits for the send: on a separate thread, and the answer comes back on the main one
    private void close(MethodCall call, final MethodChannel.Result result) {
        Number timeout = call.argument("timeoutMs");
        final long ms = timeout != null ? Math.max(0, timeout.longValue()) : 2000;
        final Handler main = new Handler(Looper.getMainLooper());
        background("fita-close", () -> {
            boolean ok;
            try {
                ok = Fita.close(ms);
            } catch (Throwable e) {
                ok = false;
            }
            final boolean done = ok;
            main.post(() -> result.success(done));
        });
    }

    // the system's sockets are not for the main thread
    private static void online(final MethodChannel.Result result) {
        final Handler main = new Handler(Looper.getMainLooper());
        background("fita-route", () -> {
            Boolean online = Route.exists();
            main.post(() -> result.success(online));
        });
    }

    static void background(String name, Runnable run) {
        Thread t = new Thread(run, name);
        t.setDaemon(true);
        t.start();
    }
}
