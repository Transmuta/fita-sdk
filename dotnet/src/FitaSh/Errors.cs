using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>
/// The error in Sentry's format, which Fita's ingestion reads (<c>POST /api/&lt;n&gt;/envelope/</c>).
/// </summary>
/// <remarks>
/// Using their protocol, and not one of our own, is what lets the same server accept Sentry's SDKs and Fita's
/// without two ways in. The stack goes from the oldest frame to the newest, and the last one is where it
/// broke. The chain of causes (<c>InnerException</c>) goes from the deepest cause to the error the app saw,
/// which comes last; the errors inside an <c>AggregateException</c> come right before it. No local variables and no source code: only file, line, function and module, which is
/// all .NET's <c>StackTrace</c> has.
/// </remarks>
internal static partial class Errors
{
    private const int MaxFrames = 50;
    private const int MaxCauses = 5;

    // the chain and the errors inside a group, together
    private const int MaxValues = 10;

    // The method of an async (the MoveNext of "<Charge>d__3") and that of an iterator.
    [GeneratedRegex(@"^<([^>]+)>d__\d+$", RegexOptions.CultureInvariant)]
    private static partial Regex StateMachine();

    private static bool InApp(string module) =>
        !(module.StartsWith("System.", StringComparison.Ordinal)
          || module.StartsWith("Microsoft.", StringComparison.Ordinal)
          || module.StartsWith("FitaSh.", StringComparison.Ordinal)
          || module.StartsWith("OpenTelemetry.", StringComparison.Ordinal)
          || module.StartsWith("Xunit.", StringComparison.Ordinal)
          || module.StartsWith("Anonymously Hosted", StringComparison.Ordinal));

    private readonly record struct Frame(string Function, string Module, string? File, int Line, int Column);

    // The name the developer wrote: an async and an iterator show up by their method, and not by the state
    // machine the compiler generated ("Program+<Charge>d__3", "MoveNext").
    private static (string Function, string Module) Names(DiagnosticMethodInfo method)
    {
        var function = method.Name;
        var type = method.DeclaringTypeName ?? "";
        if (function == "MoveNext")
        {
            var plus = type.LastIndexOf('+');
            if (plus > 0)
            {
                var m = StateMachine().Match(type[(plus + 1)..]);
                if (m.Success)
                {
                    function = m.Groups[1].Value;
                    type = type[..plus];
                }
            }
        }
        var assembly = method.DeclaringAssemblyName ?? "";
        var comma = assembly.IndexOf(',', StringComparison.Ordinal);
        var module = type.Length > 0 ? type : comma >= 0 ? assembly[..comma] : assembly;
        return (function, module.Replace('+', '.'));
    }

    private static List<Frame> Frames(Exception error)
    {
        var output = new List<Frame>();
        StackFrame[] frames;
        try
        {
            frames = new StackTrace(error, true).GetFrames();
        }
        catch (Exception)
        {
            return output;
        }
        // StackTrace comes from the newest to the oldest; Sentry wants the opposite
        for (var i = frames.Length - 1; i >= 0; i--)
        {
            var frame = frames[i];
            DiagnosticMethodInfo? method;
            try
            {
                method = DiagnosticMethodInfo.Create(frame);
            }
            catch (Exception)
            {
                method = null;
            }
            if (method is null) continue;
            var (function, module) = Names(method);
            output.Add(new Frame(function, module, frame.GetFileName(), frame.GetFileLineNumber(), frame.GetFileColumnNumber()));
        }
        return output.Count > MaxFrames ? output.GetRange(output.Count - MaxFrames, MaxFrames) : output;
    }

    /// <summary>The frames of the stack in Sentry's format, from the oldest to the newest.</summary>
    public static List<object?> SentryFrames(Exception error)
    {
        var output = new List<object?>();
        foreach (var f in Frames(error))
        {
            var entry = new Dictionary<string, object?>
            {
                ["function"] = f.Function,
                ["module"] = f.Module,
                ["in_app"] = InApp(f.Module),
            };
            if (!string.IsNullOrEmpty(f.File))
            {
                entry["filename"] = f.File;
                if (Path.IsPathRooted(f.File)) entry["abs_path"] = f.File;
            }
            else
            {
                entry["filename"] = f.Module;
            }
            if (f.Line > 0) entry["lineno"] = (long)f.Line;
            if (f.Column > 0) entry["colno"] = (long)f.Column;
            output.Add(entry);
        }
        return output;
    }

    /// <summary>The error's message; if it is an app error that throws another one when read, the name of the
    /// type.</summary>
    public static string Message(Exception error)
    {
        try
        {
            return WithoutRow(error.Message ?? "");
        }
        catch (Exception)
        {
            return "<" + error.GetType().Name + ">";
        }
    }

    /// <summary>
    /// The text of an error without the values of the row. The Postgres driver writes them, when the connection
    /// asks for it, in the message (<c>DETAIL: Key (email)=(ana@example.com) already exists.</c>) and, in the
    /// error turned into text, among its data.
    /// </summary>
    internal static string WithoutRow(string text)
    {
        if (!text.Contains("DETAIL:", StringComparison.Ordinal) && !text.Contains(" Detail:", StringComparison.Ordinal)) return text;
        var kept = new List<string>();
        var inside = false;
        foreach (var line in text.Split('\n'))
        {
            var start = line.TrimStart();
            if (kept.Count > 0 && (start.StartsWith("DETAIL:", StringComparison.Ordinal) || (start.StartsWith("Detail:", StringComparison.Ordinal) && start.Length < line.Length))) inside = true;
            // a value may have lines of its own: what comes back is the stack or the next of the data
            else if (inside) inside = !AfterRow().IsMatch(line);
            if (!inside) kept.Add(line);
        }
        return string.Join('\n', kept).TrimEnd();
    }

    [GeneratedRegex(@"^ {2,}(?:at |--- |Exception data:|[A-Z][A-Za-z]+: )", RegexOptions.CultureInvariant)]
    private static partial Regex AfterRow();

    /// <summary>The name of the error's type, with the namespace.</summary>
    public static string TypeName(Exception error) => error.GetType().FullName ?? error.GetType().Name;

    /// <summary>The stack as text, the way .NET writes it, without source code and without variable
    /// values.</summary>
    public static string StackText(Exception error)
    {
        var sb = new StringBuilder();
        var message = Message(error);
        sb.Append(TypeName(error));
        if (message.Length > 0) sb.Append(": ").Append(message);
        var frames = Frames(error);
        for (var i = frames.Count - 1; i >= 0; i--)
        {
            var f = frames[i];
            sb.Append("\n   at ").Append(f.Module).Append('.').Append(f.Function).Append("()");
            if (!string.IsNullOrEmpty(f.File) && f.Line > 0)
                sb.Append(" in ").Append(f.File).Append(":line ").Append(f.Line.ToString(CultureInfo.InvariantCulture));
        }
        return sb.ToString();
    }

    /// <summary>The error in the field of a log: the type, the message, the stack, its details, what caused it
    /// and the errors inside.</summary>
    public static Dictionary<string, object?> Describe(Exception error)
    {
        var output = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["name"] = TypeName(error),
            ["message"] = Message(error),
            ["stack"] = StackText(error),
        };
        foreach (var (name, value) in ErrorDetails.Own(error)) output.TryAdd(name, value);
        // the cause of a group is the first of the errors inside
        if (Inner(error) is { Count: > 0 } errors) output["errors"] = errors;
        else if (error.InnerException is { } cause) output["cause"] = cause;
        return output;
    }

    /// <summary>The errors inside one that gathers several.</summary>
    public static IReadOnlyList<Exception> Inner(Exception error) => error is AggregateException group ? group.InnerExceptions : [];

    // One error of the chain, in Sentry's format.
    private static Dictionary<string, object?> One(Exception error)
    {
        var value = new Dictionary<string, object?>
        {
            ["type"] = TypeName(error),
            ["value"] = Message(error),
        };
        var ns = error.GetType().Namespace;
        if (!string.IsNullOrEmpty(ns)) value["module"] = ns;
        var frames = SentryFrames(error);
        if (frames.Count > 0) value["stacktrace"] = new Dictionary<string, object?> { ["frames"] = frames };
        return value;
    }

    /// <summary>The error's chain, from the deepest cause to the error itself, in Sentry's
    /// <c>exception.values</c> format. Capturing nothing says so, instead of a blank error.</summary>
    public static List<Dictionary<string, object?>> ExceptionValues(Exception? error)
    {
        if (error is null) return [new() { ["type"] = "Error", ["value"] = "No error was given (null)" }];
        var chain = new List<Dictionary<string, object?>>();
        var seen = new HashSet<Exception>(ReferenceEqualityComparer.Instance);
        var current = error;
        seen.Add(error);
        for (var depth = 0; current is not null && depth < MaxCauses && chain.Count < MaxValues; depth++)
        {
            chain.Add(One(current));
            var errors = Inner(current);
            foreach (var inner in errors)
            {
                if (chain.Count < MaxValues && seen.Add(inner)) chain.Add(One(inner));
            }
            // a group's cause is the first of them, which has just gone: what follows is what caused that one
            current = errors.Count > 0 ? errors[0].InnerException : current.InnerException;
            if (current is not null && !seen.Add(current)) break;
        }
        chain.Reverse();
        return chain;
    }

    /// <summary>An event id: 32 hexadecimal characters, as Sentry asks.</summary>
    public static string EventId() => Guid.NewGuid().ToString("N");

    /// <summary>Sentry's envelope with one event: header, item header and the event, one per line.
    /// <c>length</c> is the number of bytes of the event in UTF-8.</summary>
    public static byte[] Envelope(IReadOnlyDictionary<string, object?> evt, IReadOnlyDictionary<string, object?> sdk)
    {
        var body = Json.Bytes(evt);
        var header = Json.Bytes(new Dictionary<string, object?>
        {
            ["event_id"] = evt.TryGetValue("event_id", out var id) ? id : null,
            ["sent_at"] = Time.Iso(DateTimeOffset.UtcNow),
            ["sdk"] = sdk,
        });
        var item = Json.Bytes(new Dictionary<string, object?> { ["type"] = "event", ["length"] = (long)body.Length });
        return Payload.Lines(header, item, body);
    }
}
