defmodule FitaSh.Redact.CommandLog do
  @moduledoc """
  What MongoDB's own drivers log of each command, with their log at debug (`contract/command_log.json`): the whole of it
  in `command`, and what came back in `reply`, each a document in JSON. The command and the names of the fields stay, as
  in a span's query, and each value becomes `?`. The driver cuts a long one, and nothing there says where a value ends: a
  document that isn't whole goes whole.

  The names come from MongoDB's specification. An app also has a `command` of its own: what says that it is this log is
  `commandName` beside a `requestId` that is a number, which PHP writes as a text.

  Elixir's libraries write terms, and not JSON, and what they write goes whole: the parameters in the log of
  `mongodb_driver` (`CMD insert "people" [documents: …] db=0.4ms`), the event its handler logs
  (`%Mongo.Events.CommandStartedEvent{command: …}`), and the query in the log of Ecto's adapter
  (`QUERY OK db=1.2ms`, and in the next line `FIND query=[name: …]`).
  """

  alias FitaSh.Redact
  alias FitaSh.Redact.{Document, Edits, Objects, Search}

  # how many characters go out: what comes after that isn't read
  @max_out 32 * 1024
  # how many texts there may be one inside the other: a line of JSON in a field of another
  @levels 4
  # how long a name in the text, and what is around it, are at most, in bytes
  @near 1200

  @events "Mongo.Events."
  @command_events ~w(CommandStartedEvent CommandSucceededEvent CommandFailedEvent MoreToComeEvent RetryReadEvent
                     RetryWriteEvent)
  # where the query starts in the log of Ecto's adapter
  @adapter for break <- ["\n", "\\n"],
               start <-
                 ["COMMAND ["] ++
                   for(
                     verb <-
                       ~w(FIND INSERT UPDATE DELETE REPLACE GET_MORE KILL_CURSORS WIRE_VERSION),
                     name <- ~w(query document documents filter cursor_id cursor_ids),
                     do: "#{verb} #{name}="
                   ),
               do: break <> start

  defguardp is_digit(c) when c in ?0..?9
  defguardp is_letter(c) when c in ?a..?z or c in ?A..?Z

  # what is between a name and its value: `command: '{`, `command{`, and `\\\"command\\\":\\\"{`, some levels down
  defguardp is_between(c) when c in ~c" :=>\"'`\\]"

  @doc "What is looked for together (`FitaSh.Redact.Search`): what every one of these logs has one of."
  def clues, do: ["CMD ", "STARTED", "QUERY OK", "QUERY ERROR", @events | Search.casings("command")]

  @doc "The marks that are looked for together."
  def marks, do: [@adapter]

  # ----- the fields -----

  @doc "The command's name in the fields of this log, or `nil` when it is another one."
  @spec command([{String.t(), term()}]) :: String.t() | nil
  def command(pairs) do
    with name when is_binary(name) <- pairs |> field(["commandname", "command_name"]) |> written(),
         true <- pairs |> field(["requestid", "request_id"]) |> number?(),
         do: name,
         else: (_other -> nil)
  end

  # `command_name`: the event of Elixir's driver
  defp field(pairs, names) do
    Enum.find_value(pairs, fn {k, v} ->
      if byte_size(k) in 9..12 and String.downcase(k, :ascii) in names, do: v
    end)
  end

  defp written(value) when is_boolean(value) or value == nil, do: nil
  defp written(value) when is_atom(value), do: Atom.to_string(value)
  defp written(value), do: value

  defp number?(value) when is_integer(value), do: true
  defp number?(value) when is_float(value), do: value == trunc(value)
  defp number?(<<?-, c, rest::binary>>) when is_digit(c), do: digits?(rest)
  defp number?(<<c, rest::binary>>) when is_digit(c), do: digits?(rest)
  defp number?(_value), do: false

  defp digits?(rest), do: Document.digits(rest) == byte_size(rest)

  @doc "Is the field the one with a document? .NET writes it with a capital."
  @spec document_field?(String.t()) :: boolean()
  def document_field?(name) when byte_size(name) in [5, 7],
    do: String.downcase(name, :ascii) in ["command", "reply"]

  def document_field?(_name), do: false

  @doc "What goes out of that field. A document that isn't a text goes whole."
  @spec hide_field(term(), String.t()) :: String.t()
  def hide_field(value, command) when is_binary(value),
    do: (short?(value) && hide_document(value, command)) || Redact.redacted()

  def hide_field(_value, _command), do: Redact.redacted()

  # the document without its values, or `nil` when it isn't whole
  defp hide_document(text, command \\ nil) do
    if json?(text) do
      out = Document.hide(text, {:command, command})
      if short?(out), do: out
    end
  end

  defp short?(text) do
    byte_size(text) <= @max_out or
      (byte_size(text) <= 4 * @max_out and String.length(text) <= @max_out)
  end

  # Is all of it JSON? A number is not read: a very big one isn't an error.
  @decoders [
    integer: &Function.identity/1,
    float: &Function.identity/1,
    string: &Function.identity/1,
    object_push: &__MODULE__.nothing/3,
    array_push: &__MODULE__.nothing/2
  ]

  @doc false
  def nothing(_value, acc), do: acc
  @doc false
  def nothing(_key, _value, acc), do: acc

  defp json?(text) do
    case JSON.decode(text, [], @decoders) do
      {_value, _acc, rest} -> String.trim_leading(rest) == ""
      {:error, _reason} -> false
    end
  end

  # ----- the text -----

  @doc """
  What `others`, the rest of what is looked for in a text, leave of it without the values of the command in it. They are
  told whether there is one.
  """
  @spec around(String.t(), (String.t(), boolean() -> String.t())) :: String.t()
  def around(text, others) do
    if Search.has?(text, :command_log) do
      Edits.keep_both(text, &elixir_edits/1, fn text, elixir? ->
        Edits.keep_both(text, &edits/1, &others.(&1, elixir? or &2))
      end)
    else
      others.(text, false)
    end
  end

  # the documents of the command, without their values
  defp edits(text) do
    with {_at, _size} <- :binary.match(text, "{"),
         # the same places as in the text
         lower = String.downcase(text, :ascii),
         [_ | _] = leads <- leads(text, lower) do
      documents(text, lower, leads, 0, [])
    else
      _none -> []
    end
  end

  # what Elixir's libraries write, where one may be inside the other
  defp elixir_edits(text) do
    for {from, to} <- Edits.merge(driver(text) ++ events(text) ++ adapter(text, 0)),
        do: {from, to, Redact.redacted(), false}
  end

  # what comes right before a document in this text
  defp leads(text, lower) do
    field? =
      (String.contains?(lower, "commandname") and any?(lower, "requestid", &request?/2)) or
        any?(text, ["The request ID is ", "The requestID is "], &minus_digit?/2)

    [
      field: field?,
      dotnet: any?(text, ["Command started ", "Command succeeded "], &(command_of(&1, &2) != nil)),
      ruby: any?(text, "req:", &ruby?/2)
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Keyword.keys()
  end

  defp any?(text, words, is?, from \\ 0) do
    case Search.find(text, from, words) do
      nil -> false
      {at, size} -> is?.(text, at + size) or any?(text, words, is?, at + 1)
    end
  end

  # a number, and not an id that starts with one
  defp request?(text, at) do
    case between(text, at, 40) do
      ^at ->
        minus_digit?(text, at)

      at ->
        at = if Search.byte(text, at) == ?-, do: at + 1, else: at
        size = text |> from(at) |> Document.digits()
        next = Search.byte(text, at + size)
        size in 1..20 and not (next != nil and (word?(next) or next == ?-))
    end
  end

  defp minus_digit?(text, at) do
    case from(text, at) do
      <<?-, c, _rest::binary>> -> is_digit(c)
      <<c, _rest::binary>> -> is_digit(c)
      "" -> false
    end
  end

  defp word?(c), do: is_letter(c) or is_digit(c) or c == ?_

  # after what is between a name and its value
  defp between(_text, at, 0), do: at

  defp between(text, at, left) do
    case Search.byte(text, at) do
      c when is_between(c) -> between(text, at + 1, left - 1)
      _other -> at
    end
  end

  # .NET, the values alone: `… Command started insert shop {…`. After the command and the database.
  defp command_of(text, at), do: token(text, token(text, at))

  defp token(_text, nil), do: nil

  defp token(text, at) do
    size = text |> from(at) |> token_size(0)
    if size in 1..@near and Search.byte(text, at + size) == ?\s, do: at + size + 1
  end

  defp token_size(<<c, _rest::binary>>, n) when c == ?{ or n > @near, do: n

  defp token_size(<<_c, rest::binary>> = text, n),
    do: if(Search.space(text) > 0, do: n, else: token_size(rest, n + 1))

  defp token_size("", n), do: n

  # and how long it took, or not, and a quote
  defp dotnet(text, at) do
    with at when at != nil <- command_of(text, at) do
      Enum.find([quoted(text, at), quoted(text, took(text, at))], &opens?(text, &1))
    end
  end

  defp took(text, at) do
    size = text |> from(at) |> took_size(0)
    if size in 1..30 and Search.byte(text, at + size) == ?\s, do: at + size + 1
  end

  defp took_size(<<c, rest::binary>>, n) when is_digit(c) or c in ~c".,eE+-",
    do: took_size(rest, n + 1)

  defp took_size(_rest, n), do: n

  defp quoted(_text, nil), do: nil

  defp quoted(text, at) do
    at = backslashes(text, at, 20)
    if Search.byte(text, at) in ~c"\"'", do: at + 1, else: at
  end

  defp backslashes(text, at, left) do
    if left > 0 and Search.byte(text, at) == ?\\,
      do: backslashes(text, at + 1, left - 1),
      else: at
  end

  defp opens?(text, at), do: at != nil and Search.byte(text, at) == ?{

  # Ruby: `localhost:27017 req:7 conn:1:1 sconn:9 | shop.insert | STARTED | {"insert"=>…`
  defp ruby?(text, at) do
    before = Search.byte(text, at - 5)
    size = text |> from(at) |> Document.digits()

    with true <- before == nil or not word?(before),
         true <- size in 1..20 and Search.byte(text, at + size) == ?\s,
         bar when bar != nil <- bar(text, at + size + 1),
         bar when bar != nil <- bar(text, bar) do
      match?(<<" STARTED | ", _rest::binary>>, from(text, bar)) and
        Search.byte(text, bar - 2) == ?\s
    else
      _other -> false
    end
  end

  # after the `|` that is near, on the same line
  defp bar(text, at) do
    case Search.find(text, at, ["|", "\n"], @near) do
      {at, 1} -> if Search.byte(text, at) == ?|, do: at + 1
      nil -> nil
    end
  end

  # ----- the documents -----

  defp documents(text, lower, leads, from, edits) do
    case next_document(lower, leads, from) do
      nil ->
        Enum.reverse(edits)

      {lead, at} ->
        mark = mark(text, lead, at)
        to = document_end(text, at, mark)

        # where the values end, nobody knows
        case to && hide_escaped(binary_part(text, at, to - at), mark) do
          nil ->
            rest = {at - byte_size(mark), byte_size(text), Redact.redacted(), false}
            Enum.reverse([rest | edits])

          hidden ->
            documents(text, lower, leads, to, [{at, to, hidden, true} | edits])
        end
    end
  end

  # what says that it comes, and where it opens
  defp next_document(lower, leads, from) do
    with {at, size} <- Search.find(lower, from, ["command", "reply", " | started | "]) do
      case opens(lower, at + size, size, leads) do
        nil -> next_document(lower, leads, at + 1)
        open -> {at, open}
      end
    end
  end

  defp opens(lower, at, 13, leads), do: if(:ruby in leads and opens?(lower, at), do: at)

  defp opens(lower, at, size, leads) do
    open = between(lower, at, 40)

    cond do
      :field in leads and opens?(lower, open) -> open
      :dotnet in leads and size == 7 -> dotnet_after(lower, at)
      true -> nil
    end
  end

  defp dotnet_after(lower, at) do
    case from(lower, at) do
      <<" started ", _rest::binary>> -> dotnet(lower, at + 9)
      <<" succeeded ", _rest::binary>> -> dotnet(lower, at + 11)
      _other -> nil
    end
  end

  # the quote right before the document, with its backslashes
  defp mark(text, lead, at) do
    if Search.byte(text, at - 1) in ~c"\"'`",
      do: binary_part(text, slashes(text, lead, at - 1), at - slashes(text, lead, at - 1)),
      else: ""
  end

  defp slashes(text, lead, at) do
    if at > lead and Search.byte(text, at - 1) == ?\\, do: slashes(text, lead, at - 1), else: at
  end

  defp document_end(text, at, "") do
    if escaped?(binary_part(text, at, min(20, byte_size(text) - at))),
      do: Objects.end_of_group(text, at),
      else: json_end(from(text, at), 0, at)
  end

  defp document_end(text, at, mark) do
    with past when past != nil <- Objects.closing(text, at, mark), do: past - byte_size(mark)
  end

  # after the object of a JSON
  defp json_end(<<?{, rest::binary>>, depth, at), do: json_end(rest, depth + 1, at + 1)
  defp json_end(<<?}, _rest::binary>>, 1, at), do: at + 1
  defp json_end(<<?}, rest::binary>>, depth, at), do: json_end(rest, depth - 1, at + 1)
  defp json_end(<<?", rest::binary>>, depth, at), do: json_text(rest, depth, at + 1)
  defp json_end(<<_c, rest::binary>>, depth, at), do: json_end(rest, depth, at + 1)
  defp json_end("", _depth, _at), do: nil

  defp json_text(<<?\\, _c, rest::binary>>, depth, at), do: json_text(rest, depth, at + 2)
  defp json_text(<<?", rest::binary>>, depth, at), do: json_end(rest, depth, at + 1)
  defp json_text(<<_c, rest::binary>>, depth, at), do: json_text(rest, depth, at + 1)
  defp json_text("", _depth, _at), do: nil

  # `{\"insert\"…`: whatever is around the document, its own quotes have backslashes
  defp escaped?(<<?{, rest::binary>>),
    do: match?(<<?\\, _rest::binary>>, Document.skip_spaces(rest))

  defp escaped?(_text), do: false

  # the document as it is in a text inside another, with the backslashes of each: it goes out the same way
  defp hide_escaped(written, mark) do
    quote =
      cond do
        escaped?(written) -> ?"
        mark == "" -> nil
        true -> :binary.last(mark)
      end

    hide_escaped(written, quote, 0)
  end

  defp hide_escaped(text, quote, level) do
    hidden = hide_document(text)

    cond do
      hidden != nil ->
        hidden

      level == @levels or not String.contains?(text, "\\") ->
        nil

      true ->
        with hidden when hidden != nil <-
               text |> unescape(text, 0, 0, []) |> hide_escaped(quote, level + 1),
             do: escape(hidden, quote)
    end
  end

  defp escape(text, quote),
    do: for(<<c <- text>>, into: "", do: if(c in [?\\, quote], do: <<?\\, c>>, else: <<c>>))

  defp unescape(<<?\\, rest::binary>>, text, at, done, out) when rest != "" do
    {size, c} = unescaped(rest)
    next = at + 1 + size
    out = [out, binary_part(text, done, at - done), c]
    text |> from(next) |> unescape(text, next, next, out)
  end

  defp unescape(<<_c, rest::binary>>, text, at, done, out),
    do: unescape(rest, text, at + 1, done, out)

  defp unescape("", text, _at, done, out), do: IO.iodata_to_binary([out, from(text, done)])

  # how many bytes there are after the backslash, and what they say
  defp unescaped(<<?u, hex::binary-size(4), rest::binary>>) do
    case {code(hex), rest} do
      {nil, _rest} ->
        {1, "u"}

      # an emoji is written in two
      {high, <<?\\, ?u, low::binary-size(4), _rest::binary>>} when high in 0xD800..0xDBFF ->
        case code(low) do
          low when low in 0xDC00..0xDFFF ->
            {11, <<0x10000 + (high - 0xD800) * 0x400 + low - 0xDC00::utf8>>}

          _alone ->
            {5, "\uFFFD"}
        end

      {half, _rest} when half in 0xD800..0xDFFF ->
        {5, "\uFFFD"}

      {c, _rest} ->
        {5, <<c::utf8>>}
    end
  end

  defp unescaped(<<?x, hex::binary-size(2), _rest::binary>>) do
    case code(hex) do
      nil -> {1, "x"}
      c -> {3, <<c::utf8>>}
    end
  end

  defp unescaped(<<?n, _rest::binary>>), do: {1, "\n"}
  defp unescaped(<<?r, _rest::binary>>), do: {1, "\r"}
  defp unescaped(<<?t, _rest::binary>>), do: {1, "\t"}
  defp unescaped(<<?b, _rest::binary>>), do: {1, "\b"}
  defp unescaped(<<?f, _rest::binary>>), do: {1, "\f"}

  defp unescaped(text) do
    size = Document.character(text)
    {size, binary_part(text, 0, size)}
  end

  defp code(hex) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, bytes} -> :binary.decode_unsigned(bytes)
      :error -> nil
    end
  end

  # ----- Elixir's driver -----

  defp driver(text) do
    case elixir_start(text, 0) do
      nil ->
        []

      start ->
        text
        |> :binary.matches(" db=", scope: {start, byte_size(text) - start})
        |> Enum.reverse()
        |> Enum.find_value(byte_size(text), fn {at, size} -> if took?(text, at + size), do: at end)
        |> then(&[{start, &1}])
    end
  end

  # where the parameters open: `CMD insert "people" [documents: …`
  defp elixir_start(text, from) do
    with {at, size} <- Search.find(text, from, "CMD ") do
      case starts?(text, at) && parameters(text, at + size) do
        open when is_integer(open) -> open
        _other -> elixir_start(text, at + 1)
      end
    end
  end

  # the beginning, a space, a quote or a colour
  defp starts?(text, at) do
    c = Search.byte(text, at - 1)

    c == nil or c in ~c"\"'" or Search.space_before(text, at) > 0 or
      (c == ?m and colour?(text, at - 2, 0))
  end

  defp colour?(text, at, digits) do
    case Search.byte(text, at) do
      c when is_digit(c) and digits < 3 -> colour?(text, at - 1, digits + 1)
      ?[ -> digits > 0
      _other -> false
    end
  end

  defp parameters(text, at) do
    size = text |> from(at) |> letters(0)

    if size in 1..40 and Search.byte(text, at + size) == ?\s do
      name = binary_part(text, at, size)
      at = at + size + 1

      # `CMD explain "[find: \\"people\\", …]" […]`: the command in it, as a text or not
      open = quoted(text, at)

      if Search.byte(text, open) in ~c"[%" and Document.command?(name),
        do: open,
        else: opened(text, collection(text, at))
    end
  end

  defp opened(_text, nil), do: nil
  defp opened(text, at), do: if(match?(<<" [", _rest::binary>>, from(text, at)), do: at + 1)

  defp letters(<<c, rest::binary>>, n) when is_letter(c), do: letters(rest, n + 1)
  defp letters(_rest, n), do: n

  # `"people"`, `-`, or a cursor
  defp collection(text, at) do
    open = backslashes(text, at, 20)
    digits = text |> from(at) |> Document.digits()

    cond do
      Search.byte(text, open) == ?" ->
        case Search.find(text, open + 1, ["\"", "\n"], @near) do
          {to, 1} -> if Search.byte(text, to) == ?", do: to + 1
          nil -> nil
        end

      Search.byte(text, at) == ?- ->
        at + 1

      digits in 1..20 ->
        at + digits

      true ->
        Enum.find_value(["nil", "true"], fn word ->
          if String.starts_with?(from(text, at), word), do: at + byte_size(word)
        end)
    end
  end

  # The event has the command and what came back as they are. What comes after the last name of a command stays, unless
  # the fields are in the order of their names.
  defp events(text) do
    with {at, size} <- Search.find(text, 0, @events),
         event when event != nil <- event(text, at + size) do
      left = {event, byte_size(text) - event}

      tail =
        case :binary.matches(text, ", command_name: ", scope: left) do
          [] -> byte_size(text)
          names -> names |> List.last() |> elem(0)
        end

      to =
        if from(text, tail) |> String.contains?(["reply: ", "failure: "]),
          do: byte_size(text),
          else: tail

      [{event, to}]
    else
      nil -> []
    end
  end

  # after the bracket of the first event of a command
  defp event(text, at) do
    size = text |> from(at) |> letters(0)

    if Search.byte(text, at + size) == ?{ and
         binary_part(text, at, size) in @command_events do
      at + size + 1
    else
      with {next, size} <- Search.find(text, at, @events), do: event(text, next + size)
    end
  end

  # the name of the operation stays
  defp adapter(text, from) do
    case Search.find(text, from, @adapter) do
      nil ->
        []

      {at, size} ->
        start = max(at - @near, 0)

        if Search.find(text, start, ["QUERY OK", "QUERY ERROR"], at - start) do
          {verb, 1} = :binary.match(text, " ", scope: {at, size})
          [{verb + 1, byte_size(text)}]
        else
          adapter(text, at + size)
        end
    end
  end

  # `0.4ms`
  defp took?(text, at) do
    size = text |> from(at) |> took_size(0)
    c = Search.byte(text, at)
    c != nil and is_digit(c) and match?(<<"ms", _rest::binary>>, from(text, at + size))
  end

  defp from(text, at) when at < byte_size(text), do: binary_part(text, at, byte_size(text) - at)
  defp from(_text, _at), do: ""
end
