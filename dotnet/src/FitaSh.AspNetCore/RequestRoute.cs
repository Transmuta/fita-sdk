using System;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Http.Features;
using Microsoft.AspNetCore.Routing;

namespace FitaSh.AspNetCore;

/// <summary>
/// The route template of a request (<c>/orders/{id}</c>), for the metric and for the name of the span: never
/// the URL.
/// </summary>
/// <remarks>
/// The error page of <c>UseExceptionHandler</c> and that of <c>UseStatusCodePagesWithReExecute</c> run the
/// pipeline again, and replace the route with their own. The first one keeps the request's route along with
/// the error; the second erases it at the end, and <see cref="Kept"/> is what keeps it.
/// </remarks>
internal static class RequestRoute
{
    /// <summary>The template, or <c>null</c> when no route matched the request.</summary>
    public static string? Of(HttpContext context)
    {
        var endpoint = context.Features.Get<IExceptionHandlerFeature>() is { } handled ? handled.Endpoint
            : context.Features.Get<IEndpointFeature>() is Kept kept ? kept.OfTheRequest
            : context.GetEndpoint();
        return (endpoint as RouteEndpoint)?.RoutePattern.RawText;
    }

    /// <summary>Starts remembering the request's route. Call it at the start of the request.</summary>
    public static void Keep(HttpContext context)
    {
        try
        {
            context.Features.Set<IEndpointFeature>(new Kept(context.Features, context.GetEndpoint()));
        }
        catch (Exception)
        {
            // without keeping it, whatever route is there at the end applies
        }
    }

    /// <summary>The request's endpoint, like ASP.NET Core's, which also remembers what it was before the
    /// error page.</summary>
    private sealed class Kept(IFeatureCollection features, Endpoint? endpoint) : IEndpointFeature
    {
        private Endpoint? _endpoint = endpoint;

        public Endpoint? OfTheRequest { get; private set; } = endpoint;

        public Endpoint? Endpoint
        {
            get => _endpoint;
            set
            {
                _endpoint = value;
                if (features.Get<IStatusCodeReExecuteFeature>() is null) OfTheRequest = value;
            }
        }
    }
}
