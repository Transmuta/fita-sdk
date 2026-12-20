package sh.fita.scenario.flutter;

import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;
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
 * SDKs turn on. "crashNative" throws an error in the Java part of the app, on the main thread, unhandled.
 */
public class MainActivity extends FlutterActivity {
    private static final String TAG = "fita-e2e";
    private Map<String, String> atOpen;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        // what was kept from the previous time, before Flutter (and the SDKs) start
        atOpen = saved();
        super.onCreate(savedInstanceState);
    }

    @Override
    public List<String> getDartEntrypointArgs() {
        List<String> args = new ArrayList<>();
        for (String name : new String[] {"step", "key", "host", "release"}) {
            String value = getIntent().getStringExtra(name);
            args.add(name + "=" + (value != null ? value : ""));
        }
        return args;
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

    private Map<String, String> saved() {
        Map<String, String> m = new HashMap<>();
        m.put("dart", read(new File(getNoBackupFilesDir(), "fita-flutter/errors")));
        m.put("native", read(new File(getNoBackupFilesDir(), "fita/errors")));
        return m;
    }

    @Override
    public void configureFlutterEngine(FlutterEngine engine) {
        super.configureFlutterEngine(engine);
        new MethodChannel(engine.getDartExecutor().getBinaryMessenger(), "scenario").setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "result":
                    Boolean ok = call.argument("ok");
                    String lines = call.argument("lines");
                    for (String line : (lines != null ? lines : "").split("\n")) Log.i(TAG, line);
                    Log.i(TAG, "FITA_E2E_END " + (Boolean.TRUE.equals(ok) ? "ok" : "failed"));
                    result.success(null);
                    break;
                case "files":
                    Map<String, Object> m = new HashMap<>(saved());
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
