using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Threading;

namespace FitaSh;

/// <summary>The user of a piece of code (<c>Fita.WithUser</c>) and the variant of each flag consulted
/// there.</summary>
internal sealed class Scope(string id, Person? person = null)
{
    private readonly object _lock = new();
    private readonly Dictionary<string, string> _flags = new(StringComparer.Ordinal);
    private volatile Person _person = person ?? Person.Unknown;

    public string Id { get; } = id;

    /// <summary>What the app said of the user.</summary>
    public Person Person => _person;

    /// <summary>What <c>Fita.Identify</c> said about the user.</summary>
    public void Identify(Person more)
    {
        lock (_lock) _person = _person.With(more);
    }

    /// <summary>Keeps the variant the user got.</summary>
    public void SetFlag(string name, string variant)
    {
        lock (_lock) _flags[name] = variant;
    }

    /// <summary>Puts in <paramref name="data"/> the variant of each flag consulted
    /// (<c>flag.&lt;name&gt;</c>).</summary>
    public void AddFlagsTo(Dictionary<string, object?> data)
    {
        lock (_lock)
        {
            foreach (var (name, variant) in _flags) data["flag." + name] = variant;
        }
    }
}

/// <summary>The user the framework reports (<c>HttpContext.User</c>), read at the time of each log, error or
/// flag, and frozen at the end of the request: after it, the request's context is no longer read.</summary>
internal sealed class Ambient(Func<string?> resolve)
{
    private readonly object _lock = new();
    private Func<string?>? _resolve = resolve;
    private Scope? _scope;

    private static string? Read(Func<string?> fn)
    {
        try
        {
            return Person.IdOf(fn());
        }
        catch (Exception)
        {
            return null;
        }
    }

    /// <summary>The scope of the current user, and whether it was just created.</summary>
    public (Scope? Scope, bool Fresh) Current()
    {
        lock (_lock)
        {
            if (_resolve is null) return (_scope, false);
            var id = Read(_resolve);
            if (id is null) return (null, false);
            if (_scope is not null && _scope.Id == id) return (_scope, false);
            _scope = new Scope(id);
            return (_scope, true);
        }
    }

    /// <summary>The end of the request: reads the user one last time and lets go of the context.</summary>
    public void Freeze()
    {
        lock (_lock)
        {
            if (_resolve is null) return;
            Current();
            _resolve = null;
        }
    }
}

/// <summary>What is around a piece of code, besides the user: a request, a job, a <c>WithUser</c> or a
/// <c>WithFields</c>. It does not change: a <c>WithFields</c> inside makes another one, which shares the
/// steps.</summary>
/// <param name="Trail">The last steps, for an error.</param>
/// <param name="Fields">The fields of every <c>WithFields</c> around.</param>
/// <param name="Device">The device of the request.</param>
/// <param name="Route">The route template of the request.</param>
internal sealed record Surroundings(Trail Trail, IReadOnlyDictionary<string, object?>? Fields = null, string? Device = null, Route? Route = null);

/// <summary>The route template of a request, read when an event asks for it and frozen at the end: after it, the
/// framework gives the request's context to another one.</summary>
internal sealed class Route(Func<string?> read)
{
    private readonly object _lock = new();
    private Func<string?>? _read = read;
    private string? _template;

    /// <summary>The template, or <c>null</c> without one yet.</summary>
    public string? Template
    {
        get
        {
            lock (_lock) return _read is null ? _template : _read();
        }
    }

    /// <summary>The end of the request.</summary>
    public void Freeze()
    {
        lock (_lock)
        {
            if (_read is null) return;
            _template = _read();
            _read = null;
        }
    }
}

/// <summary>
/// Who the current user is and what is around, in this flow and in the tasks that start in it: that of
/// <c>WithUser</c> and, without it, the one the framework reports. Whoever comes in also goes to the active
/// span of the trace (<c>enduser.id</c>).
/// </summary>
internal sealed class People
{
    private const string SpanTag = "enduser.id";
    private readonly AsyncLocal<Scope?> _scope = new();
    private readonly AsyncLocal<Ambient?> _ambient = new();
    private readonly AsyncLocal<Surroundings?> _around = new();
    private readonly ConditionalWeakTable<Exception, Origin> _thrown = [];

    // Where an error was thrown.
    private sealed record Origin(Scope? Scope, Ambient? Ambient, Surroundings? Around, Activity? Span);

    /// <summary>The current user, or <c>null</c>.</summary>
    public Scope? Current() => _scope.Value ?? Read(_ambient.Value);

    private static Scope? Read(Ambient? ambient)
    {
        if (ambient is null) return null;
        var (person, fresh) = ambient.Current();
        if (fresh && person is not null) ActiveSpan.Tag(SpanTag, person.Id);
        return person;
    }

    /// <summary>What is around, or <c>null</c> outside everything.</summary>
    public Surroundings? Around => _around.Value;

    /// <summary>
    /// Remembers where an error is being thrown (<c>AppDomain.FirstChanceException</c>): whoever catches it is
    /// often outside the <c>WithUser</c> it came from, as ASP.NET Core's error handling is. An error that is
    /// only passing by, up the tasks, keeps the place where it started.
    /// </summary>
    public void Throwing(Exception error)
    {
        try
        {
            var (scope, ambient, around) = (_scope.Value, _ambient.Value, _around.Value);
            if (scope is null && ambient is null && around is null) return;
            // an instance the app keeps and throws in every request is each time that request's
            if (_thrown.TryGetValue(error, out var known) && ReferenceEquals(known.Around?.Trail, around?.Trail)) return;
            _thrown.AddOrUpdate(error, new Origin(scope, ambient, around, ActiveSpan.Current()));
        }
        catch (Exception)
        {
            // the app is already dealing with an error of its own
        }
    }

    /// <summary>Whose the error is, what was around it and the span it was thrown in.</summary>
    public (Scope? Person, Surroundings? Around, Activity? Span) Of(Exception error)
    {
        var here = _around.Value;
        var origin = _thrown.TryGetValue(error, out var known) && (here is null || ReferenceEquals(known.Around?.Trail, here.Trail)) ? known : null;
        return (
            _scope.Value ?? origin?.Scope ?? Read(_ambient.Value ?? origin?.Ambient),
            origin?.Around ?? here,
            ActiveSpan.Current() ?? origin?.Span);
    }

    /// <summary>The user <paramref name="id"/> until <c>Dispose</c>, which brings back the previous one. With
    /// nobody, nothing changes.</summary>
    public IDisposable With(string? id, Person person)
    {
        try
        {
            if (Person.IdOf(id) is not { } someone) return Ending.Nothing;
            var (scope, around) = (_scope.Value, _around.Value);
            _scope.Value = new Scope(someone, person);
            // a job or a script gets its own steps
            if (around is null) _around.Value = new Surroundings(new Trail());
            ActiveSpan.Tag(SpanTag, someone);
            return new Ending(() =>
            {
                _scope.Value = scope;
                _around.Value = around;
            });
        }
        catch (Exception)
        {
            return Ending.Nothing;
        }
    }

    /// <summary>Adds <paramref name="fields"/> to everything until <c>Dispose</c>; the inner ones
    /// win.</summary>
    public IDisposable WithFields(object? fields)
    {
        try
        {
            var around = _around.Value;
            var all = around?.Fields is { } outer ? new Dictionary<string, object?>(outer, StringComparer.Ordinal) : new(StringComparer.Ordinal);
            foreach (var (name, value) in Redact.Fields(fields)) all[name] = value;
            _around.Value = (around ?? new Surroundings(new Trail())) with { Fields = all };
            return new Ending(() => _around.Value = around);
        }
        catch (Exception)
        {
            return Ending.Nothing;
        }
    }

    /// <summary>A request, a message or the call of a function: its own steps, and nobody's user nor fields
    /// yet.</summary>
    /// <param name="device">The device of the request.</param>
    /// <param name="read">Reads the route template of the request.</param>
    public IDisposable Request(string? device, Func<string?>? read)
    {
        try
        {
            var scope = _scope.Value;
            _scope.Value = null;
            var around = _around.Value;
            var route = read is null ? null : new Route(read);
            _around.Value = new Surroundings(new Trail(), null, device, route);
            return new Ending(() =>
            {
                route?.Freeze();
                _around.Value = around;
                _scope.Value = scope;
            });
        }
        catch (Exception)
        {
            return Ending.Nothing;
        }
    }

    /// <summary>The framework's user, read at the time of each log, error or flag. <c>Dispose</c> is the end
    /// of the request: it reads the user one last time, marks the span and lets go of the context.</summary>
    public IDisposable UseAmbient(Func<string?> resolve)
    {
        try
        {
            var ambient = new Ambient(resolve);
            _ambient.Value = ambient;
            return new Ending(() =>
            {
                // a WithUser in the code has already marked the span, and wins
                if (ambient.Current().Scope is { } person) ActiveSpan.TagIfMissing(SpanTag, person.Id);
                ambient.Freeze();
            });
        }
        catch (Exception)
        {
            return Ending.Nothing;
        }
    }

    /// <summary>The end of a piece of code, only once, and without throwing in the app's
    /// <c>using</c>.</summary>
    private sealed class Ending(Action? end) : IDisposable
    {
        public static readonly Ending Nothing = new(null);
        private Action? _end = end;

        public void Dispose()
        {
            try
            {
                Interlocked.Exchange(ref _end, null)?.Invoke();
            }
            catch (Exception)
            {
                // nothing to undo
            }
        }
    }
}
