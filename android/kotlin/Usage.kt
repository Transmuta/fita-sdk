// The SDK's API seen from Kotlin: CI compiles this file against the package (the AAR's classes.jar) and the
// android.jar, with warnings as errors. It does not run: it only proves that what the README shows compiles.
package usage

import android.app.Application
import sh.fita.android.Fita
import sh.fita.android.FitaOptions
import sh.fita.android.RedactOptions

class ShopApp : Application() {
    override fun onCreate() {
        super.onCreate()
        Fita.init(this, "fita_br_pub_test1234567890")
    }
}

class OtherApp : Application() {
    override fun onCreate() {
        super.onCreate()
        Fita.init(
            this,
            FitaOptions()
                .key("fita_br_pub_test1234567890")
                .consent("pending")
                .redact(RedactOptions().allow("discard").patterns(false))
                .beforeSend { item -> if (item["type"] == "log") item else null },
        )
    }
}

fun use(id: String, email: String, error: Exception) {
    Fita.identify(id, mapOf("email" to email, "company" to "Shop X"))
    if (Fita.flag("free-shipping", false)) println("free shipping")
    val layout: String = Fita.variant("cart-layout", "old")
    Fita.track("purchased", mapOf("revenue" to 129.9, "order" to 88231))
    Fita.info("charging", mapOf("order" to 88231, "layout" to layout))
    Fita.warn("no fields")
    val event: String? = Fita.captureError(error, mapOf("order" to 88231))
    println(event)
    Fita.screen("checkout")
    Fita.consent(true)
    val ready: Boolean = Fita.ready(5000)
    val sent: Boolean = Fita.flush()
    val closed: Boolean = Fita.close(10_000)
    println("$ready $sent $closed ${Fita.VERSION}")
}
