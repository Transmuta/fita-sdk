using System;
using System.Collections.Generic;
using System.Threading;

namespace FitaSh;

/// <summary>The user of a piece of code (<c>Fita.WithUser</c>) and the variant of each flag consulted
/// there.</summary>
internal sealed class Scope(string id)
{
    private readonly object _lock = new();
    private readonly Dictionary<string, string> _flags = new(StringComparer.Ordinal);
    private string? _email;
    private string? _company;

    public string Id { get; } = id;

    public string? Email
    {
        get
        {
            lock (_lock) return _email;
        }
    }

    /// <summary>What <c>Fita.Identify</c> said about the user; what came empty does not erase what was
    /// there.</summary>
    public void Identify(string? email, string? company)
    {
        lock (_lock)
        {
            if (!string.IsNullOrEmpty(email)) _email = email;
            if (!string.IsNullOrEmpty(company)) _company = company;
        }
    }

    /// <summary>The user, as the flag rules read it.</summary>
    public Dictionary<string, object?> FlagContext()
    {
        var context = new Dictionary<string, object?>(StringComparer.Ordinal) { ["id"] = Id };
        lock (_lock)
        {
            if (_email is not null) context["email"] = _email;
            if (_company is not null) context["company"] = _company;
        }
        return context;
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
            var id = fn();
            return string.IsNullOrEmpty(id) ? null : id;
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

/// <summary>
/// Who the current user is, in this flow and in the tasks that start in it: that of <c>WithUser</c> and,
/// without it, the one the framework reports. Whoever comes in also goes to the active span of the trace
/// (<c>enduser.id</c>).
/// </summary>
internal sealed class People
{
    private const string SpanTag = "enduser.id";
    private readonly AsyncLocal<Scope?> _scope = new();
    private readonly AsyncLocal<Ambient?> _ambient = new();

    /// <summary>The current user, or <c>null</c>.</summary>
    public Scope? Current()
    {
        if (_scope.Value is { } scope) return scope;
        if (_ambient.Value is not { } ambient) return null;
        var (person, fresh) = ambient.Current();
        if (fresh && person is not null) ActiveSpan.Tag(SpanTag, person.Id);
        return person;
    }

    /// <summary>The user <paramref name="id"/> until <c>Dispose</c>, which brings back the previous
    /// one.</summary>
    public IDisposable With(string? id)
    {
        try
        {
            if (string.IsNullOrEmpty(id)) return Ending.Nothing;
            var previous = _scope.Value;
            _scope.Value = new Scope(id);
            ActiveSpan.Tag(SpanTag, id);
            return new Ending(() => _scope.Value = previous);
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
