package sh.fita.scenario.flutter;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.View;
import android.view.WindowManager;
import android.widget.EditText;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMessageCodec;
import io.flutter.plugin.platform.PlatformView;
import io.flutter.plugin.platform.PlatformViewFactory;
import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * The app of the end-to-end test. What came in the Intent (the step, the key, the host and the run) goes to
 * Dart's main; Dart returns the result through here, and it goes to Logcat (the fita-e2e tag, which
 * e2e/flutter.sh reads). "files" says what the SDKs kept in the app's folder (the Dart error, in
 * no_backup/fita-flutter, and the one from the Java part, in no_backup/fita), now and at launch, before the
 * SDKs turn on. "span" writes the name of a device trace to Logcat. "crashNative" throws an error in the Java part of the app, on the main thread, unhandled.
 */
public class MainActivity extends FlutterActivity {
    private static final String TAG = "fita-e2e";
    private Map<String, String> atOpen;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        // what was kept from the previous time, before Flutter (and the SDKs) start
        atOpen = saved(this);
        super.onCreate(savedInstanceState);
    }

    // a tap on the app's icon brings nothing: the key, the host and the run are the ones from the last step
    @Override
    public List<String> getDartEntrypointArgs() {
        return arguments(this, getIntent());
    }

    static List<String> arguments(Context context, Intent intent) {
        SharedPreferences last = context.getSharedPreferences("scenario", MODE_PRIVATE);
        List<String> args = new ArrayList<>();
        String step = intent.getStringExtra("step");
        args.add("step=" + (step != null ? step : ""));
        for (String name : new String[] {"key", "host", "release"}) {
            String value = intent.getStringExtra(name);
            if (value != null) last.edit().putString(name, value).commit();
            args.add(name + "=" + last.getString(name, ""));
        }
        return args;
    }

    // the activity goes away, and the process stays
    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        if (intent.getBooleanExtra("finish", false)) finish();
    }

    private static String read(File dir) {
        StringBuilder sb = new StringBuilder();
        File[] files = dir.listFiles();
        if (files == null) return "";
        for (File f : files) {
            if (!f.getName().endsWith(".json")) continue;
            try (InputStream in = new FileInputStream(f)) {
                ByteArrayOutputStream out = new ByteArrayOutputStream();
                byte[] buf = new byte[8192];
                int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                sb.append(new String(out.toByteArray(), StandardCharsets.UTF_8)).append('\n');
            } catch (Exception e) {
                // carries on
            }
        }
        return sb.toString();
    }

    static Map<String, String> saved(Context context) {
        Map<String, String> m = new HashMap<>();
        m.put("dart", read(new File(context.getNoBackupFilesDir(), "fita-flutter/errors")));
        m.put("native", read(new File(context.getNoBackupFilesDir(), "fita/errors")));
        return m;
    }

    @Override
    public void configureFlutterEngine(FlutterEngine engine) {
        super.configureFlutterEngine(engine);
        listen(this, engine.getDartExecutor().getBinaryMessenger(), atOpen);
        // for the session recording: a view of Android's own, with what it is given written in it
        engine.getPlatformViewsController().getRegistry().registerViewFactory("secret", new PlatformViewFactory(StandardMessageCodec.INSTANCE) {
            @Override
            public PlatformView create(Context context, int id, Object text) {
                EditText view = new EditText(context);
                view.setText(String.valueOf(text));
                return new PlatformView() {
                    @Override
                    public View getView() {
                        return view;
                    }

                    @Override
                    public void dispose() {}
                };
            }
        });
    }

    static void listen(Context context, BinaryMessenger messenger, Map<String, String> atOpen) {
        new MethodChannel(messenger, "scenario").setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "result":
                    Boolean ok = call.argument("ok");
                    String lines = call.argument("lines");
                    for (String line : (lines != null ? lines : "").split("\n")) Log.i(TAG, line);
                    Log.i(TAG, "FITA_E2E_END " + (Boolean.TRUE.equals(ok) ? "ok" : "failed"));
                    result.success(null);
                    break;
                case "span":
                    Log.i(TAG, "FITA_SPAN " + call.arguments);
                    result.success(null);
                    break;
                case "secure": // protects the window from screenshots, or not
                    int flag = WindowManager.LayoutParams.FLAG_SECURE;
                    ((MainActivity) context).getWindow().setFlags(Boolean.TRUE.equals(call.arguments) ? flag : 0, flag);
                    result.success(null);
                    break;
                case "folder": // which adb can read
                    result.success(String.valueOf(context.getExternalFilesDir("replay")));
                    break;
                case "files":
                    Map<String, Object> m = new HashMap<>(saved(context));
                    m.put("atOpen", atOpen);
                    result.success(m);
                    break;
                case "crashNative":
                    final String message = call.argument("message");
                    result.success(null);
                    new Handler(Looper.getMainLooper()).post(() -> {
                        throw new IllegalStateException(message);
                    });
                    break;
                default:
                    result.notImplemented();
            }
        });
    }
}
