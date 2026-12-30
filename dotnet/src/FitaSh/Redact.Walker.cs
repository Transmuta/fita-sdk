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

        // a database's sentence in it is read before the piece takes the number that says which database it is
        private string HidePiece(string text, DriverText.Known known) =>
            AroundSecrets(text, policy, it => DriverText.Statement(DriverText.Clean(it, known with { Query = false })));

        // Simple values first; the rest counts for the depth and for the cycle.
        public object? Walk(object? v, int depth, DriverText.Known known)
        {
            switch (v)
            {
                case null:
                    return null;
                case bool b:
                    return b;
                case string s:
                    return Text(s, policy, known);
                case char c:
                    return Text(c.ToString(), policy, known);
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
                    return Text(v is Type t ? t.FullName ?? t.Name : Str(v), policy, known);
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
                        return Map(Errors.Describe(error), depth, known);
                    case IQueryable:
                        // reading it runs the query, which is the app's to run
                        return "[query]";
                    case IDictionary or IEnumerable<KeyValuePair<string, object?>> or IEnumerable<KeyValuePair<string, string?>>:
                        return Map(v, depth, known);
                    case IEnumerable items when HoldsPairs(v):
                        return Pairs(items) is { } pairs ? Map(pairs, depth, known) : Text(Str(v), policy, known);
                    case IEnumerable items:
                        return List(items, depth, known);
                }
                return IsPlainObject(v) ? Map(v, depth, known) : Text(Str(v), policy, known);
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
        private Dictionary<string, object?> Map(object v, int depth, DriverText.Known known)
        {
            var fields = new Dictionary<string, object?>(StringComparer.Ordinal);
            var free = depth == 0 ? uncounted : null;
            var counted = 0;
            foreach (var (key, val) in Entries(v, free is null ? MaxKeys : int.MaxValue, static (p, owner) => p.GetValue(owner)))
            {
                if (free is null || free(key) || ++counted <= MaxKeys) fields[key] = val;
            }
            // an app's object has its properties in capitals, and is read as any other
            var isQuery = known.Query || DriverText.HasQuery(fields);
            var inside = known with { Mysql = known.Mysql || MysqlErrors.IsOne(fields) };
            var gorm = DriverText.IsGorm(fields);
            // Laravel's message, with the parameters in the fields beside it
            var listed = depth == 0 && DriverText.WaitsForParameters((fields.GetValueOrDefault("message") ?? fields.GetValueOrDefault("msg")) as string);
            var command = DriverText.CommandOf(fields);
            var output = new Dictionary<string, object?>(StringComparer.Ordinal);
            foreach (var (key, value) in fields)
            {
                var val = command is not null && DriverText.IsDocument(key) && !IsEmpty(value) ? DriverText.HideDocument(value!, command) : value;
                var parameters = ((isQuery || listed) && DriverText.IsBind(key)) || (listed && DriverText.IsListed(key, val));
                var hidden = (parameters && !IsEmpty(val)) || key is "failingDocumentId" or "consideredValue" or "consideredValues" || policy.IsSecretName(key, val);
                // only the query's own fields are read as one, and in an ORM's logger the message too
                var its = isQuery && DriverText.IsQueryField(key) ? inside with { Query = true, Gorm = inside.Gorm || gorm } : inside;
                var clean = hidden ? Redacted : Walk(isQuery && key == "where" && val is string piece ? HidePiece(piece, inside) : val, depth + 1, its);
                if (key == "BatchCommands" && clean is List<object?> commands) clean = commands.Select(DriverText.Command).ToList();
                // the name is app text as much as the value is
                if (!ReferenceEquals(clean, Missing)) output[Text(key, policy)] = clean;
            }
            return output;
        }

        private static bool IsEmpty(object? value) => value is null or bool or ICollection { Count: 0 };

        private List<object?> List(IEnumerable items, int depth, DriverText.Known known)
        {
            var output = new List<object?>();
            foreach (var item in items)
            {
                if (output.Count >= MaxItems) break;
                var clean = Walk(item, depth + 1, known);
                output.Add(ReferenceEquals(clean, Missing) ? null : clean);
            }
            return output;
        }

        // JSON does not have these three: they go as text.
        private static object Number(double d) =>
            double.IsFinite(d) ? d : double.IsNaN(d) ? "NaN" : d > 0 ? "Infinity" : "-Infinity";
    }
}
