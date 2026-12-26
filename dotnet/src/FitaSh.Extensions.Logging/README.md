# FitaSh.Extensions.Logging

The `ILogger` (`Microsoft.Extensions.Logging`) bridge to [Fita](https://fita.sh): what the app already writes also goes to Fita, with the name of whoever wrote it, the fields of the message (`"order {Order} confirmed"` carries the field `Order`), those of `BeginScope`, the error and, inside `Fita.WithUser`, the user and the variant of each flag.

```csharp
Fita.Init(); // the secret key comes from FITA_KEY
builder.Logging.AddFita();                       // with the Generic Host
using var factory = LoggerFactory.Create(b => b.AddFita()); // without it
```

A message that is a line of JSON (`{"message":"payment queued","level":"warn","gateway":"pix"}`) becomes a log with that message, level and fields. An error that escapes from a `BackgroundService` is captured as unhandled.

It depends only on the abstractions (`Microsoft.Extensions.Logging.Abstractions` 10.0 or later), which the app already has. In ASP.NET Core, the `AddFita` of `FitaSh.AspNetCore` already turns this bridge on. The level filter is the app's and, after it, `FITA_LOG_LEVEL`. The full documentation is at https://fita.sh/docs/sdk.
