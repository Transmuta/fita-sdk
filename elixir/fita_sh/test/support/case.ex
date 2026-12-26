defmodule FitaSh.Case do
  @moduledoc """
  The case of the tests that turn the SDK on: one fake Fita per test, the SDK running against it, the SDK's
  warnings collected (`warnings/0`) and everything turned off and cleaned at the end.
  """

  use ExUnit.CaseTemplate

  @key "fita_br_sec_test1234567890"

  using do
    quote do
      import FitaSh.Case
      alias FitaSh.FakeFita
    end
  end

  setup do
    reset()
    fake = FitaSh.FakeFita.start()

    FitaSh.FakeFita.respond(fake, "/v1/flags/rules", {200, [{"etag", "\"v1\""}], ~s({"flags":[]})})

    :ok =
      :logger.add_handler(:fita_sh_test, FitaSh.Case.Warnings, %{
        level: :all,
        config: %{pid: self()}
      })

    on_exit(fn ->
      FitaSh.close(500)
      :logger.remove_handler(:fita_sh_test)
      FitaSh.FakeFita.stop(fake)
      reset()
    end)

    %{fake: fake, key: @key}
  end

  @doc "Turns the SDK on against the fake Fita."
  def start(fake, opts \\ []) do
    FitaSh.init(
      # a release, so the warning of the one missing doesn't get into every test (release_test.exs covers it)
      Keyword.merge(
        [key: @key, host: fake.url, service: "test", release: "test", capture_crashes: false],
        opts
      )
    )
  end

  @doc "Forgets the close, the warnings and the exposures, so the next test can turn it on again."
  def reset do
    :ets.delete(:fita_sh_state, :closed)
    :ets.match_delete(:fita_sh_state, {{:warned, :_}, :_})
    :ets.match_delete(:fita_sh_state, {{:exposure, :_, :_, :_}, :_})
    :ets.match_delete(:fita_sh_state, {{:cohort, :_}, :_, :_})
    :ets.delete_all_objects(:fita_sh_rules)
  end

  @doc "Asks for the flag rules again now, without waiting for the interval (1 s at least)."
  def refetch_rules, do: send(FitaSh.Rules, :fetch)

  @doc "The SDK warnings received so far."
  def warnings(wait \\ 50) do
    receive do
      {:fita_warning, message} -> [message | warnings(0)]
    after
      wait -> []
    end
  end

  @doc "The JSON items of a list body."
  def items(requests), do: Enum.flat_map(requests, &JSON.decode!(&1.body))

  @doc "The points of the `/v1/metrics` bodies, without OTLP's nesting."
  def points(requests) do
    for %{body: body} <- requests,
        groups = JSON.decode!(body)["resourceMetrics"],
        %{"resource" => resource, "scopeMetrics" => scopes} <- groups,
        %{"scope" => scope, "metrics" => metrics} <- scopes,
        metric <- metrics,
        kind <- ["gauge", "sum", "histogram"],
        series = metric[kind],
        data <- series["dataPoints"] do
      %{
        name: metric["name"],
        unit: metric["unit"] || "",
        kind: kind,
        labels: attributes(data["attributes"]),
        resource: attributes(resource["attributes"]),
        scope: scope,
        series: series,
        data: data
      }
    end
  end

  defp attributes(list), do: Map.new(list, &{&1["key"], &1["value"]["stringValue"]})

  @doc "The event of a Sentry envelope."
  def envelope_event(%{body: body}) do
    [_header, item, event, ""] = String.split(body, "\n")
    %{"length" => length} = JSON.decode!(item)
    assert byte_size(event) == length
    JSON.decode!(event)
  end

  defmodule Warnings do
    @moduledoc false
    def log(%{meta: %{domain: [:fita_sh | _]}, msg: msg}, %{config: %{pid: pid}}) do
      text =
        case msg do
          {:string, s} -> IO.chardata_to_string(s)
          {format, args} -> format |> :io_lib.format(args) |> IO.chardata_to_string()
        end

      send(pid, {:fita_warning, text})
    end

    def log(_event, _config), do: :ok
  end
end
