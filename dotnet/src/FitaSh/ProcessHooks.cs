using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading.Tasks;

namespace FitaSh;

/// <summary>
/// The process hooks: the error nobody handled, the normal end and <c>SIGTERM</c>. None of them changes how
/// the process ends; they only hold the end back for the sending, for up to 2 s.
/// </summary>
/// <param name="capture">Sends an unhandled error, with the name of the hook that caught it.</param>
/// <param name="atExit">Sends what is left and waits for it.</param>
internal sealed class ProcessHooks(Action<Exception, string> capture, Action atExit)
{
    private readonly List<Action> _undo = [];
    private PosixSignalRegistration? _sigterm;

    /// <summary>The error nobody handled.</summary>
    public void CaptureUnhandled()
    {
        // Sends it and waits up to 2 s; what ends the process is .NET itself, after this, as without the SDK
        // (on Linux, with SIGABRT: code 134).
        UnhandledExceptionEventHandler onUnhandled = (_, e) =>
        {
            if (e.ExceptionObject is Exception error) capture(error, "AppDomain.UnhandledException");
            atExit();
        };
        AppDomain.CurrentDomain.UnhandledException += onUnhandled;
        _undo.Add(() => AppDomain.CurrentDomain.UnhandledException -= onUnhandled);

        // The Task that failed and nobody looked at: the process carries on, and the error goes to Fita.
        EventHandler<UnobservedTaskExceptionEventArgs> onUnobserved = (_, e) =>
        {
            if (e.Exception is { } error) capture(error.InnerExceptions.Count == 1 ? error.InnerExceptions[0] : error, "UnobservedTaskException");
        };
        TaskScheduler.UnobservedTaskException += onUnobserved;
        _undo.Add(() => TaskScheduler.UnobservedTaskException -= onUnobserved);
    }

    /// <summary>The normal end and <c>SIGTERM</c>.</summary>
    public void FlushOnExit()
    {
        EventHandler onExit = (_, _) => atExit();
        AppDomain.CurrentDomain.ProcessExit += onExit;
        _undo.Add(() => AppDomain.CurrentDomain.ProcessExit -= onExit);

        // A SIGTERM nobody handles kills the process without going through ProcessExit. The SDK waits up to 2
        // s for the sending and does not cancel the signal: the process ends as it would without it (by the
        // signal, code 143), and an app that handles SIGTERM (the Generic Host, for example) is still the one
        // deciding.
        try
        {
            _sigterm = PosixSignalRegistration.Create(PosixSignal.SIGTERM, _ => atExit());
            _undo.Add(ReleaseSigterm);
        }
        catch (Exception)
        {
            // a platform without the signal carries on without it
        }
    }

    /// <summary>Lets go of <c>SIGTERM</c>: the app's host is what takes care of it.</summary>
    public void ReleaseSigterm() => _sigterm?.Dispose();

    /// <summary>Removes them all, from the last to the first.</summary>
    public void Remove()
    {
        for (var i = _undo.Count - 1; i >= 0; i--)
        {
            try
            {
                _undo[i]();
            }
            catch (Exception)
            {
                // carries on turning off the rest
            }
        }
        _undo.Clear();
    }
}
