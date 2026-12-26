using System;
using System.Diagnostics;
using System.Globalization;
using FitaSh.Internal;
using Microsoft.AspNetCore.Http;

namespace FitaSh.AspNetCore;

/// <summary>The request span that ASP.NET Core itself opens. Without OpenTelemetry's instrumentation package,
/// it comes without a name or attributes, and Fita is what sets them.</summary>
internal static class RequestSpan
{
    /// <summary>The span of this request, only with Fita's tracing on.</summary>
    public static Activity? Current()
    {
        try
        {
            if (Bridge.Tracing is null) return null;
            var span = Activity.Current;
            return span is { IsAllDataRequested: true, OperationName: "Microsoft.AspNetCore.Hosting.HttpRequestIn" } ? span : null;
        }
        catch (Exception)
        {
            return null;
        }
    }

    /// <summary>Marks the span as one that does not go to Fita, and neither does what it starts. It stays the
    /// same for the app's own OpenTelemetry.</summary>
    public static void Ignore(Activity? span) => span?.SetCustomProperty(Bridge.IgnoredSpan, true);

    /// <summary>The name and the attributes, in OpenTelemetry's conventions, without the query (a secret in
    /// the URL does not go out) and without replacing what the app's instrumentation has already set. A 5xx
    /// is an error.</summary>
    public static void Describe(Activity? span, HttpContext context, int status, Exception? error)
    {
        if (span is null) return;
        try
        {
            var method = context.Request.Method;
            var route = RequestRoute.Of(context);
            if (span.GetTagItem("http.request.method") is null)
            {
                span.SetTag("http.request.method", method);
                span.SetTag("url.scheme", context.Request.Scheme);
                span.SetTag("url.path", context.Request.Path.Value);
                if (route is not null) span.SetTag("http.route", route);
                span.DisplayName = route is null ? method : method + " " + route;
            }
            if (span.GetTagItem("http.response.status_code") is null) span.SetTag("http.response.status_code", status);
            if (status >= 500 && span.GetTagItem("error.type") is null)
            {
                span.SetTag("error.type", error?.GetType().FullName ?? status.ToString(CultureInfo.InvariantCulture));
                span.SetStatus(ActivityStatusCode.Error);
            }
        }
        catch (Exception)
        {
            // tracing never takes the app down
        }
    }
}
