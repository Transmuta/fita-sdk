package sh.fita.ktor

import io.ktor.server.application.Application
import io.ktor.server.routing.RoutingNode
import io.ktor.server.routing.RoutingRoot
import io.ktor.util.AttributeKey

/** The route template ("/order/{id}"), stored when routing finds the route. */
internal val ROUTE = AttributeKey<String>("sh.fita.ktor.route")

/** Stores the route template of each call, for the span name and the request metric. */
internal fun watchRoutes(application: Application) {
    application.monitor.subscribe(RoutingRoot.RoutingCallStarted) { call ->
        safely {
            var node: RoutingNode? = call.route
            val parts = ArrayList<String>()
            while (node != null) {
                val s = node.selector.toString()
                if (s.isNotEmpty() && !s.startsWith("(") && !s.startsWith("[")) parts.add(s)
                node = node.parent
            }
            val template = "/" + parts.reversed().joinToString("/").trim('/')
            call.attributes.put(ROUTE, template)
        }
    }
}
