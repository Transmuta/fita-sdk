package sh.fita.scenario;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.util.Log;
import android.widget.TextView;
import org.json.JSONObject;
import sh.fita.android.Fita;
import sh.fita.android.FitaOptions;
import sh.fita.android.replay.FitaReplay;

/**
 * The app opened as the user opens it, and not through instrumentation, whose process is not born for a screen. It writes
 * each start of the device's traces that arrived to the log, where {@code e2e/android.sh starts} reads it. With a {@code
 * host} (and a {@code key} and a {@code release}), they go to that Fita, and the app opens the checkout by itself, or the
 * screen of the session recording's test ({@code open} with {@code shop}). With {@code replay}, the recording is on.
 */
public class LaunchActivity extends Activity {
    private static FakeFita fita;

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        TextView text = new TextView(this);
        text.setText("the shop");
        setContentView(text);
        String host = getIntent().getStringExtra("host");
        if (host != null) {
            Fita.init(this, new FitaOptions().key(getIntent().getStringExtra("key")).host(host).release(getIntent().getStringExtra("release")));
            if (getIntent().getBooleanExtra("replay", false)) FitaReplay.install(this);
            boolean shop = "shop".equals(getIntent().getStringExtra("open"));
            Intent next = new Intent(this, shop ? ReplayActivity.class : CheckoutActivity.class);
            text.postDelayed(() -> startActivity(next.putExtra("what", "shop").putExtra("secret", "47119034")), 2000);
            return;
        }
        if (fita != null) return;
        try {
            fita = new FakeFita();
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
        Fita.init(this, new FitaOptions().key("fita_br_pub_test1234567890").host(fita.host()));
        new Thread(LaunchActivity::tell, "starts").start();
    }

    private static void tell() {
        int told = 0;
        try {
            while (true) {
                Thread.sleep(200);
                Fita.flush(1000);
                for (; told < fita.spans().size(); told++) {
                    JSONObject span = fita.spans().get(told);
                    Log.i("fita-starts", span.getString("name") + " " + FakeFita.millis(span) + " ms");
                }
            }
        } catch (Exception e) {
            Log.e("fita-starts", "stopped", e);
        }
    }
}
