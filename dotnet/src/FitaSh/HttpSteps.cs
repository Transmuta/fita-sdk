using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;
using System.Net.Http;
using System.Threading;

namespace FitaSh;

/// <summary>
/// Each call the app makes through <c>HttpClient</c> becomes a step of its request
/// (<c>contract/breadcrumbs.json</c>), through the events .NET itself publishes. The SDK's own requests are
/// not steps.
/// </summary>
/// <remarks>It listens only to the two events of the messages. The one that opens an <c>Activity</c> would make
/// <c>HttpClient</c> send a <c>traceparent</c> in an app without tracing.</remarks>
internal sealed class HttpSteps : IObserver<DiagnosticListener>, IObserver<KeyValuePair<string, object?>>, IDisposable
{
    private const string Listener = "HttpHandlerDiagnosticListener";
    private const string Started = "System.Net.Http.Request";
    private const string Ended = "System.Net.Http.Response";
    private readonly People _people;
    private readonly bool _fullPaths;
    private readonly Uri? _fita;
    private readonly IDisposable _listeners;
    private readonly ConcurrentDictionary<object, (Trail Trail, string Method, string Url)> _calls = new();
    private IDisposable? _messages;

    /// <summary>Starts watching.</summary>
    /// <param name="people">What is around each call.</param>
    /// <param name="host">Fita's address.</param>
    /// <param name="fullPaths">Keeps the whole path of each address.</param>
    public HttpSteps(People people, string host, bool fullPaths)
    {
        _people = people;
        _fullPaths = fullPaths;
        _fita = Uri.TryCreate(host, UriKind.Absolute, out var url) ? url : null;
        _listeners = DiagnosticListener.AllListeners.Subscribe(this);
    }

    void IObserver<DiagnosticListener>.OnNext(DiagnosticListener value)
    {
        if (value.Name == Listener) Interlocked.Exchange(ref _messages, value.Subscribe(this, static name => name is Started or Ended))?.Dispose();
    }

    void IObserver<KeyValuePair<string, object?>>.OnNext(KeyValuePair<string, object?> value)
    {
        try
        {
            if (value.Value is not { } message) return;
            if (value.Key == Started) Start(message);
            else if (value.Key == Ended) End(message);
        }
        catch (Exception)
        {
            // a step is never worth the app's call
        }
    }

    // The steps are those of whoever made the call, read when it starts.
    private void Start(object message)
    {
        if (_people.Around?.Trail is not { } trail || Read(message, "LoggingRequestId") is not { } id) return;
        if (Read(message, "Request") is not HttpRequestMessage { RequestUri: { IsAbsoluteUri: true } url } request) return;
        if (_fita is not null && Uri.Compare(url, _fita, UriComponents.SchemeAndServer, UriFormat.SafeUnescaped, StringComparison.OrdinalIgnoreCase) == 0) return;
        _calls[id] = (trail, request.Method.Method, Address.Clean(url, _fullPaths));
    }

    private void End(object message)
    {
        if (_calls.IsEmpty || Read(message, "LoggingRequestId") is not { } id || !_calls.TryRemove(id, out var call)) return;
        call.Trail.Call(call.Method, call.Url, Read(message, "Response") is HttpResponseMessage response ? (int)response.StatusCode : null);
    }

    [UnconditionalSuppressMessage("Trimming", "IL2075", Justification = "HttpClient keeps the properties of its own events; without one, there is no step.")]
    private static object? Read(object message, string name) => message.GetType().GetProperty(name)?.GetValue(message);

    void IObserver<DiagnosticListener>.OnCompleted()
    {
    }

    void IObserver<DiagnosticListener>.OnError(Exception error)
    {
    }

    void IObserver<KeyValuePair<string, object?>>.OnCompleted()
    {
    }

    void IObserver<KeyValuePair<string, object?>>.OnError(Exception error)
    {
    }

    /// <summary>Stops watching.</summary>
    public void Dispose()
    {
        _listeners.Dispose();
        _messages?.Dispose();
    }
}
