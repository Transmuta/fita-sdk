defmodule FitaSh.Redact do
  @moduledoc """
  What doesn't leave the app (https://fita.sh/docs/sdk, "What never leaves the app"): every log, error,
  event and span goes through here before entering the queue. Two layers:

    * **credentials**: password, secret, token, API key, private key, credential, `authorization`, cookie and
      CSRF, anywhere in the field name, and in text the token after a `Bearer`, a JWT, the value of a parameter
      with a secret's name (`?token=…`) and the field with a hidden name of an object the app turned into text
      (`"login \#{inspect(body)}"`), the password in a connection address and the values of the row a database
      quotes in its error. The `Bearer`, the JWT and these last two have no option that releases them;
    * **personal data**: CPF, CNPJ, card and CVV, as a whole word of the field name and by the format in any
      text (a card that passes Luhn, a CPF and a CNPJ with the right check digits, not counting digits that are
      all the same). `patterns: false` turns off the search by format.

  What can't be a secret stays: `true`, `false` and a count of tokens (`prompt_tokens: 812`). And `allow` lets
  any exact name through, a credential's included, with a warning (`FitaSh.Redact.Names`).

  The field name also goes through the text redaction. The email stays, on purpose: many people need it in
  their own logs, and the Fita dashboard masks it (`redact: ["email"]` hides it).

  The name is compared without case and without `-` and `_` (`accessToken`, `X-Api-Key`, `user_password`).
  And the size is capped: text up to 32,768 characters, 10 levels, 200 fields per map (the first ones in
  name order) and 100 items per list. In a log, the 200 are the app's fields: the SDK's own are never cut.

  The result is always a term `JSON` knows how to write: a tuple, a pid, a function and a struct with no
  representation become text, and a byte that isn't UTF-8 becomes U+FFFD (`FitaSh.Text`).
  """

  alias FitaSh.{Errors, Text}

  alias FitaSh.Redact.{
    CommandLog,
    DriverText,
    Exceptions,
    Known,
    Names,
    QueryLog,
    Search,
    Secrets
  }

  @redacted "[redacted]"
  @max_string 32_768
  @max_plain 256
  @max_depth 10
  @max_keys 200
  @max_items 100
  # what MongoDB says of a document that does not pass the collection's validation: the value it had
  @considered ~w(failingDocumentId consideredValue consideredValues)

  defstruct added: [], expressions: [], allowed: MapSet.new(), patterns: true, released: []

  @type rule :: String.t() | Regex.t()
  @type option :: [rule()] | keyword() | map() | nil
  @type t :: %__MODULE__{
          added: [String.t()],
          expressions: [Regex.t()],
          allowed: MapSet.t(),
          patterns: boolean(),
          released: [String.t()]
        }

  @doc "The text that replaces what doesn't go out."
  def redacted, do: @redacted

  @doc """
  The redaction policy from the `redact` option: a list of extra fields (a text it contains, or a
  `Regex`), or `[fields: ..., allow: ..., patterns: ...]` (a keyword list or a map). `released` are the
  credentials' names in `allow`: the app chose to send them, and the SDK warns.
  """
  @spec policy(option()) :: t()
  def policy(option \\ nil) do
    o = options(option)
    extra = List.wrap(o[:fields])

    allow =
      for name when is_binary(name) <- List.wrap(o[:allow]), Names.normalize(name) != "", do: name

    %__MODULE__{
      added:
        for(rule when is_binary(rule) <- extra, name = Names.normalize(rule), name != "", do: name),
      expressions: for(%Regex{} = rule <- extra, do: rule),
      allowed: MapSet.new(allow, &Names.normalize/1),
      patterns: o[:patterns] != false,
      released: Enum.filter(allow, &(&1 |> Names.normalize() |> Names.credential?()))
    }
  end

  defp options(nil), do: %{}
  defp options(%{} = map), do: Map.new(map, fn {k, v} -> {to_atom(k), v} end)

  defp options(list) when is_list(list) do
    if list != [] and Keyword.keyword?(list), do: Map.new(list), else: %{fields: list}
  end

  defp options(_other), do: %{}

  defp to_atom(key) when is_atom(key), do: key
  defp to_atom("fields"), do: :fields
  defp to_atom("allow"), do: :allow
  defp to_atom("patterns"), do: :patterns
  defp to_atom(other), do: other

  @doc """
  Does the name of this field hide `value`? Without the value, or with a text, the name alone decides. What
  the app chose comes first: the name it lets through, and the one it hides whatever the value.
  """
  @spec secret_name?(t(), String.t(), term()) :: boolean()
  def secret_name?(%__MODULE__{} = policy, name, value \\ nil) do
    n = Names.normalize(name)

    case chosen(policy, name, n) do
      nil -> Names.built_in?(name, n) and not Names.harmless?(name, value, &Names.credential?/1)
      hidden? -> hidden?
    end
  end

  @doc "The same for a parameter in a text (`?code=…`) whose name is already known to be a secret's."
  @spec secret_param?(t(), String.t(), String.t()) :: boolean()
  def secret_param?(%__MODULE__{} = policy, name, value) do
    case chosen(policy, name, Names.normalize(name)) do
      # Ecto's time to read the rows, whose name has `code` in it
      nil ->
        not (Names.normalize(name) == "decode" and time?(value)) and
          not Names.harmless?(name, Names.bare(value), &Names.param?/1)

      hidden? ->
        hidden?
    end
  end

  # `1.5ms`
  defp time?(value) do
    with {_number, rest} <- Float.parse(value),
         <<c, _rest::binary>> when c in ?0..?9 <- value,
         do: rest in ~w(ms s us µs μs ns),
         else: (_none -> false)
  end

  defp chosen(policy, name, normalized) do
    cond do
      MapSet.member?(policy.allowed, normalized) -> false
      policy.added != [] and String.contains?(normalized, policy.added) -> true
      Enum.any?(policy.expressions, &safe_match?(&1, name)) -> true
      true -> nil
    end
  end

  defp safe_match?(regex, value) do
    Regex.match?(regex, value)
  rescue
    _ -> false
  end

  @doc """
  The text without what a driver writes (`FitaSh.Redact.DriverText`), without credentials
  (`FitaSh.Redact.Credentials`) and without the value of the hidden fields of an object
  (`FitaSh.Redact.Objects`), and without cards, CPF and CNPJ, when `patterns` is on (`FitaSh.Redact.Documents`).
  The order matters: a document replaced in the middle of a JWT would break it apart, and in `authorization:Bearer
  abc` the field only goes as far as the space.

  **The cost is linear in the size of the text.** The text comes from outside: the URL of a request
  reaches the log with whatever the caller wrote.

  **No regular expressions, on purpose.** This runs in the app's process, and on OTP 28 killing a
  process in the middle of an expression (the canceled request, the `Task` that ran out of time) takes
  down the whole VM. Each search walks the text only once, forward.

  `known` is what the item says of its texts (`FitaSh.Redact.Known`): that the logger is an ORM's, or that the database
  is MySQL.
  """
  @spec text(String.t(), t(), DriverText.known()) :: String.t()
  def text(value, policy \\ policy(), known \\ %{}) when is_binary(value) do
    if byte_size(value) <= @max_plain and plain?(value, known) and
         not Search.has?(value, :unplain),
       do: value,
       else: search(value, policy, known)
  end

  # Most texts (a field's name, a service, `order paid`) have nothing any of the searches starts from: no quote,
  # separator or bracket, fewer digits than a document. One walk instead of nine. The words that start one with none
  # of these are looked for apart (`:unplain`), and a number is a value where there is a query.
  defp plain?(text, known) do
    case plain_digits(text, 0) do
      nil -> false
      0 -> true
      _some -> not Map.get(known, :query, false) and not Search.has?(text, :query_clue)
    end
  end

  # how many digits there are, or `nil` when there is something else to look for
  defp plain_digits(<<c, rest::binary>>, digits)
       when c in ?a..?z or c in ?A..?Z or c in [?\s, ?_, ?-, ?., ?/],
       do: plain_digits(rest, digits)

  defp plain_digits(<<c, rest::binary>>, digits) when c in ?0..?9 and digits < 10,
    do: plain_digits(rest, digits + 1)

  defp plain_digits(<<>>, digits), do: digits
  defp plain_digits(_rest, _digits), do: nil

  defp search(value, policy, known),
    do: value |> driver_text(policy, known) |> Secrets.hide(policy)

  @doc """
  The first step of `text/3`: the text in the size it goes out with, without what a driver writes in it. A secret
  that has a number in it goes whole, because in a statement the number would go alone.
  """
  @spec driver_text(String.t(), t(), DriverText.known()) :: String.t()
  def driver_text(value, policy, known \\ %{}) do
    value |> Text.valid() |> truncate() |> Secrets.around(policy, &DriverText.hide(&1, known))
  end

  defp truncate(value) when byte_size(value) <= @max_string, do: value

  defp truncate(value) do
    if String.length(value) > @max_string,
      do: String.slice(value, 0, @max_string) <> "…",
      else: value
  end

  # The ids the SDK itself sets (the trace's and the error event's) go through untouched, if they have the
  # exact shape of an id: 32 or 16 lowercase hexadecimal letters. In any other shape (whatever the app or
  # before_send puts there), the redaction applies as always.
  @ids %{
    "log" => [{["trace_id"], 32}, {["span_id"], 16}],
    "error" => [
      {["event_id"], 32},
      {["contexts", "trace", "trace_id"], 32},
      {["contexts", "trace", "span_id"], 16}
    ]
  }

  @doc """
  The data of an item (`type`: `"log"`, `"error"`, `"event"`…, or the atom) redacted, with the SDK's ids
  untouched.
  """
  @spec redact_item(atom() | String.t(), term(), t()) :: term()
  def redact_item(type, data, %__MODULE__{} = policy) do
    known = Known.of(type, data)

    clean =
      if to_string(type) == "log", do: log(data, policy, known), else: walk(data, 0, policy, known)

    @ids
    |> Map.get(to_string(type), [])
    |> Enum.reduce(clean, fn {path, size}, acc ->
      with value when is_binary(value) <- dig(data, path),
           true <- id?(value, size),
           # the field limit may have left the id out
           true <- is_binary(dig(acc, path)) do
        put_in(acc, path, value)
      else
        _not_an_id -> acc
      end
    end)
  end

  # What the SDK itself puts in a log isn't the app's field: the field limit neither counts nor cuts it.
  @log_own ~w(dt level message service env release user_id trace_id span_id logger)

  defp log(%{} = data, policy, known) when not is_struct(data) do
    known = Known.inside(known, data)

    {own, app} =
      data
      |> Enum.map(fn {k, v} -> {key(k), v} end)
      |> Enum.split_with(fn {k, _v} -> k in @log_own or String.starts_with?(k, "flag.") end)

    known = Map.put(known, :listed, QueryLog.waits?(message(data)))
    Map.merge(entries(app, 0, policy, known), pairs(own, 0, policy, known))
  end

  defp log(data, policy, known), do: walk(data, 0, policy, known)

  # the parameters of the query in it are in the fields beside it
  defp message(fields),
    do: Enum.find_value(["message", :message, "msg", :msg], &Map.get(fields, &1))

  defp dig(value, []), do: value
  defp dig(%{} = map, [key | rest]), do: dig(Map.get(map, key), rest)
  defp dig(_value, _path), do: nil

  defp id?(value, size),
    do: byte_size(value) == size and for(<<c <- value>>, c not in ~c"0123456789abcdef", do: c) == []

  @doc """
  A copy of the value that can become JSON, already without what can't go out. Never raises: what can't be
  read becomes text.
  """
  @spec redact(term(), t()) :: term()
  def redact(value, %__MODULE__{} = policy), do: walk(value, 0, policy, %{})

  defp walk(nil, _depth, _policy, _known), do: nil
  defp walk(value, _depth, _policy, _known) when is_boolean(value) or is_number(value), do: value
  defp walk(value, _depth, policy, known) when is_binary(value), do: text(value, policy, known)

  defp walk(value, _depth, policy, known) when is_atom(value),
    do: text(Atom.to_string(value), policy, known)

  defp walk(value, depth, _policy, _known)
       when depth >= @max_depth and (is_map(value) or is_list(value) or is_tuple(value)),
       do: "[…]"

  defp walk(%module{} = struct, depth, policy, known) do
    struct_value(module, struct, depth, policy, known)
  catch
    # String.Chars is the app's: what it raises, throws or exits with hides this value, and only this one
    _kind, _reason -> Text.unreadable()
  end

  defp walk(%{} = map, depth, policy, known), do: entries(Map.to_list(map), depth, policy, known)

  defp walk(list, depth, policy, known) when is_list(list) do
    cond do
      list != [] and Keyword.keyword?(list) ->
        entries(list, depth, policy, known)

      # a list of named pairs (the HTTP headers): the name decides, as in a map
      list != [] and proper_list?(list) and Enum.all?(list, &named_pair?/1) ->
        entries(list, depth, policy, known)

      proper_list?(list) ->
        list |> Enum.take(@max_items) |> Enum.map(&walk(&1, depth + 1, policy, known))

      true ->
        list |> scrub(policy) |> Text.describe() |> text(policy, known)
    end
  end

  defp walk(value, depth, policy, known) when is_tuple(value),
    do: value |> Tuple.to_list() |> walk(depth, policy, known)

  defp walk(value, _depth, policy, known), do: text(Text.describe(value), policy, known)

  defp named_pair?({k, _v}) when is_binary(k), do: true
  defp named_pair?(_other), do: false

  defp proper_list?([]), do: true
  defp proper_list?([_ | rest]), do: proper_list?(rest)
  defp proper_list?(_improper), do: false

  defp struct_value(module, struct, depth, policy, known) do
    cond do
      module in [DateTime, NaiveDateTime, Date, Time] ->
        module.to_iso8601(struct)

      # A Plug connection in a field (the HTTP server puts its own in the log metadata) carries the
      # headers, the cookies and the body: only what says which request it was goes.
      module == Plug.Conn ->
        walk(
          %{
            "method" => Map.get(struct, :method),
            "request_path" => Map.get(struct, :request_path),
            "status" => Map.get(struct, :status)
          },
          depth,
          policy,
          known
        )

      is_exception(struct) ->
        struct |> Errors.fields(policy) |> walk(depth, policy, known)

      String.Chars.impl_for(struct) != nil ->
        text(to_string(struct), policy, known)

      true ->
        walk(Map.from_struct(struct), depth, policy, known)
    end
  end

  defp entries(pairs, depth, policy, known) do
    known = Known.inside(known, pairs)
    named = Enum.map(pairs, fn {k, v} -> {key(k), v} end)
    # before the limit, which may leave out what says it
    known = Map.put(known, :command, CommandLog.command(named))

    named
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(@max_keys)
    |> pairs(depth, policy, known)
  end

  defp pairs(pairs, depth, policy, known) do
    {listed?, known} = Map.pop(known, :listed, false)
    {command, known} = Map.pop(known, :command)

    beside = %{
      command: command,
      query?: Map.get(known, :query, false) or QueryLog.query?(pairs),
      listed?: listed? or (depth == 0 and QueryLog.waits?(message(Map.new(pairs)))),
      gorm?: QueryLog.gorm?(pairs)
    }

    Map.new(pairs, fn {k, v} ->
      # the field name is the app's text as much as the value; what decides whether it hides is the
      # original one
      {text(k, policy), pair_value(k, v, beside, {depth + 1, policy, known})}
    end)
  end

  # what a driver says in it is read first, as in any text
  defp piece(text, known),
    do: text |> DriverText.hide(Map.put(known, :query, false)) |> QueryLog.hide_piece()

  # beside a query, its parameters, and only its own fields are read as one: in an ORM's logger, the message too
  defp pair_value(k, v, beside, {depth, policy, known}) do
    cond do
      hidden?(k, v, beside, policy) ->
        @redacted

      document?(k, v, beside) ->
        v |> CommandLog.hide_field(beside.command) |> walk(depth, policy, known)

      beside.query? and k == "where" and is_binary(v) ->
        v
        |> Text.valid()
        |> Secrets.around(policy, &piece(&1, known))
        |> walk(depth, policy, known)

      beside.query? and QueryLog.field?(k) ->
        walk(v, depth, policy, Map.merge(known, %{query: true, gorm: beside.gorm?}))

      true ->
        walk(v, depth, policy, known)
    end
  end

  # the command MongoDB's driver logs, or what came back
  defp document?(_k, _v, %{command: nil}), do: false
  defp document?(_k, v, _beside) when v in [nil, true, false, []], do: false
  defp document?(k, _v, _beside), do: CommandLog.document_field?(k)

  defp hidden?(k, v, beside, policy),
    do: k in @considered or parameters?(k, v, beside) or secret_name?(policy, k, v)

  defp parameters?(_k, v, _beside) when v in [nil, true, false, []], do: false

  defp parameters?(k, v, beside) do
    ((beside.query? or beside.listed?) and QueryLog.bind?(k)) or
      (beside.listed? and QueryLog.listed?(k, v))
  end

  @doc """
  The message of an exception without the app's data (`FitaSh.Redact.Exceptions`). The function that builds it
  is the app's: if it breaks, the written exception is used.
  """
  @spec exception_message(Exception.t(), t()) :: String.t()
  def exception_message(exception, %__MODULE__{} = policy),
    do: Exceptions.message(exception, policy)

  @doc """
  The same term, with the same shape (map, struct, keyword list, tuple), and the value of every field
  with a sensitive name replaced by `[redacted]`; the arguments of a function (`FunctionClauseError`,
  the stacktrace frame with their list) keep only the arity. What goes past the level limit becomes
  `[…]`.

  It is for the text built from a term (`:logger`'s report, the last message and the state of a
  `GenServer` that went down, the message of a `MatchError`): built after this replacement, the text
  doesn't carry the value of the hidden field. The search for CPF, CNPJ and cards runs later, on the
  finished text.
  """
  @spec scrub(term(), t()) :: term()
  def scrub(term, %__MODULE__{} = policy), do: scrub(term, policy, 0)

  # deeper than `redact/2` goes, because the text of a crash wraps the app's term
  defp scrub(term, _policy, depth)
       when depth > @max_depth + 2 and (is_map(term) or is_list(term) or is_tuple(term)),
       do: "[…]"

  # The arguments of a function are variable values: FunctionClauseError and the stacktrace frame with the
  # list of arguments keep only the arity.
  defp scrub(%FunctionClauseError{} = error, _policy, _depth),
    do: %{error | args: nil, clauses: nil}

  defp scrub({module, function, args, location}, _policy, _depth)
       when is_atom(module) and is_atom(function) and is_list(args) and is_list(location),
       do: {module, function, length(args), location}

  defp scrub(%{__struct__: _} = struct, policy, depth) do
    Enum.reduce(Map.keys(struct) -- [:__struct__], struct, fn key, acc ->
      Map.put(acc, key, pair(key, Map.fetch!(struct, key), policy, depth))
    end)
  end

  defp scrub(%{} = map, policy, depth),
    do: Map.new(map, fn {k, v} -> {k, pair(k, v, policy, depth)} end)

  defp scrub(list, policy, depth) when is_list(list), do: items(list, policy, depth)

  defp scrub({k, v}, policy, depth) when is_atom(k) and not is_nil(k) and not is_boolean(k),
    do: {k, pair(k, v, policy, depth)}

  defp scrub(tuple, policy, depth) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&scrub(&1, policy, depth + 1)) |> List.to_tuple()

  defp scrub(term, _policy, _depth), do: term

  # the list may not end in []
  defp items([{k, v} | rest], policy, depth) when is_atom(k) or is_binary(k),
    do: [{k, pair(k, v, policy, depth)} | items(rest, policy, depth)]

  defp items([item | rest], policy, depth),
    do: [scrub(item, policy, depth + 1) | items(rest, policy, depth)]

  defp items([], _policy, _depth), do: []
  defp items(tail, policy, depth), do: scrub(tail, policy, depth + 1)

  defp pair(key, nil, _policy, _depth) when is_atom(key) or is_binary(key), do: nil

  defp pair(key, value, policy, depth) when is_atom(key) or is_binary(key) do
    name = if is_atom(key), do: Atom.to_string(key), else: key

    if secret_name?(policy, Text.valid(name), value),
      do: @redacted,
      else: scrub(value, policy, depth + 1)
  end

  defp pair(_key, value, policy, depth), do: scrub(value, policy, depth + 1)

  defp key(k) when is_binary(k), do: Text.valid(k)
  defp key(k) when is_atom(k), do: Atom.to_string(k)
  defp key(k), do: Text.describe(k, 20)
end
