defmodule FitaSh.DriverTextTest do
  @moduledoc """
  The password of a connection address and the row a database quotes, by each way a text goes out: a log's message,
  a field, a field's name, an error's message and cause, and its breadcrumbs. The sentences are in `contract_test.exs`.
  """
  use FitaSh.Case, async: false

  require Logger

  @address "postgres://shop:password@db.example:5432/shop"
  @row "Key (email)=(ana@example.com) already exists."
  @text "failed at #{@address}: #{@row}"
  @clean "failed at postgres://shop:[redacted]@db.example:5432/shop: Key (email)=([redacted]) already exists."

  defmodule SaveError do
    defexception [:message, :cause]
  end

  # no option lets it through
  defp start_strict(fake), do: start(fake, redact: [patterns: false, allow: ["password"]])

  defp clean(body) do
    refute body =~ ":password@"
    refute body =~ "ana@example.com"
    body
  end

  test "a log: the message, a field, a list in it and the field's name", %{fake: fake} do
    start_strict(fake)
    FitaSh.info(@text, %{"note" => @text, "all" => [%{"deep" => @text}], @text => 1})
    Logger.warning(@text)
    assert FitaSh.flush(2000)

    [log, logger] = fake |> FakeFita.requests("/v1/logs") |> items()
    clean(JSON.encode!([log, logger]))
    assert %{"message" => @clean, "note" => @clean, "all" => [%{"deep" => @clean}]} = log
    assert is_map_key(log, @clean)
    assert logger["message"] == @clean
  end

  test "an error: its message, its cause, its fields and the steps before it", %{fake: fake} do
    start_strict(fake)

    FitaSh.with_fields(%{"note" => @text}, fn ->
      FitaSh.info(@text)
      FitaSh.capture_error(%SaveError{message: @text, cause: %RuntimeError{message: @text}})
    end)

    assert FitaSh.flush(2000)
    [event] = fake |> FakeFita.requests("/api/1/envelope/") |> Enum.map(&envelope_event/1)
    clean(JSON.encode!(event))
    assert [@clean, @clean] = Enum.map(event["exception"]["values"], & &1["value"])
    assert event["extra"]["note"] == @clean
  end

  test "an error in place of a log's fields", %{fake: fake} do
    start_strict(fake)
    FitaSh.error("not saved", %RuntimeError{message: @text})
    assert FitaSh.flush(2000)
    [log] = fake |> FakeFita.requests("/v1/logs") |> items()
    assert clean(JSON.encode!(log)) =~ @clean
  end

  @contract Path.expand("../../../contract/driver_text.json", __DIR__)

  test "a log as a step: hidden before it is joined in one line and cut", %{fake: fake} do
    %{"steps" => steps} = @contract |> File.read!() |> JSON.decode!()
    assert length(steps) >= 2
    start_strict(fake)

    for %{"name" => name, "input" => input, "expected" => expected} <- steps do
      FitaSh.with_fields(%{}, fn ->
        FitaSh.info(input)
        FitaSh.capture_error(%RuntimeError{message: name})
      end)

      assert FitaSh.flush(2000)
      event = fake |> FakeFita.requests("/api/1/envelope/") |> List.last() |> envelope_event()
      assert %{"breadcrumbs" => %{"values" => [%{"message" => ^expected}]}} = event, name
    end
  end

  test "what the contract's cases don't have" do
    hidden = "fail\nDETAIL:  [redacted]"

    cases = [
      # what may come after a line of Postgres
      {"fail\nDETAIL:  x\n[SQL: y]", hidden <> "\n[SQL: y]"},
      {"fail\nDETAIL:  x\nCaused by: y", hidden <> "\nCaused by: y"},
      {"fail\nDETAIL:  x\nPOSIÇÃO 12: y", hidden <> "\nPOSIÇÃO 12: y"},
      {"fail\nDETAIL:  x\nHINTS y\nabc", hidden},
      {"fail\nLINE x: y", "fail\nLINE x: y"},
      # a statement and its values
      {"delete from t where a = 'it\\'s' - failed",
       "delete from t where a = '[redacted]' - failed"},
      {"update t set a = 'x' - failed", "update t set a = '[redacted]' - failed"},
      {"select 'x - failed", "select '[redacted] - failed"},
      {"updated 'x' - failed", "updated 'x' - failed"},
      # sentences with no end, or with no value
      {"Chave (ação)=(ana) já existe", "Chave (ação)=([redacted]) já existe"},
      {"Failing row contains (7, ana", "Failing row contains ([redacted]"},
      {"invalid input syntax for x: ana", "invalid input syntax for x: ana"},
      {"syntax error at or near \"", "syntax error at or near \""},
      # an error written with `inspect`
      {~S|"syntax error at or near \"'ana'\"", 1|, ~S|"syntax error at or near \"[redacted]", 1|},
      {~S|"syntax error at or near \"FROM\"", 1|, ~S|"syntax error at or near \"[redacted]", 1|},
      {~S|column \"ana@x\" does not exist|, ~S|column \"[redacted]\" does not exist|},
      {~S|column \"e_mail does not exist|, ~S|column \"e_mail does not exist|},
      {"malformed record literal: \"(ana\"", "malformed record literal: \"[redacted]\""},
      # the line ends at a break written with `inspect`
      {~S|Chave (a)=(ana) existe\nb (c)|, ~S|Chave (a)=([redacted]) existe\nb (c)|},
      {~S|E("x\nparams: ana")|, ~S|E("x\nparams: [redacted]|},
      # a sentence over the end of another's start
      {"Truncated incorrect value: 'ana' for column 'x'",
       "Truncated incorrect value: '[redacted]' for column 'x'"},
      # a statement up to the last dash, and a backslash that escapes nothing
      {"SELECT 'ana' - 'b c' - 'x y'", "SELECT '[redacted]' - '[redacted]' - 'x y'"},
      {~S"select 'a\-b' - x", "select '[redacted]' - x"},
      {"select 'a'é' - x", "select '[redacted]' - x"},
      {~s|invalid URL escape "a", SQL: "b@c"|, ~s|invalid URL escape "[redacted]"|},
      # a sentence with no sign that a value starts
      {"it started at position 7 in SQL select ana", "it started at position 7 in SQL [redacted]"},
      {"update   set x = 'ana' - z", "update   set x = '[redacted]' - z"},
      {"[HY000] [SELECT 'ana']", "[HY000] [SELECT '[redacted]']"},
      # where a repeated statement ends
      {~S"[SQL: select 1]\n'x y'", ~S"[SQL: select [redacted]]\n'x y'"},
      # a text that was cut in the value: the bracket may be of it
      {"SQL [select 'ana]; b…", "SQL [select '[redacted]"},
      # how far the `set` is, and the spaces before a statement
      {":\nupdate #{String.duplicate("é", 300)} set x='ana'",
       ":\nupdate #{String.duplicate("é", 300)} set x='[redacted]'"},
      {":\nupdate #{String.duplicate("a", 301)} set x='ana'",
       ":\nupdate #{String.duplicate("a", 301)} set x='ana'"},
      {":\nupdate a\nb set x='ana'", ":\nupdate a\nb set x='ana'"},
      {":\n#{String.duplicate(" ", 20)}select 'ana'",
       ":\n#{String.duplicate(" ", 20)}select '[redacted]'"},
      {":\n#{String.duplicate(" ", 21)}select 'ana'",
       ":\n#{String.duplicate(" ", 21)}select 'ana'"},
      # each statement, with the kinds of table and what is not one
      {":\nmerge into [a b] as t using s on 7", ":\nmerge into [a b] as t using s on [redacted]"},
      {":\ncall do.it(7)", ":\ncall do.it([redacted])"},
      {":\ncall me 7", ":\ncall me 7"},
      {":\nwith recursive a (b, c) as not materialized (select 7)",
       ":\nwith recursive a (b, c) as not materialized (select [redacted])"},
      {":\nwith a (b as (select 7)", ":\nwith a (b as (select 7)"},
      {":\nwith 7 friends", ":\nwith 7 friends"},
      {":\ninsert high priority into \"a b\".c values (7)",
       ":\ninsert high priority into \"a b\".c values ([redacted])"},
      {":\ninsert one two three four into a values (7)",
       ":\ninsert one two three four into a values (7)"},
      {":\ninsert , into a values (7)", ":\ninsert , into a values (7)"},
      {":\nreplace into \"a values (7)", ":\nreplace into \"a values (7)"},
      {":\ndelete from 7", ":\ndelete from 7"},
      {":\ncreate role ana identified by 7", ":\ncreate role ana identified by [redacted]"},
      {":\nalter user ana\npassword 7", ":\nalter user ana\npassword 7"},
      {":\nupdate a set b 7", ":\nupdate a set b 7"},
      # what only starts like one, or has too many spaces in it
      {":\nupdated 7", ":\nupdated 7"},
      {":\nselected 7", ":\nselected 7"},
      {":\ninsert", ":\ninsert"},
      {":\nselect#{String.duplicate(" ", 21)}7, 8", ":\nselect#{String.duplicate(" ", 21)}7, 8"},
      {":\nselect (#{String.duplicate(" ", 21)}7)", ":\nselect (#{String.duplicate(" ", 21)}7)"},
      {":\ncall#{String.duplicate(" ", 21)}a(7)", ":\ncall#{String.duplicate(" ", 21)}a(7)"},
      {":\nselect a#{String.duplicate(" ", 21)}, 7", ":\nselect a#{String.duplicate(" ", 21)}, 7"},
      {":\nselect a from 7", ":\nselect a from 7"},
      {":\ninsert into #{String.duplicate("a", 301)} (7)",
       ":\ninsert into #{String.duplicate("a", 301)} (7)"},
      {":\nupdate a\\nset set b = 7", ":\nupdate a\\nset set b = [redacted]"},
      # before a dash
      {"merge into a using b on 7 - failed", "merge into a using b on [redacted] - failed"},
      {"alter user a password 'x' - failed", "alter user a password '[redacted]' - failed"},
      {"replace into a values (7) - failed", "replace into a values ([redacted]) - failed"},
      {"at\\nselect 7, 8 - failed", "at\\nselect [redacted], [redacted] - failed"},
      {"select 7, 8 - - failed", "select [redacted], [redacted] - - failed"},
      {"select 7 a - é near \"b\"", "select [redacted] a - é near \"b\""},
      # a sentence cut by a line written with `inspect`, or by the end of the text
      {~S|unknown operator: a\nb|, ~S|unknown operator: a\nb|},
      {"unknown operator: $x…", "unknown operator: $x…"},
      {"a (SQL: x (Connection: 7", "a (SQL: [redacted]"},
      {":\nselect 7, 8", ":\nselect [redacted], [redacted]"},
      {":\nselect a, 7", ":\nselect a, [redacted]"},
      {":\nselect 7, 12:34, :12, ?12, $123, 1e+12",
       ":\nselect [redacted], [redacted]:[redacted], :12, ?12, $123, [redacted]"},
      # a select with no table
      {":\nselect 7::int", ":\nselect [redacted]::int"},
      {":\nselect (select 7)", ":\nselect (select [redacted])"},
      {":\nselect (a 7)", ":\nselect (a 7)"},
      {":\nselect 7 as x", ":\nselect [redacted] as x"},
      {":\nselect a % 7", ":\nselect a % [redacted]"},
      {":\nselect a != 7", ":\nselect a != [redacted]"},
      {":\nselect \\\"a\\\", 7", ":\nselect \\\"a\\\", [redacted]"},
      {":\nselect ", ":\nselect "},
      {":\nselect ; 7", ":\nselect ; 7"},
      # the numbers, and what only looks like one
      {"[SQL: a.5b, .5, #7, #.5, 1e-5, 0x1e-5, a[1:3], a[b:3], :1, ?2, $3, $a, é7]",
       "[SQL: a.5b, [redacted], #[redacted], #[redacted], [redacted], [redacted]-[redacted], " <>
         "a[[redacted]:[redacted]], a[b:[redacted]], :1, ?2, $3, $a, é7]"},
      # a text of Postgres between `$`
      {"[SQL: $$ana$$, $é$b$é$, $a@$c$a@$ x]", "[SQL: [redacted], [redacted], [redacted]"},
      {"SQL [select $a$ana]; b", "SQL [select [redacted]]; b"},
      {"select $a$ana - failed", "select [redacted] - failed"},
      # the word a database says is wrong
      {"selct 'ana' - error near \"selct 'ana'\"",
       "selct '[redacted]' - error near \"selct 'ana'\""},
      {"xselct 'ana' - error near \"selct\"", "xselct 'ana' - error near \"selct\""},
      # names and what is not one, with no quotes around them
      {"no such column: ana@x", "no such column: [redacted]"},
      {"no such column: u.name)", "no such column: u.name)"},
      {"no such column: \"a", "no such column: \"a"},
      {"Unknown database 'a@b'", "Unknown database '[redacted]'"},
      {"unknown operator: $x\nb", "unknown operator: $x\nb"},
      {"Unknown expression 7€", "Unknown expression 7€"},
      # a password with spaces: on the same line, near, and with no quote before the `@`
      {"a://b:c d\ne@f", "a://b:c d\ne@f"},
      {"a://b:c 'd@e", "a://b:c 'd@e"},
      {"a://b:c #{String.duplicate("é", 98)}@e", "a://b:[redacted]@e"},
      {"a://b:c #{String.duplicate("é", 99)}@e", "a://b:c #{String.duplicate("é", 99)}@e"},
      # the columns of a key, far from its value and on another line
      {"Key (#{String.duplicate("a, ", 300)}b)=(ana) x",
       "Key (#{String.duplicate("a, ", 300)}b)=([redacted]) x"},
      {"Key (a\nb)=(ana) x", "Key (a\nb)=(ana) x"},
      {"Key (a)=(ana) already exists.\nf(x)=(2)", "Key (a)=([redacted]) already exists.\nf(x)=(2)"},
      # a statement with no end
      {"[SQL: select 'ana'", "[SQL: select '[redacted]'"},
      {"detail: \"ana\\", "detail: \"[redacted]"}
    ]

    for {text, expected} <- cases do
      assert FitaSh.Redact.text(text) == expected
      assert FitaSh.Redact.text(expected) == expected
    end

    # a statement that starts in the value of another isn't one
    assert FitaSh.Redact.text("[SQL: 'a]\n[SQL: b' 'c'") == "[SQL: '[redacted]' 'c'"
  end

  # the ones of JavaScript's `\\s`, which the contract is in, and what isn't one there
  @spaces ["\t", "\v", "\f", "\u00a0", "\u1680"] ++
            for(c <- 0x2000..0x200A, do: <<c::utf8>>) ++
            ["\u2028", "\u2029", "\u202f", "\u205f", "\u3000", "\ufeff"]
  @not_spaces ["\x1c", "\x1f", "\u0085", "\u200b", "\u2060"]

  test "a secret beside a space of any script" do
    for s <- @spaces do
      for {text, expected} <- [
            {"x#{s}token=abc#{s}def", "x#{s}token=[redacted]#{s}def"},
            {"{password: \"s#{s}3\"}", "{password: \"[redacted]\"}"},
            {"{password:#{s}s3}", "{password:[redacted]}"},
            {"x#{s}Bearer abcdef123456#{s}y", "x#{s}Bearer [redacted]#{s}y"},
            {"x Bearer#{s}abcdef123456", "x Bearer#{s}[redacted]"},
            {"token=abc#{s}Bearer#{s}abcdef123456 x", "token=[redacted]#{s}Bearer#{s}[redacted] x"},
            {"a://b:c@d#{s}e", "a://b:[redacted]@d#{s}e"},
            {"a://b:c#{s}d@e", "a://b:[redacted]@e"},
            {"no at or near \"ana x\"#{s}{\"token\":\"a\"}",
             "no at or near \"[redacted]\"#{s}{\"token\":\"[redacted]\"}"},
            {":\nupdate#{s}a#{s}set#{s}b#{s}= 7", ":\nupdate#{s}a#{s}set#{s}b#{s}= [redacted]"},
            {"[x] [select#{s}'a']", "[x] [select#{s}'[redacted]']"},
            {"<<\"senha\">> =>#{s}<<\"x\">>#{s}{token: \"abc\"}",
             "<<\"senha\">> =>#{s}<<\"[redacted]\">>#{s}{token: \"[redacted]\"}"}
          ] do
        assert FitaSh.Redact.text(text) == expected
      end
    end

    # what isn't a space there ends no value
    for c <- @not_spaces do
      assert FitaSh.Redact.text("token=abc#{c}def x") == "token=[redacted] x"
      assert FitaSh.Redact.text("token=[redacted]#{c}def x") == "token=[redacted] x"
    end

    assert FitaSh.Redact.text("x\u0085token=abc") == "x\u0085token=[redacted]"
  end
end
