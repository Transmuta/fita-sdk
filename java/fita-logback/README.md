# sh.fita:fita-logback

[Fita](https://fita.sh)'s Logback appender: what the app writes through SLF4J (and through Logback) also goes to Fita, with the level, the name of whoever wrote it (`logger`), the MDC and the SLF4J 2 pairs (`log.atInfo().addKeyValue("order", id)`) as fields, the error and, inside `Fita.withUser`, the user and the variant of each flag. Logback 1.5.18 or newer (up to 2.0), the app's own; Java 11 or newer.

```kotlin
implementation("sh.fita:fita-logback:0.1.0")
```

```xml
<!-- logback.xml -->
<appender name="FITA" class="sh.fita.logback.FitaAppender"/>
<root level="INFO">
  <appender-ref ref="CONSOLE"/>
  <appender-ref ref="FITA"/>
</root>
```

Or, without XML, `FitaAppender.install()` in `main`, after `Fita.init(...)`: it puts the appender at the root and puts it back when Logback is reconfigured. In Spring Boot, `sh.fita:fita-spring-boot-starter` already does this.

- The level is Logback's and, after it, `FITA_LOG_LEVEL` (`info` in `production`, `debug` elsewhere). `TRACE` becomes `debug`.
- `<mdc>false</mdc>` leaves the MDC out.
- What the SDK itself writes does not go back to Fita. What the app writes through `java.util.logging` with the `jul-to-slf4j` bridge arrives only once, through here.
- A message built from a template (`"login {}"` with the value of a field from the MDC or from the pairs) does not carry the value of a field with a secret name: it becomes `[redacted]` in the text, as in the field.
- Do not put it behind an `AsyncAppender`: this one already does not wait for the network, and on the `AsyncAppender` thread the user and the trace of whoever wrote are lost.

The full documentation is at https://fita.sh/docs/sdk.
