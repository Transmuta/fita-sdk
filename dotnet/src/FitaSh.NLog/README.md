# FitaSh.NLog

The NLog target for [Fita](https://fita.sh): what the app already writes through NLog also goes to Fita, and keeps going where it went before.

```csharp
LogManager.Setup().LoadConfiguration(c => c.ForLogger().WriteTo(new FitaTarget()));
```

In `nlog.config`:

```xml
<extensions><add assembly="FitaSh.NLog" /></extensions>
<targets><target name="fita" type="Fita" /></targets>
<rules><logger name="*" minlevel="Info" writeTo="fita" /></rules>
```

- Each log carries the built message, the properties of the event and of the scope (`ScopeContext`) as fields, the name of the logger, the error and, inside `Fita.WithUser`, the user and the variant of each flag.
- Redaction applies to the message too: a hole with a secret name (`{Password}`) or an object (`{@Customer}`) goes out redacted in the text, not only in the fields.
- Turn the SDK on with `Fita.Init` or with the `builder.AddFita()` of `FitaSh.AspNetCore`; before that, nothing goes out.
- NLog belongs to the app: the package asks for `[5.0, 7.0)`, and the app moves up within the range whenever it wants.

The full documentation is at https://fita.sh/docs/sdk.
