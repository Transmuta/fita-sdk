using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading;
using Xunit;

namespace FitaSh.Tests;

/// <summary>The flag rules and the cohort questions against Fita: the rejection, the broken answer, the cache
/// and what is left after <c>Close</c>.</summary>
public class FlagsFromFita : ClientBase
{
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(5);

    private static Dictionary<string, object?> Vip => Toggle("vip", [new Dictionary<string, object?>
    {
        ["who"] = new Dictionary<string, object?> { ["kind"] = "cohort", ["value"] = "vip" },
        ["percent"] = 100L,
        ["split"] = new Dictionary<string, object?> { ["on"] = 100L },
    }]);

    private const string InTheCohort = "{\"flags\":{\"vip\":{\"variant\":\"on\",\"value\":\"true\"}}}";

    private static bool Ask(Client c, string person)
    {
        using (c.WithUser(person)) return c.Flag("vip", false);
    }

    private static void Until(Func<bool> done)
    {
        for (var i = 0; i < 300 && !done(); i++) Thread.Sleep(10);
        Assert.True(done());
    }

    [Fact]
    public void the_cohort_answer_decides_and_is_asked_once_while_it_is_fresh()
    {
        Ingest.Rules = [Vip];
        Ingest.Bodies["/v1/flags"] = InTheCohort;
        var c = Start();
        Assert.True(c.Ready(Wait));
        Assert.False(Ask(c, "u_vip"));
        Until(() => Ask(c, "u_vip"));
        for (var i = 0; i < 10; i++) Assert.True(Ask(c, "u_vip"));
        Assert.Single(Ingest.At("/v1/flags"));
    }

    [Fact]
    public void after_close_the_flags_decide_with_the_last_rules_and_nothing_more_is_asked()
    {
        Ingest.Rules = [Vip, Toggle("everyone", [Everyone])];
        Ingest.Bodies["/v1/flags"] = InTheCohort;
        var c = Start();
        Assert.True(c.Ready(Wait));
        Until(() => Ask(c, "u_vip"));
        c.Close(Wait);
        var before = Ingest.All().Count;
        Assert.True(Ask(c, "u_vip"));
        // a new user is not asked about: it decides without the cohort, and not with the caller's fallback
        using (c.WithUser("u_new")) Assert.False(c.Flag("vip", true));
        Assert.True(c.Flag("everyone", false));
        Assert.Equal("on", c.Variant("everyone", "x"));
        Assert.True(c.Ready(TimeSpan.Zero));
        Thread.Sleep(200);
        Assert.Equal(before, Ingest.All().Count);
        Assert.Empty(Warnings);
    }

    [Fact]
    public void after_close_no_exposure_is_made()
    {
        Ingest.Rules = [Toggle("everyone", [Everyone])];
        var seen = 0;
        var c = Start(o => o.BeforeSend = item =>
        {
            seen++;
            return item;
        });
        Assert.True(c.Ready(Wait));
        c.Close(Wait);
        using (c.WithUser("u_1")) Assert.True(c.Flag("everyone", false));
        Assert.Equal(0, seen);
    }

    [Fact]
    public void a_refused_key_warns_and_does_not_insist()
    {
        Ingest.Status["/v1/flags/rules"] = 403;
        var c = Start(o => o.FlagsInterval = TimeSpan.FromMilliseconds(20));
        Ingest.WaitFor("/v1/flags/rules");
        Assert.False(c.Ready(TimeSpan.FromMilliseconds(500)));
        Assert.Single(Ingest.At("/v1/flags/rules"));
        Assert.Contains("flags: rejected (flags): the plan does not include the product", Warnings);
    }

    [Theory]
    [InlineData("")]
    [InlineData("this is not json")]
    public void a_broken_answer_is_tried_again_after_a_wait_and_the_fallback_answers_meanwhile(string body)
    {
        Ingest.Rules = [Toggle("everyone", [Everyone])];
        Ingest.Bodies["/v1/flags/rules"] = body;
        var c = Start(o => o.FlagsInterval = TimeSpan.FromMilliseconds(20));
        Ingest.WaitFor("/v1/flags/rules");
        Assert.False(c.Ready(TimeSpan.FromMilliseconds(300)));
        Assert.False(c.Flag("everyone", false));
        Assert.Single(Ingest.At("/v1/flags/rules"));
        Ingest.Bodies.TryRemove("/v1/flags/rules", out _);
        Assert.True(c.Ready(Wait));
        Assert.True(c.Flag("everyone", false));
    }

    [Fact]
    public void the_rules_that_arrived_stay_when_fita_goes_down()
    {
        Ingest.Rules = [Toggle("everyone", [Everyone])];
        var c = Start(o => o.FlagsInterval = TimeSpan.FromMilliseconds(50));
        Assert.True(c.Ready(Wait));
        Ingest.Status["/v1/flags/rules"] = 500;
        var asked = Ingest.At("/v1/flags/rules").Count;
        Ingest.WaitFor("/v1/flags/rules", asked + 2);
        Assert.True(c.Flag("everyone", false));
    }

    [Fact]
    public void what_is_not_a_flag_in_the_answer_is_ignored()
    {
        Ingest.Rules = [Toggle("everyone", [Everyone]), "garbage", new Dictionary<string, object?> { ["key"] = "half made" }];
        var c = Start();
        Assert.True(c.Ready(Wait));
        Assert.True(c.Flag("everyone", false));
        Assert.True(c.Flag("half made", true));
    }

    [Fact]
    public void a_config_flag_answers_its_value_and_a_null_name_the_fallback()
    {
        var config = Toggle("limit", [Everyone]);
        config["kind"] = "config";
        config["variants"] = new List<object?>
        {
            new Dictionary<string, object?> { ["key"] = "off", ["value"] = "10" },
            new Dictionary<string, object?> { ["key"] = "on", ["value"] = "25" },
        };
        Ingest.Rules = [config];
        var c = Start();
        Assert.True(c.Ready(Wait));
        Assert.Equal("25", c.Variant("limit", "0"));
        Assert.Equal("0", c.Variant(null!, "0"));
    }

    [Theory]
    [InlineData("company", "Shop X", true)]
    [InlineData("company", "Other", false)]
    [InlineData("people", "ana@example.com, u_9", true)]
    [InlineData("people", "u_9", false)]
    public void the_email_and_the_company_of_identify_count_for_the_rules(string kind, string value, bool expected)
    {
        Ingest.Rules = [Toggle("x", [new Dictionary<string, object?>
        {
            ["who"] = new Dictionary<string, object?> { ["kind"] = kind, ["value"] = value },
            ["percent"] = 100L,
            ["split"] = new Dictionary<string, object?> { ["on"] = 100L },
        }])];
        var c = Start();
        Assert.True(c.Ready(Wait));
        using (c.WithUser("u_1"))
        {
            c.Identify("u_other", new Traits { Email = "other@example.com", Company = "Other" });
            c.Identify("u_1", new Traits { Email = "ana@example.com", Company = "Shop X" });
            // what came empty does not erase what was there
            c.Identify("u_1", new Traits { Email = "", Company = null });
            c.Identify("", new Traits { Email = "nobody@example.com", Company = null });
            Assert.Equal(expected, c.Flag("x", !expected));
        }
    }

    [Fact]
    public void each_user_is_exposed_once_per_flag()
    {
        Ingest.Rules = [Toggle("a", [Everyone]), Toggle("b", [Everyone])];
        var c = Start();
        Assert.True(c.Ready(Wait));
        foreach (var person in new[] { "u_1", "u_2", "u_1" })
        {
            using (c.WithUser(person))
            {
                c.Flag("a", false);
                c.Flag("b", false);
            }
        }
        Assert.True(c.Flush(Wait));
        Assert.Equal(["a u_1", "a u_2", "b u_1", "b u_2"], Ingest.Items("/v1/events").Select(e => e["flag"] + " " + e["person_id"]).Order(StringComparer.Ordinal));
        Assert.Empty(Regex.Matches(Warnings, "internal error"));
    }
}
