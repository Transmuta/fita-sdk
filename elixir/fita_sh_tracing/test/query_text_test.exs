defmodule FitaSh.Tracing.QueryTextTest do
  @moduledoc "The query of a database span goes out without its values (`queries_about`, in contract/driver_text.json)."
  use FitaSh.Case, async: false

  require OpenTelemetry.Tracer, as: Tracer

  alias FitaSh.Tracing.{Commands, QueryText}

  @contract Path.expand("../../../contract/driver_text.json", __DIR__)

  setup_all do
    {:ok, contract: @contract |> File.read!() |> JSON.decode!()}
  end

  test "the contract's queries; the second pass changes nothing", %{contract: contract} do
    assert length(contract["queries"]) >= 48

    for %{"name" => name, "input" => input, "expected" => expected} = item <- contract["queries"] do
      system = item["system"] || ""
      operation = item["operation"]
      assert QueryText.hide(input, system, operation) == expected, name
      assert QueryText.hide(expected, system, operation) == expected, "#{name}, again"
    end
  end

  test "the contract's span names", %{contract: contract} do
    assert length(contract["query_names"]) >= 4

    for %{"name" => name, "system" => system, "span" => span, "query" => query} = item <-
          contract["query_names"],
        {system_key, query_key} <- [
          {"db.system.name", "db.query.text"},
          {"db.system", "db.statement"}
        ] do
      {got, _attributes} = QueryText.hide_span(span, %{system_key => system, query_key => query})
      assert got == item["expected"], name
    end
  end

  test "the contract's whole spans; the second pass changes nothing", %{contract: contract} do
    assert length(contract["query_spans"]) >= 8

    for %{"name" => name, "span" => span, "expected" => expected} <- contract["query_spans"] do
      wanted = {expected["name"], expected["attributes"]}
      assert QueryText.hide_span(span["name"], span["attributes"]) == wanted, name

      assert QueryText.hide_span(expected["name"], expected["attributes"]) == wanted,
             "#{name}, again"
    end
  end

  test "the lists of commands are the contract's", %{contract: contract} do
    for {name, list} <- Commands.lists() do
      assert list != [] and Enum.sort(list) == Enum.sort(contract[name]), name
    end
  end

  test "the queries built to hang the search", %{contract: contract} do
    assert length(contract["query_cost"]) >= 6

    for %{"name" => name, "input" => input, "expected" => expected} = item <-
          contract["query_cost"] do
      {text, system} = {pieces(input), item["system"] || ""}
      assert QueryText.hide(text, system) == pieces(expected), name

      best =
        for(_ <- 1..3, do: elem(:timer.tc(fn -> QueryText.hide(text, system) end), 0))
        |> Enum.min()

      assert best < contract["cost_max_ms"] * 1000, "#{name}: #{best} us"
    end
  end

  defp pieces(pieces), do: Enum.map_join(pieces, fn [text, n] -> String.duplicate(text, n) end)

  test "what the contract's cases do not have" do
    for {system, input, expected} <- [
          {"postgresql", "select /* a /* b */", "select /*?*/"},
          {"oracle", "select q'[ana", "select ?"},
          {"oracle", "select q'", "select ?"},
          {"oracle", "select q'<ana>', nq'éa'é', x from t", "select ?, ?, x from t"},
          {"mysql", "select $$ from t", "select ?"},
          {"MySQL", "select \"ana\"", "select ?"},
          {"postgresql", "select 9, u.2fa, \"u\".2a, a[1].5", "select ?, u.2fa, \"u\".2a, a[?].5"},
          {"postgresql", "select E'\\' ana', x", "select ?, x"},
          {"mysql", "a --", "a -- ?"},
          {"", "select 'C:\\\\', 'D\\Ana', x", "select ?, ?, x"},
          {"", "select 'ana\\", "select ?"},
          {"mssql", "select 0x1e+7, 1e, 1e+", "select ?+?, ?, ?+"},
          {"mongodb", "{a: .5, b: -x, 'c' : 1}", "{a: \"?\", b: -x, 'c' : \"?\"}"},
          {"redis", "Auth shop:test", "Auth ?"},
          {"redis", "  GET\ta b:c", "GET ?"},
          {"redis", "GET #{String.duplicate("a", 41)}:b", "GET ?"},
          {"redis", "#{String.duplicate("a", 31)} b", "?"},
          {"redis", "", "?"},
          {"POSTGRESQL", "\"#{String.duplicate("a", 301)}\" \"\"", "? \"\""}
        ] do
      assert QueryText.hide(input, system) == expected, input
    end
  end

  test "a space in any script is one, as in JavaScript" do
    for space <- ["\u00a0", "\u1680", "\u2003", "\u2028", "\u202f", "\u3000", "\ufeff", "\v"] do
      for {system, input, expected} <- [
            {"redis", "#{space}GET#{space}a:b", "GET a:?"},
            {"redis", "ana#{space}maria", "?"},
            {"mongodb", "ana#{space}{a: 'b'}", "?#{space}{a: \"?\"}"},
            {"mongodb", "#{space}{#{space}\"find\"#{space}:#{space}\"users\"}",
             "#{space}{#{space}\"find\"#{space}:#{space}\"users\"}"},
            {"mysql", "a --#{space}ana", "a -- ?"}
          ] do
        assert QueryText.hide(input, system) == expected
      end
    end
  end

  test "a query longer than what goes out isn't read to its end, and none of its values goes" do
    text = "select #{String.duplicate("'ana', ", 200_000)} 1"
    hidden = QueryText.hide(text, "postgresql")
    assert byte_size(hidden) < 200_000
    refute hidden =~ "ana"
    assert QueryText.hide("select '#{String.duplicate("a", 200_000)}', x", "") == "select ?, x"
  end

  test "a span with no query stays as it is, and OpenTelemetry's atoms are texts" do
    attributes = %{"db.system" => :mysql, "db.statement" => 7}
    assert QueryText.hide_span("it's 7", attributes) == {"it's 7", attributes}

    assert {"SELECT", %{"db.statement" => "?"}} =
             QueryText.hide_span("SELECT", %{"db.system" => :mysql, "db.statement" => :"'ana'"})
  end

  test "whatever instrumentation made the span, its query and its name go out without the values",
       %{fake: fake} do
    start(fake)

    # a query with nothing behind it is routine, and isn't sent
    Tracer.with_span "outer" do
      for {system, query} <- [
            {:"db.system.name", :"db.query.text"},
            {"db.system", "db.statement"}
          ] do
        sql = "select 'ana@example.com' from users where id = 7"
        attributes = %{system => :postgresql, query => sql}

        Tracer.with_span("select 'ana@example.com'", %{kind: :client, attributes: attributes},
          do: :ok
        )
      end
    end

    assert FitaSh.flush(3000)
    body = fake |> FakeFita.requests("/v1/traces") |> Enum.map_join(& &1.body)
    refute body =~ "ana@"
    assert length(String.split(body, "select ? from users where id = ?")) == 3
    assert length(String.split(body, ~s("name":"select ?"))) == 3
  end
end
