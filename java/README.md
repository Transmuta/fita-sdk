# sh.fita:fita

The [Fita](https://fita.sh) SDK for the JVM, in Java and in Kotlin: logs, errors, metrics, Analytics and Flags, in a package without dependencies (only the standard library). It requires Java 11 or newer.

```kotlin
// Gradle
implementation("sh.fita:fita:0.2.0")
implementation("sh.fita:fita-tracing:0.2.0") // traces, through the app's OpenTelemetry
```

| Package | What for | The app's library |
|---|---|---|
| `sh.fita:fita` | the SDK, with no dependency at all | |
| `sh.fita:fita-tracing` | traces | OpenTelemetry `[1.40.0,2.0.0)` |
| `sh.fita:fita-logback` | the Logback appender ([README](fita-logback/README.md)) | Logback `[1.5.18,2.0.0)` |
| `sh.fita:fita-log4j2` | the Log4j2 appender ([README](fita-log4j2/README.md)) | Log4j2 `[2.24.3,3.0.0)` |
| `sh.fita:fita-spring-boot-starter` | Spring Boot without code ([README](fita-spring-boot-starter/README.md)) | Spring Boot `[3.5.0,5.0.0)`, Java 17 |
| `sh.fita:fita-ktor` | `install(Fita)` in Ktor ([README](fita-ktor/README.md)) | Ktor `[3.3.0,4.0.0)` |

Each integration has the library as the app's dependency, in a version range: the app decides the version, and `sh.fita:fita` still has no dependency.

```xml
<!-- Maven -->
<dependency>
  <groupId>sh.fita</groupId>
  <artifactId>fita</artifactId>
  <version>0.2.0</version>
</dependency>
```

```java
Fita.init(new FitaOptions().service("checkout")); // the secret key comes from FITA_KEY

void checkout(Order order, User user) {
    Fita.withUser(user.id(), () -> {
        if (Fita.flag("free-shipping", false)) applyFreeShipping(order);
        try {
            charge(order);
            Fita.info("charged", Map.of("order", order.id()));
        } catch (GatewayException err) {
            Fita.captureError(err, Map.of("order", order.id()));
            throw err;
        }
    });
}
```

```kotlin
Fita.withUser(user.id) {
    if (Fita.flag("free-shipping", false)) applyFreeShipping(order)
    Fita.info("charged", mapOf("order" to order.id))
}
```

- **Logs:** `Fita.debug/info/warn/error(message, fields)`, or with an error in place of the fields (`Fita.error("payment failed", err)`), which goes with its stack and its causes, and what the app writes through `java.util.logging` (the level the app configured applies), through Logback (`sh.fita:fita-logback`) and through Log4j2 (`sh.fita:fita-log4j2`). A line written alone as a JSON object with a `message` or `msg` becomes that message, with its level (`level` or `severity`) and the rest as fields. The minimum level is `info` in `production` and `debug` elsewhere (`FITA_LOG_LEVEL`).
- **Errors:** `Fita.captureError(err, fields)`, with the `getCause()` chain and the stack, and with the errors gathered in it (`getSuppressed()` and the `getNextException()` of an `SQLException`). Each error is sent only once, wherever it comes from. The code and the names the database driver puts on it go as fields (`error.code: 23505`, `error.constraint`, `error.table`), and what holds a row's values (the `Detail:` pgjdbc adds to the message) does not. An error nobody handled is sent on its own (through `Thread.setDefaultUncaughtExceptionHandler`, without removing the handler the app already had), and the process ends as it would without the SDK: with 1, if it was on the `main` thread.
- **Flags:** `Fita.flag(name, fallback)` and `Fita.variant(name, fallback)` answer right away, with the rules in memory. To wait for the rules at startup, `Fita.ready(5000)`. `Fita.getBrowserFlags()` gives the flags Fita marks for the browser, decided for this user, for the page's first paint; write it with `Fita.toHtmlJson(...)`, which escapes what could close the `<script>`. `Fita.getAllFlags()` gives every flag, for the server's own use: never put it in the page. Neither counts as an exposure.
- **Analytics:** `Fita.track(event, properties)` and `Fita.identify(id, Map.of("email", ..., "company", ..., "properties", Map.of("plan", "pro")))`. The properties only decide flags; the ones to keep on the person's page are named in `keepProperties("plan")`.
- **Metrics:** `Fita.metric(name, value, labels)`, and those of the process and of the requests on their own (below).
- **The user:** inside `Fita.withUser(id, () -> ...)`, logs, errors, events and flags carry the user and the variant of each flag evaluated. `Fita.withUser(id, Map.of("properties", Map.of("plan", "pro")), () -> ...)` also says who they are, for the flag rules by property. With nobody signed in (`null`), the body runs just the same. It applies to the thread that runs the body, and an error of a `CompletableFuture` it returns still carries the user. To return a value in Kotlin, `Fita.withUser(id, Supplier { ... })`.
- **The user on another thread:** `Fita.wrap(task)` (a `Runnable`, `Callable` or `Supplier`) carries the current user, the flags they saw and, with tracing, the trace context to the thread that runs the task; `Fita.wrap(executor)` does that with each task of an `Executor` or `ExecutorService`. What counts is the moment of the `wrap`. With a lambda, state the type (`Fita.wrap((Runnable) () -> ...)`), because it would fit all three.
- **The request's context:** `Fita.withFields(Map.of("tenant", "acme"), () -> ...)` puts fields on every log and error inside; nested ones add up, and the inner ones win. The last 50 steps of the request (its logs, and its outgoing HTTP calls with the method, the address without the query and without what can be a secret in the path, and the status) go with its error as breadcrumbs. They are kept per request, never for the whole process: a request of Spring or Ktor, a `withUser`, a `withFields` and a Lambda invocation are each one. The calls seen are those of `Fita.wrap(httpClient)`, those of Spring's clients (with the starter) and those with a client span in OpenTelemetry.
- **Spans of your own:** `Fita.span("charge", Map.of("order", id), () -> charge(order))`, with `fita-tracing`; without it, it only runs the body.
- **Heartbeats:** `Fita.heartbeat("nightly-backup")` says a job ran, and `Fita.withHeartbeat("nightly-backup", () -> backup.run())` runs it and says how it went, with the duration. The heartbeat with that slug in Monitors has to accept the project's key (an option in it, off by default).
- **What ends later:** `span` and `withHeartbeat` follow a `CompletableFuture` (or another `CompletionStage`) to its end. What only runs when someone asks (a `Stream`, a `Mono`, a `Flux`, a Kotlin `Flow`) is never run by the SDK: finish it inside the body, or use `FitaReactor` (in the Spring Boot starter). `withHeartbeat` sends nothing about one of those, or about a plain `Future`, and warns.
- **AWS Lambda:** `return FitaLambda.handle(() -> charge(event));` inside `handleRequest`. It waits up to 2 s for what the invocation sent before answering, and sends an error that escapes. It needs no AWS library.
- **Traces:** with `sh.fita:fita-tracing`, each request OpenTelemetry traces becomes a trace, with its logs, errors and flags. If you already build OpenTelemetry, add `FitaTracing.spanProcessor()` to your `SdkTracerProvider`; if you use autoconfiguration, write nothing; if you use the javaagent, add the `fita-tracing` jar as an extension (`-Dotel.javaagent.extensions=fita-tracing-0.2.0.jar`); if you have none of them, call `FitaTracing.start()`. The `traceparent` of an outgoing HTTP call goes only to the addresses in `tracePropagationTargets("api.example.com", "*.internal.example")`, and **to none by default**; a message in a queue always carries it. If you build OpenTelemetry yourself, put `FitaTracing.propagator(...)` around your propagator for that, and give `FitaTracing.use(openTelemetry)` for `Fita.span` if it is not the global one. There is always a single OpenTelemetry. It belongs to the app, in a version range (`[1.40.0,2.0.0)`): you update it in your normal flow. The fraction of requests comes from `FITA_SAMPLE_RATE`, from `new FitaOptions().sampleRate(0.1)` or from `FitaTracing.start(0.1)`, in that order (without any, 1). **A request with an error is always sent whole**, sampled or not: the spans of an unsampled trace stay in memory until the trace ends, and are sent if any span had an error; if the root span ends without an error, they leave memory without being sent. An error is the error status, `error.type`, the `exception` event or a server 5xx (the 5xx of an outgoing call only counts with the error status). There are caps (1,000 spans per trace, 1,000 traces waiting, 50,000 spans held in total, a 60 s wait): past one of them, a trace without an error is left out and the SDK warns once. Sampling is by `trace_id`, with the same cut in every language; the `sampled` mark of a `traceparent` that comes from outside does not decide (browsers and mobile apps mark them all).
- **Without touching the code** (raw JDBC, third-party HTTP clients): the OpenTelemetry agent, with `fita-tracing` as an extension. Fita has no agent of its own:

  ```sh
  java -javaagent:opentelemetry-javaagent.jar \
       -Dotel.javaagent.extensions=fita-tracing-0.2.0.jar \
       -Dotel.traces.exporter=none -Dotel.metrics.exporter=none -Dotel.logs.exporter=none \
       -cp "app.jar:fita-0.2.0.jar" com.example.Main
  ```

  `opentelemetry-javaagent.jar` is the one from the OpenTelemetry project (`io.opentelemetry.javaagent:opentelemetry-javaagent`, in the version the app chooses, 1.40 or newer); the spans only leave through Fita, and the `-Dotel.*.exporter=none` options turn off the agent's default sending to a local OTLP.
- **The end of the process:** the SDK's threads are daemon and do not hold the process. At the end of `main`, on `System.exit` and on `SIGTERM`, the SDK waits up to 2 s for the requests, without changing the exit code. In a function outside Lambda, call `Fita.flush()` at the end.

## Metrics

```java
Fita.metric("queue.emails", queue.size());                                    // the last value of the minute
Fita.metric("orders", 1, Map.of("gateway", "pix"), MetricType.COUNTER);       // the sum of the calls
Fita.metric("charge.duration", 0.84, Map.of(), MetricType.HISTOGRAM, "s");    // for the p95
```

The SDK adds up in the process and sends one point per combination of labels every minute: calling it on every request is cheap (less than a microsecond, with no lock between threads). What changes on each one (the order id, the e-mail) cannot be a label: past 500 combinations per metric, new ones add up in a single row, and the SDK warns on stderr. A label is text, a number, a boolean or an `enum`.

On their own, with OpenTelemetry's names:

- **requests:** `http.server.request.duration`, in seconds, by method, route and status, without needing traces, with `fita-spring-boot-starter` (Spring MVC and WebFlux) or `fita-ktor`. The route is the template (`/orders/{id}`), and the URL is never sent. Outside of them (the JDK's `HttpServer`, another framework), requests are not measured. The health probes and the metrics scrape (`/health`, `/healthz`, `/ready`, `/readyz`, `/livez`, `/metrics`) and a GET to a static file become neither a trace nor a point here;
- **the process:** `process.cpu.utilization`, `process.memory.usage`, `jvm.memory.used` (`heap` and `non_heap`), `jvm.gc.duration` and `jvm.thread.count`. Java does not give `process.memory.usage`, and the SDK reads it from `/proc`: outside Linux, it is not sent. In a function (Lambda, Cloud Run), none is sent.

Metrics count towards the plan's GB, 30 bytes per point (a histogram, one point per bucket): those of the process come to some 30 to 45 MB a month per process, and each route in use, up to 20 MB. `new FitaOptions().metrics("app")` (or `FITA_METRICS=app`) keeps only those from `Fita.metric`, and `off` turns them all off.

## Configuration

The configuration (`new FitaOptions()`, and the `FITA_*` variables win over the code): `key`, `service` (without it, `OTEL_SERVICE_NAME`, then the `Implementation-Title` in the manifest of the app's jar, and at last `java`), `env` (`production`; in `development`, it writes to the console what it would send, and does not send it), `release`, `region` (`br`, `us` or `de`; the key's wins, with a warning), `host`, `logLevel`, `sampleRate`, `metrics` (`all`, `app` or `off`), `batch(new BatchOptions().interval(...).maxItems(...).maxBytes(...))` (1 s, 500 items or 1 MB, which are also the cap; a value outside becomes the limit, with a warning), `redact`, `beforeSend`, `bufferBytes`, `enabled`, and:

- `tracePropagationTargets` (`FITA_TRACE_PROPAGATION_TARGETS`): who gets the `traceparent`: a host, `*.example.com`, the beginning of a URL, a `Pattern`, or `*` for all.
- `ignorePaths("/ping")` (`FITA_IGNORE_PATHS`), `traceRoutine(true)` (`FITA_TRACE_ROUTINE`) and `ignoreStaticAssets(false)` (`FITA_IGNORE_STATIC_ASSETS`): which requests stay out of the traces and of the request duration.
- `burst(max, period)`: at most 10,000 logs per 5 s by default, with warnings and errors counted apart. The ones over it are dropped, and a warn log (`fita.dropped`) says how many. `burst(false)` turns it off.
- `ignoreErrors("Broken pipe")`: errors never sent, by a piece of the message or of `Type: message`, or by a `Pattern`.
- `breadcrumbs(false)` turns the steps off, and `breadcrumbsFullPaths(true)` keeps the whole path of each address.
- `flagsInterval`: how often to fetch the flag rules, 30 s by default, from 1 s to 1 h.
- `bufferBytes`: the cap of the queue of logs, 10 MB by default; errors, events, traces and metrics have a quarter of it each. Raise it if the SDK warns that the traces queue filled up: with Spring Security and Micrometer, each request makes many spans.
- `release`: without it, the commit the deploy platform reports; with none, the SDK warns once.

Passwords, tokens, keys, `authorization` and cookies never leave the app, nor does a `Bearer …` or a JWT in the middle of a text: they become `[redacted]` before sending. What cannot be a secret stays: `hasPassword: true`, and a count of tokens (`prompt_tokens: 812`). To let another field through, name it exactly, `new RedactOptions().allow("token_count")`: its value goes in the clear, and the SDK warns once when the name is a credential's. `Bearer …`, a JWT, the password of a connection address and the values of the row a database writes in its error are hidden even then. The query a library logs in debug (Hibernate, Spring JDBC, MyBatis, jOOQ, and the commands of the MongoDB driver) loses its values too, and keeps its shape. Some values can't be told from the rest, and are sent: one written with no quotes in a query (`where name = ana`), one between double quotes when nothing says that the database is MySQL, one in a comment of a query or in a `select` with no table or a `call` after a bracket (`[db] select 'ana'`), the names of the fields of a MongoDB document, the parameters or a row logged alone by a library the SDK does not know, and what your own code writes in an error or a log. Nor are these secrets told from the rest of a text: `sk_live_…` or `Basic …` with no secret name beside it, one after a space with fewer than 16 characters or with no letter or no digit (`token: abc1`), a parameter right after a parenthesis with a name only an address gives (`(code=…`), a token that was cut, and an address password with an `@` and a `/` that are not encoded, or that starts with a number and a `/`. An error of Java itself keeps the value it quotes (`For input string: "…"`, from `Integer.parseInt`): if yours may carry personal data, change it in `beforeSend`. This also applies to an object the app writes into the text: the `toString` of a map (`{password=x}`), of a record (`Login[password=x]`) or of a Lombok class (`User(password=x, id=7)`) and the JSON in a message lose the value by the field name, with the same options. CPF, CNPJ and card numbers also become `[redacted]` by default, and you adjust that with `allow` and `patterns(false)`. The full documentation is at https://fita.sh/docs/sdk.

## Why Java 11

In December 2026, the versions with long-term support are 11, 17, 21 and 25, and 11 still gets updates from the vendors and runs many apps in production. The Sentry SDK and OpenTelemetry still run on Java 8, but `java.net.http.HttpClient`, which lets the SDK have no dependency at all (with verified TLS, a timeout and without following redirects), only exists from 11 on. CI tests on 11, 17, 21 and 25.

## Running

```sh
./gradlew test                                     # the tests and the contract (contract/ at the root)
./gradlew test -PtestJavaHome=<JDK 11 folder>      # on the minimum Java
./gradlew :fita-tracing:test -PotelVersion=1.68.0  # tracing with another OpenTelemetry
./gradlew :fita-logback:test :fita-log4j2:test :fita-ktor:test :spring-app:test   # the integrations, at the minimum of the range
./gradlew -Panalysis compileJava                   # the analyzer (Error Prone): each warning is an error
./gradlew -Pcoverage coverage                      # coverage (JaCoCo), with the floor of each package
./gradlew --dependency-verification lenient :spring-app:test -PspringBootVersion="$(scripts/newest.sh org.springframework.boot spring-boot 4)"
```

`spring-app` is a real Spring Boot app, for tests only (Tomcat and Netty, Spring Security, Logback, Micrometer Tracing with OpenTelemetry), which starts with the starter against a fake ingest. The integrations compile with the minimum version of the range and test with it and with the newest one past the quarantine (`-PlogbackVersion`, `-Plog4j2Version`, `-PspringBootVersion`, `-PktorVersion`; `scripts/newest.sh` finds the version).

The analyzer and coverage are for development only, and come in on request: the build that publishes runs no third-party code besides what it already asked for. The coverage report is in `build/reports/jacoco/coverage/html`.

Gradle runs through the checked wrapper (the jar and the distribution by the official hash, `scripts/wrapper.sh`), and every dependency goes through the verification in `gradle/verification-metadata.xml`. None was published less than 7 days ago (`scripts/quarantine.sh`).
