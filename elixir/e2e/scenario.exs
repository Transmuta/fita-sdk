# The end-to-end scenario (e2e/README.md): everything comes from the environment (FITA_KEY, FITA_HOST,
# FITA_SERVICE and FITA_RELEASE). Exits with 0 only if every answer from the SDK is the expected one.
{:ok, problems} = Agent.start_link(fn -> [] end)
expect = &Scenario.expect(problems, &1, &2, &3)

# starts the SDK passing in code only a count with a secret's name, which the project also lets in
FitaSh.init(redact: [allow: ["token_count"]])

expect.("flag before the rules", FitaSh.flag("new-checkout", false), false)
expect.("ready", FitaSh.ready(5000), true)

# the user's work happens inside a request that the app itself receives
{:ok, server} =
  Bandit.start_link(plug: {Scenario.Checkout, problems}, ip: :loopback, port: 0, startup_log: false)

{:ok, {_ip, port}} = ThousandIsland.listener_info(server)

status = Scenario.request("http://127.0.0.1:#{port}/v1/checkout?token=must-not-leak")
expect.("the request responded", status, 502)

probe = Scenario.request("http://127.0.0.1:#{port}/healthz")
expect.("the health probe responded", probe, 503)

quiet = Scenario.request("http://127.0.0.1:#{port}/v1/stock")
expect.("the request without an error responded", quiet, 200)

expect.("close", FitaSh.close(10_000), true)

case Agent.get(problems, & &1) do
  [] ->
    :ok

  found ->
    IO.puts(
      :stderr,
      "the scenario failed:\n" <> Enum.map_join(Enum.reverse(found), "\n", &"  #{&1}")
    )

    System.halt(2)
end
