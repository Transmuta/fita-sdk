defmodule Scenario do
  @moduledoc """
  The app of the end-to-end scenario (e2e/README.md at the root of the repository): what a customer's
  app would do, with only the configuration from the environment.
  """

  require Logger
  require OpenTelemetry.Tracer, as: Tracer

  defmodule GatewayError do
    @moduledoc "The gateway's error, with the cause in the `:cause` field (the SDK's convention)."
    defexception [:message, :cause]
  end

  defmodule Checkout do
    @moduledoc """
    The scenario's server. The route has a parameter, so that the check of the metrics sees that the
    template goes out (`/v1/:step`), and not the URL (`/v1/checkout`).
    """
    use Plug.Router, copy_opts_to_assign: :problems

    plug(:match)
    plug(:dispatch)

    # the health probe, failing: even with an error, the routine doesn't become a trace (contract/routine.json)
    get "/healthz" do
      FitaSh.info("health probed")
      send_resp(conn, 503, "")
    end

    get "/v1/:step" do
      case step do
        "checkout" -> checkout(conn, conn.assigns.problems)
        "stock" -> stock(conn)
        _other -> send_resp(conn, 404, "")
      end
    end

    # the request without an error: with rate 0, it doesn't become a trace
    defp stock(conn) do
      FitaSh.info("stock checked")
      send_resp(conn, 200, "")
    end

    defp checkout(conn, problems) do
      run = System.get_env("FITA_RELEASE", "")

      FitaSh.with_user("u_4932", fn ->
        Scenario.expect(problems, "new-checkout", FitaSh.flag("new-checkout", false), true)
        Scenario.expect(problems, "internal-limit", FitaSh.flag("internal-limit", false), true)
        FitaSh.identify("u_4932", %{email: "ana@example.com", company: "Shop X"})
        FitaSh.track("purchased", %{revenue: 129.9, order: 88_231})

        FitaSh.info("charging order", %{
          order: 88_231,
          password: "must-not-leak",
          cpf: "529.982.247-25",
          # what can't be a secret stays (a count, a yes or no), and so does the name the config allows; a number in
          # a credential's field doesn't
          prompt_tokens: 812,
          hasPassword: true,
          token_count: 3,
          reset_token: 482_913
        })

        Logger.info("order #{88_231} confirmed")

        # a structured logger's line: its own message, level and fields (contract/log-lines.json)
        Logger.info(JSON.encode!(%{message: "payment queued", severity: "warning", gateway: "pix"}))

        # a span without an error inside the request with an error: it has to arrive along, with rate 0
        Tracer.with_span "check stock", %{} do
          :ok
        end

        id =
          try do
            raise GatewayError,
              message: "gateway down #{run}",
              cause: %RuntimeError{message: "database timeout"}
          rescue
            e -> FitaSh.capture_error(e, %{order: 88_231}, stacktrace: __STACKTRACE__)
          end

        Scenario.expect(problems, "error id", is_binary(id) and id =~ ~r/^[0-9a-f]{32}$/, true)

        # two calls become a single point, with the sum
        for _ <- 1..2 do
          FitaSh.metric("orders.paid", 1, %{gateway: "pix", password: "must-not-leak"},
            type: :counter
          )
        end

        FitaSh.metric("queue.emails", 7)
        FitaSh.metric("charge.duration", 0.2, %{}, type: :histogram, unit: "s")
        send_resp(conn, 502, "")
      end)
    end
  end

  @doc "Keeps what came out different from the expected."
  def expect(problems, what, got, want) do
    if got != want do
      Agent.update(problems, &["#{what}: got #{inspect(got)}, expected #{inspect(want)}" | &1])
    end
  end

  @doc """
  The request the app itself makes to its server, through `:httpc`, with OpenTelemetry's client span and
  `traceparent` (`:httpc` has no ready-made instrumentation).
  """
  def request(url) do
    Tracer.with_span "GET", %{
      kind: :client,
      attributes: %{"http.request.method" => "GET", "url.full" => url}
    } do
      headers = :otel_propagator_text_map.inject([])
      headers = Enum.map(headers, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)

      case :httpc.request(:get, {to_charlist(url), headers}, [timeout: 10_000],
             body_format: :binary
           ) do
        {:ok, {{_, status, _}, _headers, _body}} ->
          Tracer.set_attribute("http.response.status_code", status)
          if status >= 500, do: Tracer.set_status(:error, "")
          status

        {:error, reason} ->
          Tracer.set_status(:error, inspect(reason))
          {:error, reason}
      end
    end
  end
end
