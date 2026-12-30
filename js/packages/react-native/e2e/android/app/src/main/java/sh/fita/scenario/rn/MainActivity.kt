package sh.fita.scenario.rn

import android.content.Intent
import android.os.Bundle
import com.facebook.react.ReactActivity
import com.facebook.react.ReactActivityDelegate
import com.facebook.react.defaults.DefaultReactActivityDelegate

/** The app's screen: the test's step (`am start --es step scenario`) reaches JavaScript in the initial props. */
class MainActivity : ReactActivity() {
  /** `am start --ez finish true`: the activity goes away and the process stays, as when the system destroys it. */
  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    if (intent.getBooleanExtra("finish", false)) finish()
  }

  override fun getMainComponentName(): String = "FitaScenario"

  override fun createReactActivityDelegate(): ReactActivityDelegate =
      object : DefaultReactActivityDelegate(this, mainComponentName) {
        override fun getLaunchOptions(): Bundle =
            Bundle().apply { putString("step", plainActivity.intent?.getStringExtra("step") ?: "") }
      }
}
