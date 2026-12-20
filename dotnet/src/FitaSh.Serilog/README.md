# FitaSh.Serilog

The Serilog sink for [Fita](https://fita.sh): what the app already writes through Serilog also goes to Fita, and keeps going where it went before.

```csharp
Log.Logger = new LoggerConfiguration()
    .Enrich.FromLogContext()
    .WriteTo.Console()
    .WriteTo.Fita()          // or .WriteTo.Fita(LogEventLevel.Warning)
    .CreateLogger();
```

From `appsettings.json` (with `Serilog.Settings.Configuration`): `"Using": ["FitaSh.Serilog"]` and `"WriteTo": [{ "Name": "Fita" }]`.

- Each event carries the built message, the properties as fields (`"order {Order} confirmed"` carries the field `Order`), the `SourceContext` as `logger`, the error and, inside `Fita.WithUser`, the user and the variant of each flag.
- Redaction applies to the message too: a hole with a secret name (`{Password}`) or an object (`{@Customer}`) goes out redacted in the text, not only in the fields.
- Turn the SDK on with `Fita.Init` or with the `builder.AddFita()` of `FitaSh.AspNetCore`; before that, nothing goes out. With `UseSerilog()` and `builder.AddFita()` together, use only one path for the same log (the sink or `ILogger`), so that it does not arrive twice.
- Serilog belongs to the app: the package asks for `[3.1.1, 5.0)`, and the app moves up within the range whenever it wants.

The full documentation is at https://fita.sh/docs/sdk.
