defmodule FitaSh.DriverTextTest do
  @moduledoc """
  The password of a connection address and the row a database quotes, by each way a text goes out: a log's message,
  a field, a field's name, an error's message and cause, and its breadcrumbs. The sentences are in `contract_test.exs`.
  """
  use FitaSh.Case, async: false

  alias FitaSh.Redact.QueryLog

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
    assert length(steps) >= 3
    start_strict(fake)

    for %{"name" => name, "input" => input, "expected" => expected} <- steps do
      FitaSh.with_fields(%{}, fn ->
        FitaSh.info(input)
        FitaSh.capture_error(%RuntimeError{message: name})
      end)

      assert FitaSh.flush(2000)
      event = fake |> FakeFita.requests("/api/1/envelope/") |> List.last() |> envelope_event()
      # the text of the step, which the redaction before sending reads again
      sent = FitaSh.Redact.text(expected)
      assert %{"breadcrumbs" => %{"values" => [%{"message" => ^sent}]}} = event, name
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
      {":\nupdate a\nb set x='ana'", ":\nupdate a\nb set x='[redacted]'"},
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
      # the words between the first one and the table, and what is almost a whole statement
      {"update ignore set name = 'ana'", "update ignore set name = '[redacted]'"},
      {"update or ignore or people set name = 'ana'",
       "update or ignore or people set name = '[redacted]'"},
      {"update low_priority ignore only people set name = 'ana'",
       "update low_priority ignore only people set name = '[redacted]'"},
      {"update or abort the job 7", "update or abort the job 7"},
      {"update people p left outer join shops s using (id) set p.name = 'ana'",
       "update people p left outer join shops s using (id) set p.name = '[redacted]'"},
      {"update people p join shops s on s.id = p.id\nset p.name = 'ana'",
       "update people p join shops s on s.id = p.id\nset p.name = '[redacted]'"},
      {"update people join the list 7", "update people join the list 7"},
      {"delete quick quick quick from only where name = 'ana'",
       "delete quick quick quick from only where name = '[redacted]'"},
      {"delete ignore people where name = 'ana'", "delete ignore people where name = 'ana'"},
      {"delete low_priority from only people using x where a = 'ana'",
       "delete low_priority from only people using x where a = '[redacted]'"},
      {"replace delayed low_priority into people values ('ana')",
       "replace delayed low_priority into people values ('ana')"},
      {"replace delayed people ('ana')", "replace delayed people ('ana')"},
      {"insert into people as \"the_people\" (name) values ('ana')",
       "insert into people as \"the_people\" (name) values ('[redacted]')"},
      {"insert into people as select 'ana'", "insert into people as select 'ana'"},
      {"insert into people as the list 7", "insert into people as the list 7"},
      {"merge into people p using ( values ('ana')) s on 1 = 1",
       "merge into people p using ( values ('[redacted]')) s on [redacted] = [redacted]"},
      {"merge into people using (the list 7)", "merge into people using (the list 7)"},
      {"merge into people using shops for 'ana'", "merge into people using shops for 'ana'"},
      {"merge into people using shops s on 'ana'", "merge into people using shops s on 'ana'"},
      {"merge into people using shops s on\na = 'ana'",
       "merge into people using shops s on\na = 'ana'"},
      {"merge into people with 7", "merge into people with 7"},
      {"update ignore \\`people\\` set name = \"ana\"",
       "update ignore \\`people\\` set name = \"[redacted]\""},
      {"update `people` set name = \"ana\"", "update `people` set name = \"[redacted]\""},
      {"delete from only people - 'ana' - failed", "delete from only people - 'ana' - failed"},
      {"delete ignore from only people p where a = 'ana' - failed",
       "delete ignore from only people p where a = '[redacted]' - failed"},
      {"replace low_priority into people set a = 'ana' - failed",
       "replace low_priority into people set a = '[redacted]' - failed"},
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
       "selct '[redacted]' - error near \"[redacted]\""},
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

  # the texts below are the ones the libraries wrote (Ash 3.43, Ecto 3, exqlite), with other values
  test "the values in the errors of Ash, and the statement a driver keeps in its own" do
    stack = "\n  (ash 3.43.1) lib/ash.ex:2619: Ash.do_get/6"

    for {text, expected} <- [
          {"* record with id: 41771 not found" <> stack,
           "* record with [redacted] not found" <> stack},
          {"(Ash.Error.Query.NotFound) record with email: \"ana\" | id: 7 not found",
           "(Ash.Error.Query.NotFound) record with [redacted] not found"},
          {"* Invalid value provided for age: is invalid.\n\nValue: \"ana o'k\"\n\n* another" <>
             stack,
           "* Invalid value provided for age: is invalid.\n\nValue: [redacted]\n\n* another" <>
             stack},
          {"Invalid value provided for age: is invalid.\n\n%{a: \"ana\"}\n" <> stack,
           "Invalid value provided for age: is invalid.\n\n[redacted]\n" <> stack},
          {~S|* Invalid filter value `"ana"` supplied in `%{params: [{"ana", 1}]}`| <> stack,
           "* Invalid filter value `[redacted]` supplied in `[redacted]`" <> stack},
          {"Invalid filter value `\"ana\"`.", "Invalid filter value `[redacted]`."},
          {"Invalid value provided as a keyset for after: \"ana\"",
           "Invalid value provided as a keyset for after: [redacted]"},
          {"Failed to load Ash.Type.Integer value \"ana\": :error",
           "Failed to load Ash.Type.Integer value [redacted]"},
          {"Failed to dump Ash.Type.Integer value \"ana\": :error",
           "Failed to dump Ash.Type.Integer value [redacted]"},
          {"invalid primary key \"ana\" provided", "invalid primary key [redacted] provided"},
          {"Attempted to update stale record of App.User with filter: id == 41771",
           "Attempted to update stale record of App.User with filter: [redacted]"},
          {"%Ash.Error.Query.NotFound{primary_key: %{id: 41771}, resource: App.User, class: :invalid}",
           "%Ash.Error.Query.NotFound{primary_key: [redacted], resource: App.User, class: :invalid}"},
          {"%Ash.Error.Changes.InvalidAttribute{field: :age, message: \"is invalid\", value: \"ana\", has_value?: true}",
           "%Ash.Error.Changes.InvalidAttribute{field: :age, message: \"is invalid\", value: [redacted], has_value?: true}"},
          {"%Ash.Error.Changes.InvalidArgument{field: :age, message: \"no\", value: \"ana\", splode: Ash.Error}",
           "%Ash.Error.Changes.InvalidArgument{field: :age, message: \"no\", value: [redacted], splode: Ash.Error}"},
          {"%Ash.Error.Query.InvalidFilterValue{message: nil, value: \"ana\", context: 7, splode: Ash.Error}",
           "%Ash.Error.Query.InvalidFilterValue{message: nil, value: [redacted], splode: Ash.Error}"},
          {~S|%Exqlite.Error{message: "near \"a\": syntax error", statement: "selct 'ana', \"b\""}|,
           ~S|%Exqlite.Error{message: "near \"a\": syntax error", statement: "[redacted]"}|}
        ] do
      assert FitaSh.Redact.text(text) == expected
      assert FitaSh.Redact.text(expected) == expected
    end
  end

  test "the same words, written by an app, and an Ash error with no value stay" do
    for text <- [
          "the record with id 7 was not found",
          "record with id: 7 not found",
          "Failed to load config value from the file: 5",
          "Failed to load 3 values: retrying",
          "Invalid value provided for age: is invalid.\n\n  (ash 3.43.1) lib/ash.ex:3802: Ash.create/3",
          "* Invalid value provided for age: is invalid.\n\n* Invalid value provided for name: is short.",
          "[id: 7, statement: \"October\"]",
          "saved with filter: active",
          "User Load balancer (2ms)",
          "args=(1, 2)",
          "select a plan with 3 seats",
          "update: 5 orders in 12ms",
          "Query: 3 results",
          "do 5 more",
          "GET /orders/41 200 in 12ms",
          "[2026-12-28 10:00:00] opened the cart with 3 items",
          "(1.2ms) rendered 3 of 5 partials",
          "Oban job 41 of Orders.Sync finished in 12ms, params: 3",
          "Slow query took a while to find: 3 tries",
          "running with args: [a, 1] and params: [b]",
          "select a size, and add 2 to the cart",
          "update available: 1.4.2 -> 1.5.0",
          "delete the 3 files from the bucket when done",
          "%{sql: 3, params: [1, 2]}",
          "it does not appear to be an IPv4 or IPv6 address"
        ] do
      assert FitaSh.Redact.text(text) == text
    end
  end

  test "what comes first in the text is read first, and the queries of an ORM around it" do
    hidden = "[redacted]"

    for {text, expected} <- [
          # the query is the value that the sentence repeats, and the sentence, the one of the query
          {"invalid input syntax for type integer: \"Query: select 'ana\" x",
           "invalid input syntax for type integer: \"#{hidden}"},
          {"Query: select a from t where b = 'near \"x' and c = 7",
           "Query: select a from t where b = '#{hidden}"},
          {"failingDocumentId: 7, Query: select a from t where b = 'ana'",
           "failingDocumentId: #{hidden}, Query: select a from t where b = '#{hidden}'"},
          {"'ana' does not appear to be an IPv4 or IPv6 network\nQuery: select 'bia'",
           "'#{hidden}' does not appear to be an IPv4 or IPv6 network\nQuery: select '#{hidden}'"},
          {"bad SQL grammar [select 'ana']; Duplicate entry '7' for key 'a'\nQuery: select 'bia'",
           "bad SQL grammar [select '#{hidden}']; Duplicate entry '#{hidden}' for key 'a'\nQuery: select '#{hidden}'"},
          # Hibernate, new and old
          {"Slow query took 12 milliseconds [select a from t where b = 'ana']",
           "Slow query took 12 milliseconds [select a from t where b = '#{hidden}']"},
          {"SlowQuery: 12 milliseconds. SQL: 'select a from t where b = 7'",
           "SlowQuery: 12 milliseconds. SQL: 'select a from t where b = #{hidden}'"},
          # EF Core, which may hide them itself, and a value with its own end
          {"[Parameters=[@a='?' (DbType = Int32), b='?'], CommandType='Text'",
           "[Parameters=[#{hidden}], CommandType='Text'"},
          {"[Parameters=[@a='?' (Size = 4) (DbType = String), @b='?']",
           "[Parameters=[@a='?' (Size = 4) (DbType = String), @b='?']"},
          {"[Parameters=[@a='?' (DbType, @b='ana'", "[Parameters=[#{hidden}"},
          {"[Parameters=[@a='x], CommandType='y'], CommandType='Text'",
           "[Parameters=[#{hidden}], CommandType='Text'"},
          # a list with no quotes, after its name and a query with marks
          {"Query: select a from t where b = ? args: [ana, 41]",
           "Query: select a from t where b = ? args: [#{hidden}]"},
          {"Query: select a from t where b = :b bindArgs => [ana]",
           "Query: select a from t where b = :b bindArgs => [#{hidden}]"},
          {"Query: select a from t where b = %(b)s and c = @c params=[ana]",
           "Query: select a from t where b = %(b)s and c = @c params=[#{hidden}]"},
          {"Query: select xargs [ana] from t where b = c",
           "Query: select xargs [ana] from t where b = c"},
          # a table that is a list of rows
          {"select a from t x, (values ('ana', 7)) b",
           "select a from t x, (values ('#{hidden}', #{hidden})) b"},
          {"select a from t,b ( x", "select a from t,b ( x"},
          # an object: each query on its own, and the parameters alone are not one
          {"{\"sql\": \"select 'ana\", \"params\": [\"bia\"], \"n\": 'x'}",
           "{\"sql\": \"select '#{hidden}\", \"params\": [#{hidden}], \"n\": 'x'}"},
          {"{\"params\": [\"bia\"], \"n\": 1}", "{\"params\": [\"bia\"], \"n\": 1}"},
          # Oracle's code is in capital letters, and MySQL's texts are between double quotes
          {"mysql ORA-00933: select \"ana@x\" - failed",
           "mysql ORA-00933: select \"#{hidden}\" - failed"},
          {"mysql ora-00933 [SQL: select \"ana\"]", "mysql ora-00933 [SQL: select \"#{hidden}\"]"}
        ] do
      assert FitaSh.Redact.text(text) == expected
      assert FitaSh.Redact.text(expected) == expected
    end
  end

  # in a statement, a group of digits in the middle of a token is a number: hidden alone, the rest would go out
  test "a token in a statement" do
    jwt = "eyJhbGci-4932-OiJI.eyJzdWIi-4932-OiJ1.c2ln-4932-bmF0"

    for {secret, hidden} <- [
          {"Bearer 8Sabcd-4932-joRpTi", "Bearer [redacted]"},
          {jwt, "[redacted]"}
        ] do
      text = "select * from t where a = #{secret} and b = 1"
      expected = "select * from t where a = #{hidden} and b = [redacted]"

      for known <- [%{}, %{query: true}] do
        assert FitaSh.Redact.text(text, FitaSh.Redact.policy(), known) == expected
        # a breadcrumb's first step
        assert FitaSh.Redact.driver_text(text, FitaSh.Redact.policy(), known) == expected
      end

      assert FitaSh.Redact.exception_message(%RuntimeError{message: text}, FitaSh.Redact.policy()) ==
               expected

      log = %{"sql" => "select ?", "where" => "a = #{secret} and b = 1"}
      out = FitaSh.Redact.redact_item("log", log, FitaSh.Redact.policy())
      assert String.starts_with?(out["where"], "a = #{hidden} and")
    end

    assert FitaSh.Redact.text("updaet #{jwt} set a = 1", FitaSh.Redact.policy(), %{query: true}) ==
             "updaet [redacted] set a = [redacted]"
  end

  test "a secret by its name in a statement, and a long word after one" do
    for {text, expected} <- [
          {"select * from t where api_key=\"8S-4932-joRp\" and b = 1",
           "select * from t where api_key=\"[redacted]\" and b = [redacted]"},
          {"select * from t where password={8S-4932-joRp} and b = 1",
           "select * from t where password=[redacted] and b = [redacted]"},
          {"select * from t where token=1.5 and secret = 7 and b = 1",
           "select * from t where token=[redacted] and secret = [redacted] and b = [redacted]"},
          {"select * from t where token=ana7 and b = 1",
           "select * from t where token=[redacted] and b = [redacted]"},
          {"select * from t where token = coração-9 and b = 1",
           "select * from t where token = [redacted] and b = [redacted]"},
          {"select * from t where secret = /9 and b = 1",
           "select * from t where secret = [redacted] and b = [redacted]"},
          {"select * from t where token = abc and b = 1",
           "select * from t where token = abc and b = [redacted]"},
          {"select * from t where token = nextval7(1) and b = 1",
           "select * from t where token = nextval7([redacted]) and b = [redacted]"},
          {"select * from t where max_tokens = 9-1 and b = 1",
           "select * from t where max_tokens = [redacted] and b = [redacted]"},
          {"token: 8S-4932-joRpab7x and more", "token: [redacted] and more"},
          {"token: 8S-4932-joRpab7x(1)", "token: 8S-4932-joRpab7x(1)"},
          {"token: 1234567890123456", "token: 1234567890123456"},
          {"token := 8S-4932-joRpab7x", "token := 8S-4932-joRpab7x"},
          {"token => 8S-4932-joRpab7x", "token => 8S-4932-joRpab7x"},
          {"\"token\": 8S-4932-joRp", "\"token\": [redacted]"},
          {"secret:\n8S-4932-joRpab7x", "secret:\n8S-4932-joRpab7x"},
          {"Bearer \\e[32m8S-4932-joRp", "Bearer \\e[32m[redacted]"},
          {"\\e[0mBearer 8S-4932-joRp", "\\e[0mBearer [redacted]"},
          {"\e[xmBearer 8S-4932-joRp", "\e[xmBearer 8S-4932-joRp"},
          {"Bearer \e[1;2 8S-4932-joRp", "Bearer \e[1;2 8S-4932-joRp"}
        ] do
      assert FitaSh.Redact.text(text, FitaSh.Redact.policy()) == expected
    end

    text = "select * from t where api_key = 8S-4932-joRp and b = 1"
    expected = "select * from t where api_key = [redacted] and b = [redacted]"
    policy = FitaSh.Redact.policy()

    # a breadcrumb's first step, and an exception
    assert FitaSh.Redact.driver_text(text, policy) == expected
    assert FitaSh.Redact.exception_message(%RuntimeError{message: text}, policy) == expected

    # the app's own names, and what it lets through
    assert FitaSh.Redact.driver_text(
             "select a from t where pin = 8S-4932-joRp",
             FitaSh.Redact.policy(["pin"])
           ) ==
             "select a from t where pin = [redacted]"

    assert FitaSh.Redact.text(text, FitaSh.Redact.policy(allow: ["api_key"])) =~ "joRp"
  end

  test "each shape an ORM's log may have, and what only looks like one" do
    hidden = "[redacted]"
    uid = "0f8fad5b-d9cb-469f-a165-70867728950e"

    for {text, expected} <- [
          # what says that it is MySQL, and what does not
          {"ER_NO_SUCH_TABLE [SQL: select \"ana\"]",
           "ER_NO_SUCH_TABLE [SQL: select \"#{hidden}\"]"},
          {"ER_NO [SQL: select \"ana\"]", "ER_NO [SQL: select \"ana\"]"},
          {"SQLSTATE[x] [SQL: select \"ana\"]", "SQLSTATE[x] [SQL: select \"ana\"]"},
          {"error 10 [SQL: select \"ana\"]", "error 10 [SQL: select \"ana\"]"},
          # Sequelize, by its transaction, and with one of the words for a value
          {"Executing (#{uid}): select a from t where b = $1; null",
           "Executing (#{uid}): select a from t where b = $1; #{hidden}"},
          {"Executing (#{uid}): select a from t; nothing",
           "Executing (#{uid}): select a from t; nothing"},
          {"Executing (abc): select 7 things", "Executing (abc): select 7 things"},
          # Ecto's in a term written with `inspect`, and with nothing after it
          {~S|"QUERY OK db=1.5ms\nselect a from t where b = $1 [\"ana\"]"|,
           ~S|"QUERY OK db=1.5ms\nselect a from t where b = $1 [| <> hidden <> ~S|]"|},
          {"QUERY OK db=1.5ms", "QUERY OK db=1.5ms"},
          {"QUERY OK in 3 tries\nselect 5 of them", "QUERY OK in 3 tries\nselect 5 of them"},
          # SQLite's, with the statement in the next line
          {"no such table: a\\b\nselect 5 of them", "no such table: a\\b\nselect 5 of them"},
          {"no such table: a\\nselect 'ana'", "no such table: a\\nselect '#{hidden}'"},
          # knex's, as an object and as a JSON
          {"{ __knexQueryUid: 'aB-1', sql: `select 'ana'` }",
           "{ __knexQueryUid: 'aB-1', sql: `select '#{hidden}'` }"},
          {~S|{\"__knexQueryUid\":\"aB-1\",\"sql\":\"select 'ana'\"}|,
           ~S|{\"__knexQueryUid\":\"aB-1\",\"sql\":\"select '| <> hidden <> ~S|'\"}|},
          # Rails and Django, and a number that is no time
          {"(0.5ms)  select 'ana'", "(0.5ms)  select '#{hidden}'"},
          {"0.5ms)  5 left", "0.5ms)  5 left"},
          {"a.5ms)  5 left", "a.5ms)  5 left"},
          {"(0.001) select a from t; args=[7]; alias=a b",
           "(0.001) select a from t; args=[#{hidden}]; alias=a b"},
          # SQLAlchemy's, in a dialect that keeps nothing
          {"[dialect a+b does not support caching 0.1s] (7,)",
           "[dialect a+b does not support caching 0.1s] (#{hidden})"},
          {"[dialect a+b] (7,)", "[dialect a+b] (7,)"},
          {"[dialect ", "[dialect "},
          # how long it took is no value of it
          {"Query: select 7 from t where a = 5µs", "Query: select #{hidden} from t where a = 5µs"},
          {"Query: select 7 from t -- 1.5s", "Query: select #{hidden} from t -- 1.5s"},
          # the other operations and tables of a statement
          {"select a from t left outer join b on a = 7",
           "select a from t left outer join b on a = #{hidden}"},
          {"select a from t limit 7", "select a from t limit #{hidden}"},
          {"do json_x(7)", "do json_x(#{hidden})"},
          {"insert into t values (7): Error 1062: Duplicate",
           "insert into t values (#{hidden}): Error 1062: Duplicate"},
          {"insert into t values (7): ERROR 1062 (23000)",
           "insert into t values (#{hidden}): ERROR 1062 (23000)"},
          {"insert into t values (7): ERROR 10",
           "insert into t values (#{hidden}): ERROR #{hidden}"},
          # the number of a line of Postgres is hidden with the statement before it
          {"with x as (select 1) syntax error at end of input\nLINE 1: SELECT ana",
           "with x as (select #{hidden}) syntax error at end of input\nLINE #{hidden}: #{hidden}"},
          # a colour written out, one inside another
          {"\e[35mselect a from \e[1mt\e[0m where b = 'ana'\e[0m",
           "select a from t where b = '#{hidden}'"},
          # what a document has that did not pass, and an address
          {"failingDocumentId => 7, x", "failingDocumentId => #{hidden}, x"},
          {"failingDocumentId 7", "failingDocumentId 7"},
          {"x b'ana' does not appear to be an IPv4 or IPv6 network",
           "x b'#{hidden}' does not appear to be an IPv4 or IPv6 network"},
          {"it's 'ana' does not appear to be an IPv4 or IPv6 network",
           "it's '#{hidden}' does not appear to be an IPv4 or IPv6 network"},
          # an object: a number, and a quote with more backslashes inside a query of MySQL
          {"{\"sql\": \"select a from t where b = ?\", \"params\": -7.5, \"args\": 41}",
           "{\"sql\": \"select a from t where b = ?\", \"params\": #{hidden}, \"args\": #{hidden}}"},
          {~S|mysql {"sql":"select \"a\\\"na\" x"}|,
           ~S|mysql {"sql":"select \"| <> hidden <> ~S|\" x"}|}
        ] do
      assert FitaSh.Redact.text(text) == expected
      assert FitaSh.Redact.text(expected) == expected
    end

    assert QueryLog.logger?(Ecto.Adapters)
    # Laravel's fields, by their position, and what is no list of them
    waits = %{"message" => "select a from t where b = ?"}

    for {context, expected} <- [
          {%{0 => "ana", "1" => 7}, hidden},
          {%{"page" => "ana"}, %{"page" => "ana"}},
          {~D[2026-12-28], "2026-12-28"}
        ] do
      out =
        FitaSh.Redact.redact_item("log", Map.put(waits, "context", context), FitaSh.Redact.policy())

      assert out["context"] == expected
    end
  end

  test "the name of an ORM's logger never hides less" do
    known = %{query: true}

    for {text, expected} <- [
          {"[db] select * from t where a = 'ana'",
           "[[redacted]] select * from t where a = '[redacted]'"},
          {"[2026-12-28 10:00:00] insert into t (a) values ('ana')",
           "[[redacted]] insert into t (a) values ('[redacted]')"},
          {"[1] Query: select * from t where a in ('ana')",
           "[1] Query: select * from t where a in ('[redacted]')"},
          {"('ana', 41)", "([redacted])"},
          {"Row ('ana', 41)", "Row ([redacted])"}
        ] do
      assert FitaSh.Redact.text(text, FitaSh.Redact.policy(), known) == expected
    end

    # GORM's structured logger, which writes the values between double quotes
    trace = %{"duration" => "0.1ms", "rows" => 0, "sql" => "select * from p where a = \"ana\""}

    for logger <- ["gorm", "app", nil] do
      item = %{"message" => "SQL executed", "logger" => logger, "trace" => trace}
      out = FitaSh.Redact.redact_item("log", item, FitaSh.Redact.policy())
      assert out["trace"]["sql"] == "select * from p where a = \"[redacted]\""
    end
  end

  test "an ORM's logger in the fields, and the parameters beside a query", %{fake: fake} do
    start_strict(fake)

    FitaSh.with_fields(%{}, fn ->
      FitaSh.info("('ana@example.com', 41771)", %{logger: "sqlalchemy.engine.Engine"})

      FitaSh.info("saved", %{
        query: "select a from t where b = $1",
        params: ["ana@example.com"],
        cast_params: [41_771]
      })

      FitaSh.capture_error(%RuntimeError{message: "x"})
    end)

    assert FitaSh.flush(2000)
    body = JSON.encode!(fake |> FakeFita.requests("/v1/logs") |> items())
    refute body =~ "ana@example.com" or body =~ "41771"
    assert body =~ "select a from t where b = $1"
    event = fake |> FakeFita.requests("/api/1/envelope/") |> List.last() |> envelope_event()

    assert [%{"message" => "([redacted])"}, %{"message" => "saved"}] =
             event["breadcrumbs"]["values"]
  end

  test "an error of MySQL, by its struct, its code, its number or its frames: the double quotes are a text" do
    text = "failed: select x from t where a = \"ana\" - boom"
    clean = "failed: select x from t where a = \"[redacted]\" - boom"
    values = fn value -> %{"exception" => %{"values" => [value]}} end

    for item <- [
          %{"error" => %{type: "MyXQL.Error"}},
          %{"err" => %{"code" => "ER_DUP_ENTRY"}},
          %{"extra" => [code: :ER_DUP_ENTRY]},
          %{"error.errno" => 1062, "error.sqlState" => "23000"},
          %{"error" => %{"stack" => "at /app/node_modules/mysql2/lib/a.js:1"}},
          values.(%{"type" => "MyXQL.Error"}),
          values.(%{"stacktrace" => %{"frames" => [%{"filename" => "lib/myxql/protocol.ex"}]}})
        ] do
      out = FitaSh.Redact.redact_item("log", Map.put(item, "message", text), FitaSh.Redact.policy())
      assert out["message"] == clean
    end

    for item <- [
          %{"error" => %{"code" => "ERROR"}},
          %{"error" => [7 | 8]},
          %{"err" => %Date{year: 1, month: 1, day: 1}}
        ] do
      out = FitaSh.Redact.redact_item("log", Map.put(item, "message", text), FitaSh.Redact.policy())
      assert out["message"] == text
    end
  end

  # `spaces`, in contract/redact.json, and what isn't one there
  @spaces ["\t", "\v", "\f", "\u0085", "\u00a0", "\u1680"] ++
            for(c <- 0x2000..0x200A, do: <<c::utf8>>) ++
            ["\u2028", "\u2029", "\u202f", "\u205f", "\u3000", "\ufeff"]
  @not_spaces ["\x1c", "\x1f", "\u200b", "\u2060"]

  test "a secret beside a space of any script" do
    for s <- @spaces do
      # an unusual one is part of a parameter's value: nobody knows which side of it the secret is on
      after_value = if s == "\t", do: &(s <> &1), else: fn _rest -> "" end

      for {text, expected} <- [
            {"x#{s}token=abc#{s}def", "x#{s}token=[redacted]#{after_value.("def")}"},
            {"{password: \"s#{s}3\"}", "{password: \"[redacted]\"}"},
            {"{password:#{s}s3}", "{password:#{s}[redacted]}"},
            {"x#{s}Bearer abcdef123456#{s}y", "x#{s}Bearer [redacted]#{s}y"},
            {"x Bearer#{s}abcdef123456", "x Bearer#{s}[redacted]"},
            {"token=abc#{s}Bearer#{s}abcdef123456 x",
             "token=[redacted]#{after_value.("Bearer#{s}[redacted]")} x"},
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
  end
end
