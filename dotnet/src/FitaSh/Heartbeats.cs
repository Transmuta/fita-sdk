using System;
using System.Collections.Generic;

namespace FitaSh;

/// <summary>How a job went, for <see cref="Fita.Heartbeat"/>.</summary>
public enum HeartbeatStatus
{
    /// <summary>It ran.</summary>
    Ok,

    /// <summary>It failed.</summary>
    Error,
}

/// <summary>
/// "The job ran", or failed, for the heartbeat with this slug in Monitors
/// (<c>contract/heartbeats.json</c>). It goes as Sentry's check-in, in the queue of the errors.
/// </summary>
internal sealed class Heartbeats(Config c, Guard guard, Lane lane)
{
    private const int MaxSlug = 128;

    /// <summary>Says how the job went.</summary>
    public void Send(string? slug, HeartbeatStatus status, TimeSpan? duration)
    {
        var name = slug?.Trim() ?? "";
        if (name.Length is 0 or > MaxSlug)
        {
            guard.Warn("heartbeat", "Heartbeat needs the heartbeat's slug, a text of up to " + MaxSlug + " characters: nothing was sent.");
            return;
        }
        var how = status == HeartbeatStatus.Error ? "error" : "ok";
        var body = new Dictionary<string, object?>
        {
            ["check_in_id"] = Errors.EventId(),
            ["monitor_slug"] = name,
            ["status"] = how,
            ["environment"] = c.Env,
        };
        if (c.Release is not null) body["release"] = c.Release;
        if (duration is { } took && took >= TimeSpan.Zero) body["duration"] = Math.Round(took.TotalMilliseconds, MidpointRounding.AwayFromZero) / 1000;
        if (c.DryRun)
        {
            guard.Print("(development, not sent) check-in " + name + " " + how);
            return;
        }
        var header = new Dictionary<string, object?> { ["sent_at"] = Time.Iso(DateTimeOffset.UtcNow), ["sdk"] = Client.Sdk };
        lane.Push(Payload.Lines(Json.Bytes(header), Json.Bytes(new Dictionary<string, object?> { ["type"] = "check_in" }), Json.Bytes(body)), Levels.Of("error"));
    }
}
