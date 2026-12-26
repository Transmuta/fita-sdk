using System;
using System.Threading;
using System.Threading.Tasks;
using FitaSh.Internal;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.AspNetCore.Hosting;
using Microsoft.Extensions.Hosting;

namespace FitaSh.AspNetCore;

/// <summary>Puts <see cref="FitaMiddleware"/> at the start of the pipeline, before what the app puts
/// there.</summary>
internal sealed class FitaStartupFilter : IStartupFilter
{
    public Action<IApplicationBuilder> Configure(Action<IApplicationBuilder> next) => app =>
    {
        app.UseMiddleware<FitaMiddleware>();
        next(app);
    };
}

/// <summary>The error the <c>Development</c> error page handles before it comes back to the
/// middleware.</summary>
internal sealed class FitaDeveloperPageFilter : IDeveloperPageExceptionFilter
{
    public Task HandleExceptionAsync(ErrorContext errorContext, Func<ErrorContext, Task> next)
    {
        if (errorContext is { Exception: { } error, HttpContext: { } context }) FitaMiddleware.Send(error, "aspnetcore.developer_page", context);
        return next(errorContext!);
    }
}

/// <summary>The app's shutdown: the SDK sends what is left, and <c>SIGTERM</c> stays with the host.</summary>
internal sealed class FitaHostedService(IHostLifetime lifetime) : IHostedService
{
    // By now, the host is already listening to SIGTERM (the console one and the systemd one; with another,
    // the SDK keeps listening). The SDK lets go of the signal: with Fita not answering, its wait would delay
    // the start of the app's shutdown by 2 s.
    public Task StartAsync(CancellationToken cancellationToken)
    {
        if (lifetime.GetType().Name is "ConsoleLifetime" or "SystemdLifetime") Bridge.HostEndsTheProcess();
        return Task.CompletedTask;
    }

    public Task StopAsync(CancellationToken cancellationToken)
    {
        Bridge.FlushBeforeExit();
        return Task.CompletedTask;
    }
}
