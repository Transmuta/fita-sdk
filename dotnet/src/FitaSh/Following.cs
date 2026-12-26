using System;
using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Linq;
using System.Threading.Tasks;

namespace FitaSh;

/// <summary>
/// Runs a function of the app and says when it ended, with its error or none; a task is followed to its end.
/// What the function gives and what it throws reach the app as they are.
/// </summary>
internal static class Following
{
    public static void Run(Action fn, Action<Exception?> end)
    {
        Start<object?>(() =>
        {
            fn();
            return null;
        }, end);
        end(null);
    }

    public static T Run<T>(Func<T> fn, Action<Exception?> end)
    {
        var result = Start(fn, end);
        // a task behind another type (object, a T of the app's own) is followed without being replaced
        if (result is Task task)
        {
            _ = task.ContinueWith(t => end(ErrorOf(t)), default, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        }
        else
        {
            if (IsLazy(result))
            {
                var client = Fita.Client;
                client.Warn("lazy", "a function given to Fita returned a sequence that is only read later: it counts as finished before that. Read it inside the function (ToListAsync, await foreach).");
            }
            end(null);
        }
        return result;
    }

    public static Task Run(Func<Task> fn, Action<Exception?> end)
    {
        var task = Start(fn, end);
        return task is null ? task! : Wait();

        async Task Wait()
        {
            try
            {
                await task.ConfigureAwait(false);
            }
            catch (Exception error)
            {
                end(error);
                throw;
            }
            end(null);
        }
    }

    public static Task<T> Run<T>(Func<Task<T>> fn, Action<Exception?> end)
    {
        var task = Start(fn, end);
        return task is null ? task! : Wait(new ValueTask<T>(task), end).AsTask();
    }

    public static ValueTask Run(Func<ValueTask> fn, Action<Exception?> end)
    {
        return Wait(Start(fn, end));

        async ValueTask Wait(ValueTask task)
        {
            try
            {
                await task.ConfigureAwait(false);
            }
            catch (Exception error)
            {
                end(error);
                throw;
            }
            end(null);
        }
    }

    public static ValueTask<T> Run<T>(Func<ValueTask<T>> fn, Action<Exception?> end) => Wait(Start(fn, end), end);

    private static async ValueTask<T> Wait<T>(ValueTask<T> task, Action<Exception?> end)
    {
        T result;
        try
        {
            result = await task.ConfigureAwait(false);
        }
        catch (Exception error)
        {
            end(error);
            throw;
        }
        end(null);
        return result;
    }

    private static T Start<T>(Func<T> fn, Action<Exception?> end)
    {
        try
        {
            return fn();
        }
        catch (Exception error)
        {
            end(error);
            throw;
        }
    }

    private static Exception? ErrorOf(Task task) =>
        task.Exception is { } group ? group.InnerExceptions.FirstOrDefault() ?? group : task.IsCanceled ? new TaskCanceledException(task) : null;

    // Reading it here would run the app's query, or consume what can only be read once.
    [UnconditionalSuppressMessage("Trimming", "IL2075", Justification = "An interface the trimmer removed is one nobody reads the sequence through.")]
    private static bool IsLazy(object? result) => result is IQueryable
        || (result is not null and not string && Array.Exists(result.GetType().GetInterfaces(), i => i.IsGenericType && i.GetGenericTypeDefinition() == typeof(IAsyncEnumerable<>)));
}
