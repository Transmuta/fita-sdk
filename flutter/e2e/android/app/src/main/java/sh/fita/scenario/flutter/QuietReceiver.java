package sh.fita.scenario.flutter;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Does nothing: it is what a push looks like to the process, which is born without a screen. */
public class QuietReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {}
}
