# sh.fita:fita-spring-boot-starter

[Fita](https://fita.sh) in Spring Boot, without code: logs, errors, metrics, the user of each request and traces. Spring Boot 3.5 to 4.2 (3.5 left open support in June 2026 and stays in Fita until December, 6 more months, like the other runtimes), Java 17 or newer.

```kotlin
implementation("sh.fita:fita-spring-boot-starter:0.1.0")
implementation("sh.fita:fita-tracing:0.1.0") // optional: traces, through Spring's OpenTelemetry
```

```properties
# application.properties: only the key (FITA_KEY wins)
fita.key=${FITA_KEY:}
```

- **It turns on at the beginning of startup**, right after Spring's logging, with `application.properties` (`fita.key`, `fita.host`, `fita.region`, `fita.service`, `fita.env`, `fita.release`, `fita.log-level`, `fita.sample-rate`, `fita.metrics`, and the other options of the [SDK](../README.md) with dashes: `fita.trace-propagation-targets`, `fita.ignore-paths`, `fita.ignore-errors`, `fita.burst-max`, `fita.redact-allow`, `fita.buffer-bytes=40MB`…); the `FITA_*` variables win. Without `fita.service`, `OTEL_SERVICE_NAME` applies, and then `spring.application.name`. The startup log, and the error that keeps the app from starting, are already sent. If the app called `Fita.init` before, that one stands.
- **Logs:** Fita's appender goes into the app's Logback or Log4j2 (`fita.logs=false` removes it), and `java.util.logging` arrives only once, through Spring Boot's bridge.
- **The user:** each request runs as Spring Security's (or the server's) authenticated user, and its logs, errors, events and flags carry the id. **On by default**, and only the id is sent (the `getName()` of the `Authentication`: the login, or the `sub` of a JWT), nothing else about the user. For another id (the account number instead of the e-mail), a `FitaUserResolver` bean; to turn it off, `fita.user=false`. `@Async` and Spring's executor carry the user along (Fita's `TaskDecorator`, if the app does not have one).
- **Errors:** an error that escapes a request and one Spring turns into a 5xx response (`@ExceptionHandler`, `@ResponseStatus`, the resolvers) are sent only once, even if the app also calls `Fita.captureError`. A 4xx, a rejected login and a client that gave up are left out. The response is the same as without Fita (`fita.errors=false` turns it off). It carries the method and the route's template.
- **The steps:** each request has its own fields and its own last steps: its logs and the calls it made with `RestTemplate`, `RestClient` and `WebClient`, from a bean or from Spring's builder.
- **Scheduled methods:** each run of a `@Scheduled` is a request of its own, and an error that escapes it is sent.
- **Metrics:** the duration of each request (`http.server.request.duration`, in seconds), in Spring MVC and in WebFlux, by method, route and status, with or without traces. The route is the template (`/orders/{id}`), and the URL is never sent; what Spring Security rejected and a URL that does not exist count without the route. The health probe, the metrics scrape (Actuator's included) and the static files stay out, here and in the traces. Those of the process are sent along. `fita.metrics=app` keeps only those from `Fita.metric`, and `off` turns them all off; how much they weigh is in the [SDK's README](../README.md).
- **WebFlux:** an error that escapes is sent the same way; the user comes with `io.micrometer:context-propagation` and `spring.reactor.context-propagation=auto`. An error that a WebFlux `@ExceptionHandler` turns into a 5xx is up to the app. `FitaReactor.withUser`, `withFields`, `span` and `withHeartbeat` do for a `Mono` or a `Flux` what those of `Fita` do for a body that runs right away.
- **Traces:** with `sh.fita:fita-tracing` and Micrometer Tracing with OpenTelemetry (`micrometer-tracing-bridge-otel` in Boot 3.5, `spring-boot-starter-opentelemetry` in 4), Fita's processor goes into the `SdkTracerProvider` Spring builds: there is a single OpenTelemetry (`fita.tracing=false` removes it). Leave `management.tracing.sampling.probability=1.0` and use `fita.sample-rate` for the fraction: Fita decides at the end of each trace, and a request with an error is always sent whole. The `traceparent` of the app's calls goes only to `fita.trace-propagation-targets`, and to none by default.

`fita.enabled=false` turns everything off. Why the user comes on: it is what lets Fita compare errors and slowness by flag variant, and the flag decide by the user; all that leaves is the id the app itself chose for them, as in a `withUser` written by hand, and PHP (Laravel) already does it this way.

The full documentation is at https://fita.sh/docs/sdk.
