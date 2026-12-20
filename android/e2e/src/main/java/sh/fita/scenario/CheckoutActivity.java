package sh.fita.scenario;

import android.app.Activity;
import android.os.Bundle;
import android.widget.TextView;

/** The {@code checkout} screen: the SDK catches it by itself, through the Activity's life cycle. */
public class CheckoutActivity extends Activity {
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        TextView text = new TextView(this);
        text.setText("checkout");
        setContentView(text);
    }
}
