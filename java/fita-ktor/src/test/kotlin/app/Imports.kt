package app

import io.ktor.server.application.Application
import io.ktor.server.application.install
import sh.fita.ktor.Fita

// a single import: the plugin and the SDK
fun Application.module() {
    install(Fita)
    if (Fita.flag("free-shipping", false)) Fita.info("free shipping", mapOf("order" to 1))
}
