package sh.fita.scenario.rn

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Does nothing: it is what a push looks like to the process, which is born without a screen. */
class QuietReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent) = Unit
}
