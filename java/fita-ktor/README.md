# sh.fita:fita-ktor

[Fita](https://fita.sh) in Ktor: the `install(Fita)` plugin and the whole SDK, with a single import. Ktor 3.3 or newer (up to 4.0), the app's own; Java 11 or newer.

```kotlin
implementation("sh.fita:fita-ktor:0.1.0")
implementation("sh.fita:fita-tracing:0.1.0") // optional: traces
```

```kotlin
import sh.fita.ktor.Fita

fun main() {
    Fita.init() // the secret key comes from FITA_KEY
    embeddedServer(Netty, port = 8080) {
        install(Fita) // after the login (Authentication), in any order with StatusPages
        routing {
            authenticate("account") {
                post("/v1/checkout") {
                    if (Fita.flag("free-shipping", false)) applyFreeShipping()
                    Fita.info("charged", mapOf("order" to 88231))
                    call.respond(HttpStatusCode.OK)
                }
            }
        }
    }.start(wait = true)
}
```

- **The user:** the whole call runs as the logged-in user (`UserIdPrincipal` and `JWTPrincipal` on their own; another principal with `install(Fita) { userId { call -> ... } }`), including the coroutines it starts: logs, errors, events and flags carry the id. Only the id is sent. `user = false` turns it off. Outside a route, `Fita.withUser(id) { ... }` does the same in a coroutine.
- **In a coroutine:** `Fita.withUser`, `Fita.withFields`, `Fita.span` and `Fita.withHeartbeat` take `suspend` bodies, go with the coroutine from thread to thread and end with it. A `Flow` returned from one has not run yet: collect it inside.
- **Errors:** an error that escapes a route and becomes a 5xx (with or without `StatusPages`) is sent only once, with the user; what becomes a 4xx and a call the client dropped are left out, and the response is the usual one (`errors = false` turns it off). It carries the method, the route's template, the fields and the last steps of its own call.
- **Metrics:** the duration of each call (`http.server.request.duration`, in seconds), by method, route and status, with or without traces. The route is the template (`/order/{id}`), and the URL is never sent. The health probe, the metrics scrape and the static files stay out, here and in the traces. The app's own: `Fita.metric("orders", 1, mapOf("gateway" to "pix"), MetricType.COUNTER)`. `FITA_METRICS=app` keeps only those, and `off` turns them all off; how much they weigh is in the [SDK's README](../README.md).
- **Traces:** with `sh.fita:fita-tracing` and the app's OpenTelemetry, each call becomes a server span (`GET /order/{id}`), continuing the caller's `traceparent`, with the user, the flags and the `token` in the URL hidden. The calls of Ktor's client become steps when the app's OpenTelemetry traces them. With the OpenTelemetry javaagent, which already traces Ktor, the plugin does not open another one; with another plugin that traces Ktor, use `tracing = false`.

The full documentation is at https://fita.sh/docs/sdk.
