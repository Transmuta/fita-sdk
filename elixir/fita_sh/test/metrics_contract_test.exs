defmodule FitaSh.MetricsContractTest do
  @moduledoc """
  The metrics contract (`contract/metrics.json`), the file and not a copy, case by case, in the aggregator that
  `FitaSh.metric/4` and the automatic metrics use.
  """
  use ExUnit.Case, async: true

  alias FitaSh.{Metrics, Redact, Requests}

  @contract Path.expand("../../../contract/metrics.json", __DIR__)
            |> File.read!()
            |> JSON.decode!()

  test "the interval, the limits and the buckets are the contract's" do
    assert Metrics.interval() == @contract["interval_seconds"] * 1000
    limits = @contract["limits"]

    assert Metrics.limits() == %{
             names: limits["names"],
             series_per_metric: limits["series_per_metric"],
             series: limits["series"],
             forget: limits["forget_hours"] * 3_600_000,
             labels: limits["labels"],
             name_length: limits["name_length"],
             label_name_length: limits["label_name_length"],
             label_value_length: limits["label_value_length"]
           }

    for {unit, bounds} <- @contract["bounds"] do
      assert Metrics.bounds(if(unit == "default", do: "ms", else: unit)) == bounds
    end
  end

  for {c, i} <- Enum.with_index(@contract["mode"]) do
    @case c
    test "what turns on #{i}: #{JSON.encode!(c)}" do
      # in Elixir, the option is usually an atom
      for option <- Enum.uniq([@case["option"], atom(@case["option"])]) do
        {mode, notes} = Metrics.mode(option, @case["env"], @case["public_key"] == true)
        assert Atom.to_string(mode) == @case["expected"]
        assert notes != [] == (@case["env"] == "talvez")
      end
    end
  end

  for c <- @contract["aggregate"] do
    @case c
    test c["name"] do
      limits =
        Map.new(@case["limits"] || %{}, fn {name, n} -> {String.to_existing_atom(name), n} end)

      m = Metrics.new(Redact.policy(), limits)

      sent =
        Enum.flat_map(@case["calls"], fn
          %{"send" => true} ->
            [shape(Metrics.drain(m))]

          call ->
            opts = [type: call["type"], unit: call["unit"]]
            Metrics.record(m, call["name"], call["value"], call["labels"] || %{}, opts)
            []
        end)

      expected = @case["expected"]
      sent = if length(sent) < length(expected), do: sent ++ [shape(Metrics.drain(m))], else: sent
      assert sent == Enum.map(expected, &Enum.sort/1)
    end
  end

  for c <- @contract["requests"] do
    @case c
    test "the request: #{c["name"]}" do
      r = @case["request"]
      assert Map.new(Requests.labels(r["method"], r["route"], r["status"])) == @case["expected"]
    end
  end

  # the point in the contract's format, with the empty buckets left out
  defp shape(points) do
    points
    |> Enum.map(fn p ->
      base = %{
        "name" => p.name,
        "type" => Atom.to_string(p.kind),
        "unit" => p.unit,
        "labels" => Map.new(p.labels)
      }

      if p.kind == :histogram do
        assert p.bounds == (@contract["bounds"][p.unit] || @contract["bounds"]["default"])
        assert length(p.counts) == length(p.bounds) + 1

        buckets =
          for {n, i} <- Enum.with_index(p.counts), n > 0, into: %{}, do: {Integer.to_string(i), n}

        Map.merge(base, %{"count" => p.count, "sum" => p.value, "buckets" => buckets})
      else
        Map.put(base, "value", p.value)
      end
    end)
    |> Enum.sort()
  end

  defp atom(option) when is_binary(option), do: String.to_atom(option)
  defp atom(option), do: option
end
