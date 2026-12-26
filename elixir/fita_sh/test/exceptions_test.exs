defmodule FitaSh.ExceptionsTest do
  @moduledoc "The message of an exception doesn't carry the app's data: the term, the row, the query."
  use ExUnit.Case, async: true

  alias FitaSh.{Errors, Redact}
  alias FitaSh.Redact.Exceptions

  defmodule User do
    defstruct [:id, :email, :address]
  end

  @policy Redact.policy()
  @ana "ana@example.com"

  defp message(exception), do: Redact.exception_message(exception, @policy)

  defp raised(fun) do
    fun.()
  rescue
    error -> Exception.blame(:error, error, __STACKTRACE__) |> elem(0)
  end

  # hides the type from the compiler
  defp any(term), do: Process.get(:"$none", term)

  describe "the term the exception quotes" do
    test "keeps its shape and loses its values" do
      user = any(%User{id: 7, email: @ana, address: %{street: "Rua X", tags: ["a", "b"]}})

      errors = [
        fn -> :ok = user end,
        fn -> case(user, do: (:ok -> 1)) end,
        fn -> with(1 <- user, 2 <- user, do: 1, else: (:ok -> 1)) end,
        fn -> user.phone end,
        fn -> Map.fetch!(%{email: @ana}, :phone) end,
        fn -> if(user, do: any(@ana) and true) end,
        fn -> Map.put(any(@ana), :a, 1) end,
        fn -> Enum.count(any(@ana)) end,
        fn -> any(@ana).(1) end,
        fn -> any(fn -> 1 end).(@ana) end,
        fn -> String.upcase(any({:mail, @ana})) end,
        fn -> struct!(User, any(@ana)) end,
        fn -> raise ErlangError, original: {:bad, %{email: @ana}} end
      ]

      for fun <- errors do
        error = raised(fun)
        text = message(error)
        refute text =~ @ana, text
        refute text =~ "Rua X", text
        assert text != ""
      end

      text = message(%MatchError{term: {:ok, user}})
      assert text =~ "ExceptionsTest.User{"
      assert text =~ ~s(email: "…")
      assert text =~ "street:"
      refute text =~ "7"
    end

    test "what says what went wrong stays" do
      assert message(%MatchError{term: {:error, "timeout after 5 s"}}) =~ "timeout after 5 s"
      assert message(%MatchError{term: {:error, :nxdomain}}) =~ ":nxdomain"
      assert message(%CaseClauseError{term: :other}) =~ ":other"
      assert message(%ErlangError{original: {:balance, 0}}) =~ "{:balance, 0}"

      call = {:noproc, {GenServer, :call, [:shop, {:charge, "4111"}, 5000]}}
      text = message(%ErlangError{original: call})
      assert text =~ ":noproc" and text =~ "GenServer, :call"
      refute text =~ "4111"
    end

    test "strange terms: an improper list, a charlist, a date, an exception inside, depth" do
      deep = Enum.reduce(1..100, @ana, fn _n, term -> %{n: term} end)

      for term <- [
            [1 | @ana],
            ~c"ana@example.com",
            {:ok, ~D[1990-01-02]},
            [%RuntimeError{message: @ana}],
            deep,
            MapSet.new([@ana]),
            %{@ana => 1},
            {:ok, [{"a", @ana}]}
          ] do
        text = message(%MatchError{term: term})
        assert is_binary(text)
        # the names of a map stay
        if term != %{@ana => 1}, do: refute(text =~ @ana, text)
        refute text =~ "1990"
      end
    end
  end

  describe "the database" do
    @detail "Key (email)=(ana@example.com) already exists."
    @unique "duplicate key value violates unique constraint \"users_email_key\""

    test "the row a library quotes as text is left out, and the rest stays" do
      cases = [
        {"ERROR 23505 (unique_violation) #{@unique}\n\n    table: users\n\n#{@detail}\nafter",
         "Key (email)=([redacted]\nafter"},
        {"Key (a, b)=(1, x\ny) is not present in table \"t\".", "Key (a, b)=([redacted]"},
        {"no\nFailing row contains (7, ana@example.com, null).\n\nend",
         "no\nFailing row contains ([redacted]\n\nend"},
        {"(1062) Duplicate entry 'ana@example.com' for key 'users.email'",
         "(1062) Duplicate entry '[redacted]' for key 'users.email'"},
        {"x\n\n    query: INSERT INTO t VALUES ('ana@example.com')\n\nhint",
         "x\n\n    query: [redacted]\n\nhint"},
        {~S|%{code: :unique_violation, detail: "Key (email)=(ana\"@example.com) already", table: "users"}|,
         ~s|%{code: :unique_violation, detail: "[redacted]", table: "users"}|},
        {~s|(invalid_text_representation) invalid input syntax for type integer: "ana's "x""\n\n    query: SELECT 'ana'|,
         ~s|for type integer: "[redacted]\n\n    query: [redacted]|},
        {~S|%{message: "invalid input syntax for type uuid: \"ana\"", position: "8"}|,
         ~S|uuid: \"[redacted]", position: "8"}|},
        {~s|invalid input value for enum status: "ana"|, ~s|enum status: "[redacted]|},
        {~s|date/time field value out of range: "ana 30/02"|, ~s|out of range: "[redacted]|},
        {~s|malformed array literal: "ana"|, ~s|literal: "[redacted]|},
        {~s|value "ana9" is out of range for type integer|, ~s|value "[redacted]" is out of range|},
        {~s|syntax error at or near "'ana'"|, ~s|at or near "[redacted]|},
        {~s|syntax error at or near "FROM"|, ~s|syntax error at or near "FROM"|},
        {"Incorrect integer value: 'ana' for column 'age' at row 1",
         "value: '[redacted]' for column 'age'"},
        {~s|Postgrex expected an integer in 1..2, got "ana". Please make sure the value|,
         "in 1..2, got [redacted]. Please make sure"},
        {~s|value `"ana"` for `User.age` in `insert` does not match type :integer|,
         "value `[redacted]` for `User.age`"},
        {~S|postgres: %{code: :x}, connection_id: 7, query: "SELECT 'ana'"}|,
         ~S|connection_id: 7, query: "[redacted]"}|},
        {"a value \"of 10\" for the lock", "a value \"of 10\" for the lock"},
        {"Incorrect value", "Incorrect value"},
        {"Key (lock) to the door", "Key (lock) to the door"},
        {"nothing here", "nothing here"}
      ]

      for {text, expected} <- cases do
        clean = Exceptions.without_row(text)
        assert clean =~ expected
        refute clean =~ "ana"
        assert Exceptions.without_row(clean) == clean
        assert message(%RuntimeError{message: text}) =~ expected
      end
    end

    test "Ecto's query goes until the stacktrace, or the end" do
      query = "but got 2 in query:\n\nfrom u in U,\n  where: u.email == ^\"ana\"\n"

      assert Exceptions.without_row(query <> "\n    (ecto 3.15.0) lib/x.ex") ==
               "but got 2 in query:\n[redacted]\n    (ecto 3.15.0) lib/x.ex"

      assert Redact.text(query) == "but got 2 in query:\n[redacted]"
      assert message(%RuntimeError{message: query}) == "but got 2"
    end

    test "the search for a row costs what the text costs" do
      for text <- [
            String.duplicate("Key (", 20_000),
            String.duplicate("detail: \"", 10_000),
            String.duplicate("Duplicate entry '", 6_000),
            String.duplicate("Key (a)=(", 10_000),
            String.duplicate("value \"", 4_000),
            String.duplicate("value `", 4_000),
            String.duplicate("Postgrex expected , got ", 4_000),
            String.duplicate("invalid input syntax for x: \"", 3_000),
            String.duplicate(" in query:\n", 8_000)
          ] do
        {us, _text} = :timer.tc(fn -> Exceptions.without_row(text) end)
        assert us < 200_000, "#{us} us"
      end
    end
  end

  test "a reason that is only `:error` isn't a code" do
    for {reason, code} <- [error: nil, queue_timeout: "queue_timeout"] do
      details = Errors.details(%File.Error{reason: reason, path: "/x", action: "read"})
      assert details["error.code"] == code
    end
  end

  test "a MySQL error gives its number and its name, and not the query" do
    error = %{
      __struct__: MyXQL.Error,
      __exception__: true,
      mysql: %{code: 1062, name: :ER_DUP_ENTRY},
      statement: "insert #{@ana}"
    }

    details = Errors.Details.own(error)
    assert details == %{"errno" => 1062, "code" => "ER_DUP_ENTRY"}
  end

  test "Plug's wrapper gives the error inside it, with its own stacktrace" do
    inside = %RuntimeError{message: "crashed"}
    stack = [{User, :new, 1, []}]
    wrapper = %{__struct__: Plug.Conn.WrapperError, reason: inside, stack: stack, kind: :error}
    assert Errors.unwrap(wrapper, []) == {inside, stack}
  end

  test "a term with a function or an improper list keeps only its shape" do
    for term <- [[@ana | @ana], {:ok, &String.length/1, @ana}, [{:a, @ana} | @ana]] do
      message = message(%MatchError{term: term})
      assert message =~ "no match of right hand side value"
      refute message =~ @ana
    end
  end

  test "the arguments the stacktrace brings never go: only how many" do
    stack = [{User, :new, [@ana, %{card: 1}], [file: ~c"lib/user.ex", line: 1]}]
    [%{"function" => function}] = Errors.frames(stack)
    assert function =~ "User.new/2"
    error = Exception.normalize(:error, :function_clause, stack)
    refute inspect(Errors.exception_values(error, stack)) =~ @ana
  end
end
