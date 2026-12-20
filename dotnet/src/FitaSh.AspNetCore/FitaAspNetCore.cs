using System;
using FitaSh.Extensions.Logging;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Hosting;

namespace FitaSh.AspNetCore;

/// <summary>Fita in ASP.NET Core, set up by hand. The one-step way is <c>builder.AddFita()</c>.</summary>
/// <example>
/// <code>
/// var builder = WebApplication.CreateBuilder(args);
/// builder.Services.AddFita(o => o.Service = "checkout"); // the secret key comes from FITA_KEY
/// var app = builder.Build();
/// app.UseFita();
/// </code>
/// </example>
public static class FitaAspNetCoreExtensions
{
    /// <summary>
    /// Turns the SDK on (<c>Fita.Init</c>, with the environment winning over the code), sends to Fita what
    /// the app writes through <c>ILogger</c> and, when the host stops, waits up to 2 s for what is in the
    /// queue to be sent. It does not read <c>appsettings.json</c>: <c>builder.AddFita()</c> is what reads it.
    /// </summary>
    /// <param name="services">The app's services.</param>
    /// <param name="configure">Changes the configuration before turning on.</param>
    public static IServiceCollection AddFita(this IServiceCollection services, Action<FitaOptions>? configure = null)
    {
        ArgumentNullException.ThrowIfNull(services);
        if (configure is null) Fita.Init();
        else Fita.Init(configure);
        AddServices(services);
        return services;
    }

    internal static void AddServices(IServiceCollection services)
    {
        services.AddLogging(logging => logging.AddFita());
        // the Development error page handles the error before it comes back to the middleware: its filter is
        // ASP.NET Core's own way of seeing the error without changing the page
        services.TryAddEnumerable(ServiceDescriptor.Singleton<IDeveloperPageExceptionFilter, FitaDeveloperPageFilter>());
        foreach (var service in services)
        {
            if (service.ServiceType == typeof(FitaHostedService)) return;
        }
        services.AddSingleton<FitaHostedService>();
        services.AddSingleton<IHostedService>(sp => sp.GetRequiredService<FitaHostedService>());
    }

    /// <summary>
    /// An error that escapes from a request goes to Fita, as unhandled, and carries on to ASP.NET Core as
    /// always (the error page, <c>UseExceptionHandler</c>, the 500); and the logged-in user
    /// (<c>HttpContext.User</c>) becomes the request's user. The duration of each one becomes a metric
    /// (<c>http.server.request.duration</c>), by the route template. Put it right after <c>Build()</c>,
    /// before the others: an error that <c>UseExceptionHandler</c> handles is sent too. With
    /// <c>builder.AddFita()</c>, it is not needed (and does nothing): that one already puts this at the start
    /// of the pipeline.
    /// </summary>
    /// <param name="app">The app's pipeline.</param>
    public static IApplicationBuilder UseFita(this IApplicationBuilder app)
    {
        ArgumentNullException.ThrowIfNull(app);
        if (app.ApplicationServices.GetService(typeof(FitaStartupFilter)) is not null) return app;
        return app.UseMiddleware<FitaMiddleware>();
    }
}
