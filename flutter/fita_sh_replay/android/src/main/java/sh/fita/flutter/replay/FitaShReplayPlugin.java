package sh.fita.flutter.replay;

import android.app.Activity;
import android.content.Context;
import android.net.ConnectivityManager;
import android.net.NetworkCapabilities;
import android.os.Build;
import android.os.PowerManager;
import android.os.Process;
import android.os.SystemClock;
import android.view.WindowManager;
import androidx.annotation.NonNull;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * What the session recording needs from Android: drawing the blocks into a WebP, whether the window is protected from
 * screenshots, and how the device is. Everything runs on a thread of its own, one call at a time.
 */
public final class FitaShReplayPlugin implements FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private MethodChannel channel;
    private Context app;
    private volatile Activity activity;
    private final Painter painter = new Painter();

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        app = binding.getApplicationContext();
        BinaryMessenger messenger = binding.getBinaryMessenger();
        channel = new MethodChannel(messenger, "sh.fita/flutter_replay", StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue());
        channel.setMethodCallHandler(this);
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        // the picture stays for the collector: a drawing may still be running on it
        channel.setMethodCallHandler(null);
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        try {
            switch (call.method) {
                case "draw":
                    result.success(draw(call));
                    break;
                case "secret":
                    result.success(isSecret());
                    break;
                case "wifi":
                    result.success(isOnWifi());
                    break;
                default:
                    result.notImplemented();
            }
        } catch (Throwable t) { // no memory for the picture, too: it never takes the app down
            result.error("fita", null, null);
        }
    }

    private Map<String, Object> draw(MethodCall call) {
        long before = SystemClock.currentThreadTimeMillis();
        int own = Process.getThreadPriority(Process.myTid());
        Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND);
        try {
            int width = call.argument("width");
            int height = call.argument("height");
            int[] blocks = call.argument("blocks");
            List<Map<String, Object>> pieces = call.argument("pieces");
            Map<String, Object> out = new HashMap<>();
            out.put("picture", painter.paint(width, height, blocks, pieces, isSecret(), call.argument("always")));
            PowerManager power = (PowerManager) app.getSystemService(Context.POWER_SERVICE);
            int heat = Build.VERSION.SDK_INT >= 29 ? power.getCurrentThermalStatus() : 0;
            out.put("calm", power.isPowerSaveMode() || heat >= 2);
            out.put("hot", heat >= 3);
            out.put("ms", (double) (SystemClock.currentThreadTimeMillis() - before));
            return out;
        } finally {
            Process.setThreadPriority(own); // the thread is Flutter's
        }
    }

    // without a window to ask, it may be
    private boolean isSecret() {
        Activity now = activity;
        return now == null || (now.getWindow().getAttributes().flags & WindowManager.LayoutParams.FLAG_SECURE) != 0;
    }

    // the app may not have asked for the permission to know, and then it throws
    @SuppressWarnings("deprecation") // the only way before Android 6
    private boolean isOnWifi() {
        ConnectivityManager net = (ConnectivityManager) app.getSystemService(Context.CONNECTIVITY_SERVICE);
        if (Build.VERSION.SDK_INT < 23) {
            android.net.NetworkInfo now = net.getActiveNetworkInfo();
            return now != null && (now.getType() == ConnectivityManager.TYPE_WIFI || now.getType() == ConnectivityManager.TYPE_ETHERNET);
        }
        NetworkCapabilities now = net.getNetworkCapabilities(net.getActiveNetwork());
        return now != null
                && (now.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || now.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET));
    }

    @Override
    public void onAttachedToActivity(@NonNull ActivityPluginBinding binding) {
        activity = binding.getActivity();
    }

    @Override
    public void onReattachedToActivityForConfigChanges(@NonNull ActivityPluginBinding binding) {
        activity = binding.getActivity();
    }

    @Override
    public void onDetachedFromActivity() {
        activity = null;
    }

    @Override
    public void onDetachedFromActivityForConfigChanges() {
        activity = null;
    }
}
