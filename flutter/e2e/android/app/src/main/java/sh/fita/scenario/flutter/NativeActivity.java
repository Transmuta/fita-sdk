package sh.fita.scenario.flutter;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.widget.FrameLayout;
import android.widget.TextView;
import io.flutter.embedding.android.FlutterView;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.embedding.engine.dart.DartExecutor;

/** A native screen, with a Flutter engine already running behind it, which only comes to the screen 3 s later. */
public class NativeActivity extends Activity {
    private FlutterEngine engine;
    private FlutterView flutter;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        engine = new FlutterEngine(getApplicationContext());
        MainActivity.listen(getApplicationContext(), engine.getDartExecutor().getBinaryMessenger(), MainActivity.saved(this));
        engine.getDartExecutor().executeDartEntrypoint(
                DartExecutor.DartEntrypoint.createDefault(), MainActivity.arguments(this, getIntent()));
        FrameLayout screen = new FrameLayout(this);
        TextView text = new TextView(this);
        text.setText("native screen");
        screen.addView(text);
        setContentView(screen);
        screen.postDelayed(() -> {
            if (engine == null) return;
            flutter = new FlutterView(this);
            screen.addView(flutter);
            flutter.attachToFlutterEngine(engine);
        }, 3000);
    }

    @Override
    protected void onResume() {
        super.onResume();
        engine.getLifecycleChannel().appIsResumed();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        if (intent.getBooleanExtra("finish", false)) finish();
    }

    @Override
    protected void onDestroy() {
        if (flutter != null) flutter.detachFromFlutterEngine();
        engine.destroy();
        engine = null;
        super.onDestroy();
    }
}
