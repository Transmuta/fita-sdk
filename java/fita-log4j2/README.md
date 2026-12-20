# sh.fita:fita-log4j2

[Fita](https://fita.sh)'s Log4j2 appender: what the app writes through Log4j2 (and through SLF4J, with `log4j-slf4j2-impl`) also goes to Fita, with the level, the name of whoever wrote it (`logger`), the `ThreadContext` and the fields of a `MapMessage`, the error and, inside `Fita.withUser`, the user and the variant of each flag. Log4j2 2.24.3 or newer (up to 3.0), the app's own; Java 11 or newer.

```kotlin
implementation("sh.fita:fita-log4j2:0.1.0")
```

```xml
<!-- log4j2.xml -->
<Appenders>
  <Fita name="FITA"/>
</Appenders>
<Loggers>
  <Root level="info">
    <AppenderRef ref="FITA"/>
  </Root>
</Loggers>
```

Or, without XML, `FitaAppender.install()` in `main`, after `Fita.init(...)`: it puts the appender at the root and puts it back when Log4j2 changes configuration. In Spring Boot with `spring-boot-starter-log4j2`, `sh.fita:fita-spring-boot-starter` already does this.

- The level is Log4j2's and, after it, `FITA_LOG_LEVEL`. `TRACE` becomes `debug`, `FATAL` becomes `error`.
- What the SDK itself writes does not go back to Fita. What the app writes through `java.util.logging` with `Log4jBridgeHandler` arrives only once, through here.
- A message built from a template (`"login {}"` with the `ThreadContext`, or the text `password="..."` of a `MapMessage` without a format) does not carry the value of a field with a secret name: it becomes `[redacted]` in the text, as in the field.
- With Log4j2's asynchronous loggers, the log is written on another thread, and the user and the trace of whoever wrote are lost: use the synchronous ones with Fita.

The full documentation is at https://fita.sh/docs/sdk.
