package sh.fita.reactnative.replay;

import android.app.Activity;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import com.facebook.react.bridge.ReactApplicationContext;
import com.facebook.react.bridge.ReadableArray;
import com.facebook.react.module.annotations.ReactModule;
import sh.fita.android.FitaBridge;
import sh.fita.android.replay.FitaReplay;
import sh.fita.android.replay.FitaReplayBridge;

/**
 * What JavaScript tells the session recording: when to start, whose visit it is, and the errors. The settings from Fita,
 * the pictures and the sending are all of the Android SDK's, which {@code @fita-sh/react-native} starts before this.
 */
@ReactModule(name = ReplayModule.NAME)
public final class ReplayModule extends NativeFitaReactNativeReplaySpec {
    public static final String NAME = "FitaReactNativeReplay";

    public ReplayModule(ReactApplicationContext context) {
        super(context);
    }

    @Override
    public String getName() {
        return NAME;
    }

    private static void safely(Runnable what) {
        try {
            what.run();
        } catch (Throwable e) {
            Log.w("fita", "the session recording failed, the app carries on: " + e);
        }
    }

    @Override
    public void start(ReadableArray ignoreScreens) {
        safely(() -> {
            String[] names = new String[ignoreScreens.size()];
            for (int i = 0; i < names.length; i++) names[i] = ignoreScreens.getString(i);
            FitaReplay.ignoreScreens(names);
        });
        ReactApplicationContext context = getReactApplicationContext();
        // there, the activity is either in front, and React Native knows it, or still to come
        new Handler(Looper.getMainLooper()).post(() -> safely(() -> {
            FitaReplayBridge.use(new ReactViews());
            Activity activity = context.getCurrentActivity();
            FitaReplay.install(activity != null ? activity : context.getApplicationContext());
        }));
    }

    @Override
    public void visit(String visitorId, String sessionId, double startedAt) {
        boolean consented = !visitorId.isEmpty() && !sessionId.isEmpty();
        safely(() -> FitaBridge.visit(consented ? visitorId : null, consented ? sessionId : null, (long) startedAt));
    }

    @Override
    public void failed(String message, String where) {
        safely(() -> FitaBridge.failed(message, where));
    }

    @Override
    public void off() {
        safely(FitaReplay::off);
    }
}
