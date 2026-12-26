using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net;

namespace FitaSh;

/// <summary>The redacted copy of a value, on the inside, with the size limits.</summary>
internal static partial class Redact
{
    // What does not go: the field disappears.
    private static readonly object Missing = new();

    // uncounted says which fields of the outer object do not count towards the limit; null: they all count.
    private sealed class Walker(Policy policy, Func<string, bool>? uncounted)
    {
        private int _objects;
        private readonly HashSet<object> _seen = new(ReferenceEqualityComparer.Instance);

        // Simple values first; the rest counts for the depth and for the cycle.
        public object? Walk(object? v, int depth)
        {
            switch (v)
            {
                case null:
                    return null;
                case bool b:
                    return b;
                case string s:
                    return Text(s, policy);
                case char c:
                    return Text(c.ToString(), policy);
                case int or long or short or sbyte or byte or ushort or uint:
                    return Convert.ToInt64(v, CultureInfo.InvariantCulture);
                case ulong ul:
                    // without the object, C# would make a double of both, and a large id would go out rounded
                    return ul <= long.MaxValue ? (object)(long)ul : (double)ul;
                case double d:
                    return Number(d);
                case float f:
                    return Number(f);
                case decimal m:
                    return (double)m;
                case Delegate:
                    return Missing;
                case Enum e:
                    return e.ToString();
                case DateTime dt:
                    return dt.Kind == DateTimeKind.Utc
                        ? dt.ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", CultureInfo.InvariantCulture)
                        : dt.ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF", CultureInfo.InvariantCulture);
                case DateTimeOffset dto:
                    return dto.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", CultureInfo.InvariantCulture);
                case DateOnly date:
                    return date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                case TimeOnly time:
                    return time.ToString("HH:mm:ss.FFFFFFF", CultureInfo.InvariantCulture);
                case TimeSpan span:
                    return span.ToString("c", CultureInfo.InvariantCulture);
                case Guid guid:
                    return guid.ToString("D");
                case Uri or Version or IPAddress or Type:
                    return Text(v is Type t ? t.FullName ?? t.Name : Str(v), policy);
            }
            if (depth >= MaxDepth) return "[…]";
            if (!_seen.Add(v)) return "[circular]";
            // within the other limits, a dozen objects that all point to each other would take hundreds of
            // millions of steps, with the app stopped
            if (++_objects > MaxObjects) return "[…]";
            try
            {
                switch (v)
                {
                    case byte[] bytes:
                        return "[" + bytes.Length.ToString(CultureInfo.InvariantCulture) + " bytes]";
                    case ReadOnlyMemory<byte> rom:
                        return "[" + rom.Length.ToString(CultureInfo.InvariantCulture) + " bytes]";
                    case Memory<byte> mem:
                        return "[" + mem.Length.ToString(CultureInfo.InvariantCulture) + " bytes]";
                    case Exception error:
                        return Map(Errors.Describe(error), depth);
                    case IQueryable:
                        // reading it runs the query, which is the app's to run
                        return "[query]";
                    case IDictionary or IEnumerable<KeyValuePair<string, object?>> or IEnumerable<KeyValuePair<string, string?>>:
                        return Map(v, depth);
                    case IEnumerable items when HoldsPairs(v):
                        return Pairs(items) is { } pairs ? Map(pairs, depth) : Text(Str(v), policy);
                    case IEnumerable items:
                        return List(items, depth);
                }
                return IsPlainObject(v) ? Map(v, depth) : Text(Str(v), policy);
            }
            catch (Exception)
            {
                return Unreadable;
            }
            finally
            {
                _seen.Remove(v);
            }
        }

        // A property that throws hides the whole object: it is only one field of the log.
        private Dictionary<string, object?> Map(object v, int depth)
        {
            var output = new Dictionary<string, object?>(StringComparer.Ordinal);
            var free = depth == 0 ? uncounted : null;
            var counted = 0;
            foreach (var (key, val) in Entries(v, free is null ? MaxKeys : int.MaxValue, static (p, owner) => p.GetValue(owner)))
            {
                if (free is not null && !free(key) && ++counted > MaxKeys) continue;
                var clean = policy.IsSecretName(key, val) ? Redacted : Walk(val, depth + 1);
                // the name is app text as much as the value is
                if (!ReferenceEquals(clean, Missing)) output[Text(key, policy)] = clean;
            }
            return output;
        }

        private List<object?> List(IEnumerable items, int depth)
        {
            var output = new List<object?>();
            foreach (var item in items)
            {
                if (output.Count >= MaxItems) break;
                var clean = Walk(item, depth + 1);
                output.Add(ReferenceEquals(clean, Missing) ? null : clean);
            }
            return output;
        }

        // JSON does not have these three: they go as text.
        private static object Number(double d) =>
            double.IsFinite(d) ? d : double.IsNaN(d) ? "NaN" : d > 0 ? "Infinity" : "-Infinity";
    }
}
