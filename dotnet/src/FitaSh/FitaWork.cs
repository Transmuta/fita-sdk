using System;
using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using System.Threading.Tasks;

namespace FitaSh;

// What wraps a function of the app: a span, a job with a heartbeat and the handler of a serverless function.
public static partial class Fita
{
    private const int MaxSpanName = 200;

    /// <summary>
    /// Runs <paramref name="fn"/> in a span of its own, which appears in the trace with this name and is marked
    /// with its error. Without <c>FitaSh.Tracing</c>, it only runs the function.
    /// </summary>
    /// <remarks>A task is followed to its end. A query or a sequence that is only read later
    /// (<c>IQueryable</c>, <c>IAsyncEnumerable</c>) is not: read it inside the function.</remarks>
    /// <example>
    /// <code>
    /// var total = await Fita.Span("calculate shipping", () =&gt; Shipping.Of(order), new { items = order.Items.Count });
    /// </code>
    /// </example>
    /// <param name="name">What the code does (<c>calculate shipping</c>), without ids.</param>
    /// <param name="fn">The code.</param>
    /// <param name="attributes">The attributes: a <see cref="Fields"/>, a dictionary or an anonymous
    /// object.</param>
    public static void Span(string name, Action fn, object? attributes = null)
    {
        using var span = new SpanOf(name, attributes);
        Following.Run(fn, span.End);
    }

    /// <inheritdoc cref="Span(string, Action, object?)"/>
    public static T Span<T>(string name, Func<T> fn, object? attributes = null)
    {
        using var span = new SpanOf(name, attributes);
        return Following.Run(fn, span.End);
    }

    /// <inheritdoc cref="Span(string, Action, object?)"/>
    [OverloadResolutionPriority(1)]
    public static Task Span(string name, Func<Task> fn, object? attributes = null)
    {
        using var span = new SpanOf(name, attributes);
        return Following.Run(fn, span.End);
    }

    /// <inheritdoc cref="Span(string, Action, object?)"/>
    [OverloadResolutionPriority(1)]
    public static Task<T> Span<T>(string name, Func<Task<T>> fn, object? attributes = null)
    {
        using var span = new SpanOf(name, attributes);
        return Following.Run(fn, span.End);
    }

    /// <inheritdoc cref="Span(string, Action, object?)"/>
    public static ValueTask Span(string name, Func<ValueTask> fn, object? attributes = null)
    {
        using var span = new SpanOf(name, attributes);
        return Following.Run(fn, span.End);
    }

    /// <inheritdoc cref="Span(string, Action, object?)"/>
    public static ValueTask<T> Span<T>(string name, Func<ValueTask<T>> fn, object? attributes = null)
    {
        using var span = new SpanOf(name, attributes);
        return Following.Run(fn, span.End);
    }

    /// <summary>
    /// Runs a job and tells the heartbeat with this slug how it went: <c>ok</c>, or <c>error</c> when it threw,
    /// with the duration. What it gives and what it throws reach the app as they are.
    /// </summary>
    /// <remarks>A task is followed to its end. A query or a sequence that is only read later
    /// (<c>IQueryable</c>, <c>IAsyncEnumerable</c>) is not: read it inside the function.</remarks>
    /// <param name="slug">The heartbeat's slug.</param>
    /// <param name="fn">The job.</param>
    public static void WithHeartbeat(string slug, Action fn) => Following.Run(fn, Beat(slug));

    /// <inheritdoc cref="WithHeartbeat(string, Action)"/>
    public static T WithHeartbeat<T>(string slug, Func<T> fn) => Following.Run(fn, Beat(slug));

    /// <inheritdoc cref="WithHeartbeat(string, Action)"/>
    [OverloadResolutionPriority(1)]
    public static Task WithHeartbeat(string slug, Func<Task> fn) => Following.Run(fn, Beat(slug));

    /// <inheritdoc cref="WithHeartbeat(string, Action)"/>
    [OverloadResolutionPriority(1)]
    public static Task<T> WithHeartbeat<T>(string slug, Func<Task<T>> fn) => Following.Run(fn, Beat(slug));

    /// <inheritdoc cref="WithHeartbeat(string, Action)"/>
    public static ValueTask WithHeartbeat(string slug, Func<ValueTask> fn) => Following.Run(fn, Beat(slug));

    /// <inheritdoc cref="WithHeartbeat(string, Action)"/>
    public static ValueTask<T> WithHeartbeat<T>(string slug, Func<ValueTask<T>> fn) => Following.Run(fn, Beat(slug));

    private static Action<Exception?> Beat(string slug)
    {
        var client = On(nameof(WithHeartbeat));
        var started = Stopwatch.GetTimestamp();
        return error => client.Heartbeat(slug, error is null ? HeartbeatStatus.Ok : HeartbeatStatus.Error, Stopwatch.GetElapsedTime(started));
    }

    /// <summary>
    /// The handler of a serverless function (AWS Lambda) with Fita around it: each call has steps of its own, its
    /// error is captured and thrown again, and what is in the queue goes out before the function freezes, for up
    /// to 2 s.
    /// </summary>
    /// <example>
    /// <code>
    /// var handler = Fita.WrapHandler&lt;SQSEvent, ILambdaContext&gt;(Handle);
    /// await LambdaBootstrapBuilder.Create(handler, new DefaultLambdaJsonSerializer()).Build().RunAsync();
    /// </code>
    /// </example>
    /// <param name="handler">The app's handler.</param>
    public static Func<TInput, TContext, Task<TOutput>> WrapHandler<TInput, TContext, TOutput>(Func<TInput, TContext, Task<TOutput>> handler) =>
        (input, context) => RunHandler(() => handler(input, context));

    /// <inheritdoc cref="WrapHandler{TInput, TContext, TOutput}"/>
    public static Func<TInput, TContext, Task> WrapHandler<TInput, TContext>(Func<TInput, TContext, Task> handler) =>
        (input, context) => RunHandler(() => handler(input, context));

    /// <summary>One call of a serverless function, for a handler that is a method of a class: the same as
    /// <see cref="WrapHandler{TInput, TContext, TOutput}"/>.</summary>
    /// <param name="call">The code of the handler.</param>
    public static async Task<T> RunHandler<T>(Func<Task<T>> call)
    {
        ArgumentNullException.ThrowIfNull(call);
        var client = On();
        try
        {
            using (client.Request(null, null)) return await call().ConfigureAwait(false);
        }
        catch (Exception error)
        {
            client.CaptureUnhandled(error, "aws-lambda");
            throw;
        }
        finally
        {
            await FlushAsync().ConfigureAwait(false);
        }
    }

    /// <inheritdoc cref="RunHandler{T}"/>
    public static Task RunHandler(Func<Task> call) => RunHandler<object?>(async () =>
    {
        await call().ConfigureAwait(false);
        return null;
    });

    // The span of a function. Disposing it gives the caller its own active span back; the function's goes on in
    // its tasks until End.
    [SuppressMessage("Usage", "CA2213", Justification = "End stops the span, maybe after this is disposed; the one before is the app's.")]
    private sealed class SpanOf : IDisposable
    {
        private readonly Activity? _before = Activity.Current;
        private readonly Activity? _span;

        public SpanOf(string name, object? attributes)
        {
            if (string.IsNullOrEmpty(name)) return;
            try
            {
                _span = ActiveSpan.Source.StartActivity(Utf16.Cut(name, MaxSpanName), ActivityKind.Internal, default(ActivityContext), attributes is null ? null : Redact.Fields(attributes));
            }
            catch (Exception)
            {
                // the app's function runs without a span
            }
        }

        public void End(Exception? error)
        {
            if (error is not null) ActiveSpan.RecordError(_span, error);
            _span?.Stop();
        }

        public void Dispose()
        {
            if (_span is not null) Activity.Current = _before;
        }
    }
}
