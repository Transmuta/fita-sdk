defmodule FitaSh.RedactTest do
  @moduledoc """
  The redaction of what is Elixir's and the contract doesn't cover (`contract_test.exs`): structs, atoms, pairs,
  the spaces outside ASCII and the options.
  """
  use ExUnit.Case, async: true

  alias FitaSh.{BadTerms, Redact, Text}

  defmodule Order do
    defstruct [:id, :senha, :customer]
  end

  defp redact(value, option \\ nil), do: Redact.redact(value, Redact.policy(option))

  test "a struct becomes a redacted map; a date, its text; and an exception, the type and the message" do
    order = %Order{id: 7, senha: "s3cret", customer: ~D[2026-12-19]}
    assert redact(order) == %{"id" => 7, "senha" => "[redacted]", "customer" => "2026-12-19"}
    assert redact(URI.parse("http://a.b/?token=x&id=1")) == "http://a.b/?token=[redacted]&id=1"

    assert redact(%RuntimeError{message: "cpf 529.982.247-25"}) ==
             %{"type" => "RuntimeError", "message" => "cpf [redacted]"}

    # a malformed value hides only itself
    assert redact([%Date{year: 0, month: nil, day: nil, calendar: nil}, 1]) == ["[unreadable]", 1]
  end

  test "a Plug connection carries only which request it was" do
    conn = %{
      __struct__: Plug.Conn,
      method: "GET",
      request_path: "/orders/7",
      status: nil,
      req_headers: [{"x-internal", "value"}]
    }

    assert redact(conn) == %{"method" => "GET", "request_path" => "/orders/7", "status" => nil}
  end

  test "a list of pairs decides by the name, like a map, and a name that isn't a text is written" do
    assert redact([{"cookie", "a=1"}, {"x-id", "7"}]) == %{"cookie" => "[redacted]", "x-id" => "7"}
    assert redact(senha: 1, id: 2) == %{"senha" => "[redacted]", "id" => 2}
    assert redact(%{{:a, 1} => 1, nil => 2}) == %{"{:a, 1}" => 1, "nil" => 2}
    assert redact({:ok, :pix, nil}) == ["ok", "pix", nil]
    assert "#PID" <> _ = redact(self())
  end

  test "a text long in bytes, and short in characters, isn't cut" do
    text = String.duplicate("é", 20_000)
    assert Redact.text(text) == text
  end

  test "a space outside ASCII separates the parameter and ends its value" do
    for space <- ["\u00A0", "\u2003", "\u3000", "\uFEFF"] do
      assert Redact.text("a#{space}token=abc#{space}end") == "a#{space}token=[redacted]#{space}end"
      assert Redact.text("Bearer#{space}abc123def456") == "Bearer#{space}[redacted]"
    end

    # an accented letter isn't a space: the parameter's name doesn't start after it
    assert Redact.text("étoken=abc") == "étoken=abc"
  end

  test "the options with text names, those of another type and an expression that doesn't match" do
    assert redact(%{"x" => 1, "cpf" => 2}, %{"fields" => ["x"], "allow" => ["cpf"], "nothing" => 1}) ==
             %{"x" => "[redacted]", "cpf" => 2}

    assert redact(%{"x" => 1}, 7) == %{"x" => 1}

    assert redact(%{"CPF" => "52998224725"}, patterns: false, allow: ["cpf"])["CPF"] ==
             "52998224725"
  end

  test "a term that can't be read is told, and so is its error" do
    for bad <- BadTerms.all() do
      assert redact([bad, 1]) == ["[unreadable]", 1]
      assert is_binary(Text.describe(bad))
      assert is_binary(FitaSh.Guard.banner(:error, %BadTerms.BadError{code: 1}))
    end

    assert Redact.exception_message(%BadTerms.BadError{code: 7}, Redact.policy()) =~ "BadError"
  end
end
