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
  alias FitaSh.Redact.{Credentials, Documents, DriverText, Exceptions, Names, Objects, Search}

  @redacted "[redacted]"
  @max_string 32_768
  @max_plain 256
  @max_depth 10
  @max_keys 200
  @max_items 100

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
      nil -> not Names.harmless?(name, Names.bare(value), &Names.param?/1)
      hidden? -> hidden?
    end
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
  """
  @spec text(String.t(), t()) :: String.t()
  def text(value, policy \\ policy()) when is_binary(value),
    do:
      if(byte_size(value) <= @max_plain and plain?(value, 0) and not Search.has?(value, :unplain),
        do: value,
        else: search(value, policy)
      )

  # Most texts (a field's name, a service, `order paid`) have nothing any of the searches starts from: no quote,
  # separator or bracket, fewer digits than a document. One walk instead of nine. The words that start one with none
  # of these are looked for apart (`:unplain`).
  defp plain?(<<c, rest::binary>>, digits)
       when c in ?a..?z or c in ?A..?Z or c in [?\s, ?_, ?-, ?., ?/],
       do: plain?(rest, digits)

  defp plain?(<<c, rest::binary>>, digits) when c in ?0..?9 and digits < 10,
    do: plain?(rest, digits + 1)

  defp plain?(<<>>, _digits), do: true
  defp plain?(_rest, _digits), do: false

  defp search(value, policy) do
    out = driver_text(value)
    out = out |> Credentials.tokens() |> Objects.hide(policy) |> Credentials.spaced_tokens()
    out = if policy.patterns, do: Documents.hide(out), else: out
    Credentials.params(out, policy)
  end

  @doc "The first step of `text/2`: the text in the size it goes out with, without what a driver writes in it."
  @spec driver_text(String.t()) :: String.t()
  def driver_text(value), do: value |> Text.valid() |> truncate() |> DriverText.hide()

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
    clean = if to_string(type) == "log", do: log(data, policy), else: redact(data, policy)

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

  defp log(%{} = data, policy) when not is_struct(data) do
    {own, app} =
      data
      |> Enum.map(fn {k, v} -> {key(k), v} end)
      |> Enum.split_with(fn {k, _v} -> k in @log_own or String.starts_with?(k, "flag.") end)

    Map.merge(entries(app, 0, policy), pairs(own, 0, policy))
  end

  defp log(data, policy), do: redact(data, policy)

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
  def redact(value, %__MODULE__{} = policy), do: walk(value, 0, policy)

  defp walk(nil, _depth, _policy), do: nil
  defp walk(value, _depth, _policy) when is_boolean(value) or is_number(value), do: value
  defp walk(value, _depth, policy) when is_binary(value), do: text(value, policy)
  defp walk(value, _depth, policy) when is_atom(value), do: text(Atom.to_string(value), policy)

  defp walk(value, depth, _policy)
       when depth >= @max_depth and (is_map(value) or is_list(value) or is_tuple(value)),
       do: "[…]"

  defp walk(%module{} = struct, depth, policy) do
    struct_value(module, struct, depth, policy)
  catch
    # String.Chars is the app's: what it raises, throws or exits with hides this value, and only this one
    _kind, _reason -> Text.unreadable()
  end

  defp walk(%{} = map, depth, policy), do: entries(Map.to_list(map), depth, policy)

  defp walk(list, depth, policy) when is_list(list) do
    cond do
      list != [] and Keyword.keyword?(list) ->
        entries(list, depth, policy)

      # a list of named pairs (the HTTP headers): the name decides, as in a map
      list != [] and proper_list?(list) and Enum.all?(list, &named_pair?/1) ->
        entries(list, depth, policy)

      proper_list?(list) ->
        list |> Enum.take(@max_items) |> Enum.map(&walk(&1, depth + 1, policy))

      true ->
        list |> scrub(policy) |> Text.describe() |> text(policy)
    end
  end

  defp walk(value, depth, policy) when is_tuple(value),
    do: value |> Tuple.to_list() |> walk(depth, policy)

  defp walk(value, _depth, policy), do: text(Text.describe(value), policy)

  defp named_pair?({k, _v}) when is_binary(k), do: true
  defp named_pair?(_other), do: false

  defp proper_list?([]), do: true
  defp proper_list?([_ | rest]), do: proper_list?(rest)
  defp proper_list?(_improper), do: false

  defp struct_value(module, struct, depth, policy) do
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
          policy
        )

      is_exception(struct) ->
        struct |> Errors.fields(policy) |> walk(depth, policy)

      String.Chars.impl_for(struct) != nil ->
        text(to_string(struct), policy)

      true ->
        walk(Map.from_struct(struct), depth, policy)
    end
  end

  defp entries(pairs, depth, policy) do
    pairs
    |> Enum.map(fn {k, v} -> {key(k), v} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(@max_keys)
    |> pairs(depth, policy)
  end

  defp pairs(pairs, depth, policy) do
    Map.new(pairs, fn {k, v} ->
      # the field name is the app's text as much as the value; what decides whether it hides is the
      # original one
      {text(k, policy),
       if(secret_name?(policy, k, v), do: @redacted, else: walk(v, depth + 1, policy))}
    end)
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
