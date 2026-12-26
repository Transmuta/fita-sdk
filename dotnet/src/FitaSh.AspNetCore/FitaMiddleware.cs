using System;
using System.Diagnostics;
using System.Security.Claims;
using System.Threading.Tasks;
using FitaSh.Internal;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.AspNetCore.Http;

namespace FitaSh.AspNetCore;

/// <summary>
/// Each of the app's requests: the logged-in user, the duration, the trace's span and the error that escapes.
/// The error carries on to ASP.NET Core as always, and a defect in here never reaches the request.
/// </summary>
internal sealed class FitaMiddleware(RequestDelegate next)
{
    /// <summary>Sends the error of a request. The error page and the middleware see the same one, and it goes
    /// once.</summary>
    internal static void Send(Exception error, string mechanism, HttpContext context)
    {
        var (method, route) = ((string?)null, (string?)null);
        try
        {
            (method, route) = (context.Request.Method, RequestRoute.Of(context));
        }
        catch (Exception)
        {
            // the error goes without them
        }
        Bridge.CaptureUnhandled(error, mechanism, method, route);
    }

    // The id of the logged-in user: the NameIdentifier or the sub. Never the name or the email.
    private static string? UserId(HttpContext context)
    {
        var user = context.User;
        if (user?.Identity is not { IsAuthenticated: true }) return null;
        var id = user.FindFirst(ClaimTypes.NameIdentifier)?.Value ?? user.FindFirst("sub")?.Value;
        return string.IsNullOrWhiteSpace(id) ? null : id.Trim();
    }

    public async Task InvokeAsync(HttpContext context)
    {
        RequestRoute.Keep(context);
        var ignored = IsIgnored(context);
        if (!ignored) Measure(context);
        using var around = Bridge.OpenRequest(UserAgent(context), () => RequestRoute.Of(context));
        // the user is read at the time of each log, error or flag: authentication runs after this
        using var person = Bridge.AutoUser ? Bridge.UseAmbientUser(() => UserId(context)) : null;
        var span = RequestSpan.Current();
        if (ignored) RequestSpan.Ignore(span);
        try
        {
            await next(context).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            Send(error, "aspnetcore", context);
            RequestSpan.Describe(span, context, 500, error);
            throw;
        }
        // the error UseExceptionHandler handled: it stays in the feature, and the request responded 500
        if (context.Features.Get<IExceptionHandlerFeature>()?.Error is { } handled) Send(handled, "aspnetcore.exception_handler", context);
        RequestSpan.Describe(span, context, context.Response.StatusCode, null);
    }

    // The health probe, the scrape of the metrics and a static file become neither a trace nor a metric.
    private static bool IsIgnored(HttpContext context)
    {
        try
        {
            return Bridge.Ignores(context.Request.Method, context.Request.PathBase + context.Request.Path);
        }
        catch (Exception)
        {
            return false;
        }
    }

    private static string? UserAgent(HttpContext context)
    {
        try
        {
            return context.Request.Headers.UserAgent;
        }
        catch (Exception)
        {
            return null;
        }
    }

    // The duration of the request, until the response finishes going out. The end comes from the server
    // itself (OnCompleted), which by then knows the status, including the 500 of an error nobody handled.
    private static void Measure(HttpContext context)
    {
        try
        {
            if (!Bridge.MeasuresRequests) return;
            var started = Stopwatch.GetTimestamp();
            var method = context.Request.Method;
            context.Response.OnCompleted(() =>
            {
                try
                {
                    // the caller gave up before the response: without the status
                    var left = context.RequestAborted.IsCancellationRequested && !context.Response.HasStarted;
                    Bridge.Request(method, RequestRoute.Of(context), left ? null : context.Response.StatusCode, Stopwatch.GetElapsedTime(started));
                }
                catch (Exception)
                {
                    // the measurement never reaches the app
                }
                return Task.CompletedTask;
            });
        }
        catch (Exception)
        {
            // same here
        }
    }
}
