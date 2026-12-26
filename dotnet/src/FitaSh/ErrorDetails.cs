using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Data.Common;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Linq;
using System.Net.Http;
using System.Net.Sockets;
using System.Reflection;

namespace FitaSh;

/// <summary>
/// What an error says besides its type, message and stack: the code and the names that the system and the
/// database drivers put on it (<c>contract/error_details.json</c>).
/// </summary>
/// <remarks>A closed list, and never everything on the error: a driver also puts the values of the row there
/// (Npgsql's <c>Detail</c>). The drivers are read by the shape of their errors, so the SDK depends on
/// none.</remarks>
internal static class ErrorDetails
{
    private const int MaxText = 200;
    private const int MaxErrors = 10;

    // Each detail, and the properties that carry it.
    private static readonly (string Name, string[] Properties)[] Names =
    [
        ("code", ["Code"]),
        ("errno", ["Errno"]),
        ("syscall", ["Syscall"]),
        ("hostname", ["Hostname"]),
        ("address", ["Address"]),
        ("port", ["Port"]),
        ("status", ["Status"]),
        ("statusCode", ["StatusCode"]),
        ("severity", ["InvariantSeverity", "Severity"]),
        ("sqlState", ["SqlState"]),
        ("schema", ["Schema", "SchemaName"]),
        ("table", ["Table", "TableName"]),
        ("column", ["Column", "ColumnName"]),
        ("constraint", ["Constraint", "ConstraintName"]),
    ];

    private static readonly ConcurrentDictionary<Type, (string Name, PropertyInfo Property)[]> Known = new();

    /// <summary>The details of the error and of what caused it, by name: the closest to the error the app saw
    /// wins.</summary>
    public static Dictionary<string, object?> Of(Exception error)
    {
        var output = new Dictionary<string, object?>(StringComparer.Ordinal);
        var seen = new HashSet<Exception>(ReferenceEqualityComparer.Instance);
        var waiting = new Queue<Exception>([error]);
        while (seen.Count < MaxErrors && waiting.TryDequeue(out var current))
        {
            if (!seen.Add(current)) continue;
            foreach (var (name, value) in Own(current)) output.TryAdd(name, value);
            foreach (var inner in Errors.Inner(current)) waiting.Enqueue(inner);
            if (current.InnerException is { } cause) waiting.Enqueue(cause);
        }
        return output;
    }

    /// <summary>The details on this error alone.</summary>
    public static Dictionary<string, object?> Own(Exception error)
    {
        var output = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var (name, property) in Known.GetOrAdd(error.GetType(), Find))
        {
            if (!output.ContainsKey(name) && Read(property, error) is { } value) output[name] = value;
        }
        switch (error)
        {
            case SocketException socket:
                output["code"] = socket.SocketErrorCode.ToString();
                // a name that does not resolve has a negative number of .NET's own, which is no errno
                if (socket.NativeErrorCode > 0) output["errno"] = (long)socket.NativeErrorCode;
                break;
            case HttpRequestException { HttpRequestError: not HttpRequestError.Unknown } http:
                output["code"] = http.HttpRequestError.ToString();
                break;
            case DbException database:
                // MySQL and SQL Server have a number of their own, and SQLite, a code; for the others (Postgres),
                // the code is the SQLSTATE
                if (Number(database) is { } number) output["code"] = number;
                else if (output.Remove("sqlState", out var state)) output["code"] = state;
                break;
        }
        return output;
    }

    [UnconditionalSuppressMessage("Trimming", "IL2070", Justification = "A property the trimmer removed is a detail that does not go.")]
    private static (string, PropertyInfo)[] Find(Type type)
    {
        const BindingFlags Public = BindingFlags.Instance | BindingFlags.Public;
        return
        [
            .. from detail in Names
               from name in detail.Properties
               from property in type.GetProperties(Public)
               where property.Name == name && property.GetMethod is { IsPublic: true } && property.GetIndexParameters().Length == 0
               select (detail.Name, property),
        ];
    }

    [UnconditionalSuppressMessage("Trimming", "IL2075", Justification = "A property the trimmer removed is a detail that does not go.")]
    private static long? Number(DbException error)
    {
        foreach (var name in new[] { "Number", "SqliteErrorCode" })
        {
            if (error.GetType().GetProperty(name) is { } property && Read(property, error) is long number) return number;
        }
        return null;
    }

    // A text or a number; the rest is not a detail.
    private static object? Read(PropertyInfo property, Exception error)
    {
        try
        {
            return property.GetValue(error) switch
            {
                string { Length: > 0 } text => Utf16.Cut(text, MaxText),
                System.Net.HttpStatusCode status => (long)status,
                Enum name => name.ToString(),
                double number => double.IsFinite(number) ? number : null,
                int or long or short or byte or sbyte or ushort or uint => Convert.ToInt64(property.GetValue(error), CultureInfo.InvariantCulture),
                _ => null,
            };
        }
        catch (Exception)
        {
            return null;
        }
    }
}
