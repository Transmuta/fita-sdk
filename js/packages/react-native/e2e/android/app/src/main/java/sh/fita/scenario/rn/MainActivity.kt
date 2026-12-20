package sh.fita.scenario.rn

import android.os.Bundle
import com.facebook.react.ReactActivity
import com.facebook.react.ReactActivityDelegate
import com.facebook.react.defaults.DefaultReactActivityDelegate

/** The app's screen: the test's step (`am start --es step scenario`) reaches JavaScript in the initial props. */
class MainActivity : ReactActivity() {
  override fun getMainComponentName(): String = "FitaScenario"

  override fun createReactActivityDelegate(): ReactActivityDelegate =
      object : DefaultReactActivityDelegate(this, mainComponentName) {
        override fun getLaunchOptions(): Bundle =
            Bundle().apply { putString("step", plainActivity.intent?.getStringExtra("step") ?: "") }
      }
}
