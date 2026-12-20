using System;
using System.Threading;
using FitaSh;

// Each mode is a customer's app, with everything from the environment (FITA_KEY, FITA_HOST, FITA_SERVICE).
Fita.Init();
switch (args.Length > 0 ? args[0] : "")
{
    case "crash":
        // the error nobody handles: the SDK sends it, and .NET writes to stderr and ends by SIGABRT
        Charge();
        break;
    case "thread-crash":
        var thread = new Thread(() => throw new InvalidOperationException("crash in the thread"));
        thread.Start();
        thread.Join();
        break;
    case "handled":
        // an app that handles its own error decides how it ends
        try
        {
            Charge();
        }
        catch (InvalidOperationException e)
        {
            Fita.CaptureError(e);
            Console.Error.WriteLine("the app handled it its own way: " + e.Message);
            return 1;
        }
        break;
    case "exit-flush":
        // the normal end sends what is in the queue, without anyone calling Close
        Fita.Info("last log");
        Fita.Metric("orders", 1, type: MetricType.Counter);
        return 0;
    case "flush-exit":
        // a script that calls Flush at the end, with Fita not answering: the end of the process does not wait
        // again
        Fita.Info("last log");
        Fita.Flush();
        Console.WriteLine(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        return 0;
    case "sigterm":
        // a SIGTERM nobody handles: the SDK sends what is left and the process ends by the signal
        Fita.Info("before the signal");
        Console.WriteLine("ready");
        Thread.Sleep(30_000);
        return 0;
}
return 0;

static void Charge() => throw new InvalidOperationException("unhandled crash");
