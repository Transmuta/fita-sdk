defmodule FitaSh.IntegrationsTest do
  @moduledoc """
  What the SDK does with each event of the libraries, without them: the events are handed over manually. With
  the real Phoenix, LiveView and Oban, it is in the integrations.
  """
  use FitaSh.Case, async: false

  alias FitaSh.{Context, Integrations, Scope}

  setup %{fake: fake} do
    start(fake)
    :ok
  end

  defp event(name, meta), do: Integrations.handle(name, %{}, meta, nil)

  defp fail(meta) do
    event([:oban, :job, :start], %{})
    event([:oban, :job, :exception], meta)
  end

  defp errors(fake) do
    assert FitaSh.flush(2000)
    for request <- FakeFita.requests(fake, "/api/1/envelope/"), do: envelope_event(request)
  end

  defp perform_error(reason), do: %{__struct__: Oban.PerformError, reason: reason}

  test "a job that fails becomes an error, once per run", %{fake: fake} do
    job = %{id: 7, worker: "MyApp.Charge", queue: "charges", attempt: 1, max_attempts: 3}
    meta = %{job: job, kind: :error, reason: %RuntimeError{message: "crashed"}, state: :failure}
    fail(meta)
    # the tracing package calls it too, in the same run
    Integrations.report_oban(meta)

    assert [event] = errors(fake)
    assert %{"oban.worker" => "MyApp.Charge", "oban.state" => "failure"} = event["tags"]
    assert %{"oban.job_id" => 7, "oban.max_attempts" => 3} = event["extra"]
    assert [%{"mechanism" => %{"type" => "oban"}} = value] = event["exception"]["values"]

    # without a stacktrace, and without the worker's module in this app, there is no frame to make up
    refute Map.has_key?(value, "stacktrace")
  end

  test "without a stacktrace, the frame is the one of the worker's perform", %{fake: fake} do
    fail(%{job: %{worker: inspect(__MODULE__)}, reason: %RuntimeError{message: "crashed"}})
    assert [event] = errors(fake)
    assert [%{"stacktrace" => %{"frames" => [frame]}}] = event["exception"]["values"]
    assert frame["function"] == "FitaSh.IntegrationsTest.perform/1"
  end

  test "a discarded and a canceled job aren't errors; {:error, exception} goes out as the exception",
       %{
         fake: fake
       } do
    fail(%{job: %{}, reason: perform_error({:discard, "no balance"})})
    fail(%{job: %{}, reason: perform_error({:cancel, "gave up"})})
    fail(%{job: %{}, reason: perform_error({:error, %ArgumentError{message: "bad"}})})
    fail(%{job: %{}, kind: :exit, reason: :timeout})

    # each error is a request of its own, and they go at the same time
    assert [bad, exited] =
             Enum.sort_by(errors(fake), &hd(&1["exception"]["values"])["type"])

    assert [%{"type" => "ArgumentError", "value" => "bad"}] = bad["exception"]["values"]
    assert [%{"type" => "ErlangError", "value" => value}] = exited["exception"]["values"]
    assert value =~ "timeout"
  end

  test "LiveView's user applies to its process, and is gone at the start of the next request" do
    socket = %{assigns: %{current_scope: %{user: %{id: 43}}}}
    event([:phoenix, :live_view, :mount, :stop], %{socket: socket})
    assert Scope.get().user == %{id: "43"}

    # another user in the same process
    event([:phoenix, :live_component, :handle_event, :start], %{
      socket: %{assigns: %{current_user: %{id: 44}}}
    })

    assert Scope.get().user == %{id: "44"}
    event([:bandit, :request, :start], %{})
    assert Scope.get() == nil
  end

  test "with a server that isn't Bandit, the request starts at Phoenix's endpoint" do
    agent = [{"accept", "*/*"}, {"user-agent", "Mozilla/5.0 (iPhone) Mobile"}]
    Scope.put_auto("the one before")
    event([:phoenix, :endpoint, :start], %{conn: %{method: "GET", req_headers: agent}})
    assert Scope.get() == nil
    assert Context.device() == "mobile"

    event([:phoenix, :endpoint, :start], %{conn: %{method: "GET", req_headers: nil}})
    assert Context.device() == nil
  after
    Context.close(nil)
  end

  test "an event with a strange shape doesn't raise in whoever emitted it" do
    event([:oban, :job, :exception], %{})
    event([:phoenix, :live_view, :mount, :stop], %{})
    event([:from, :another, :library], %{})
    event(:not_a_list, nil)
    assert Integrations.user_id(nil) == ""
  end
end
