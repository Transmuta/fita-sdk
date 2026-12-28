defmodule FitaSh.Redact.Credentials do
  @moduledoc """
  The credential in the middle of a text: the token after a `Bearer` and a loose JWT (`tokens/1`), and
  the value of a parameter with a secret's name (`params/1`, the `?token=…`). The parameter comes last,
  because in `authorization=Bearer abc…` it only hides up to the space, and the token would be left
  behind.

  Each search walks the text only once, forward, without regular expressions (the reason is in
  `FitaSh.Redact.text/2`).
  """

  alias FitaSh.Redact
  alias FitaSh.Redact.{Names, Search}

  @doc "The text with the token of each `Bearer` and each JWT replaced by `[redacted]`."
  @spec tokens(String.t()) :: String.t()
  def tokens(text), do: text |> bearer(&spaces/1) |> jwt()

  @doc """
  The same for a `Bearer` with another space after it (a line break, `\\u00a0`), beyond the contract. It comes after the
  fields: the `]` of what is hidden here would end the value of one.
  """
  @spec spaced_tokens(String.t()) :: String.t()
  def spaced_tokens(text), do: bearer(text, &spaces(&1, 0))

  defp from(text, at), do: binary_part(text, at, byte_size(text) - at)

  # What comes after "Bearer " and looks like a token. Letters only, fewer than 20 and maybe a period at
  # the end, is a word ("Bearer authentication failed"), and stays.
  defp bearer(text, spaces) do
    spans = text |> Search.matches(:bearer) |> bearer_spans(text, spaces, 0, [])
    Search.hide(text, spans)
  end

  defp bearer_spans([], _text, _spaces, _past, spans), do: Enum.reverse(spans)

  defp bearer_spans([{at, size} | rest], text, count, past, spans) do
    with true <- at >= past and (at == 0 or not alnum?(:binary.at(text, at - 1))),
         spaces when spaces > 0 <- count.(from(text, at + size)),
         start = at + size + spaces,
         length when length >= 8 <- token(from(text, start), 0),
         false <- word?(binary_part(text, start, length), 0) do
      bearer_spans(rest, text, count, start + length, [{start, start + length} | spans])
    else
      _not_a_token -> bearer_spans(rest, text, count, past, spans)
    end
  end

  defp token(<<c, rest::binary>>, n)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in ~c"-_.~+/=",
       do: token(rest, n + 1)

  defp token(_rest, n), do: n

  defp word?(<<c, rest::binary>>, n) when c in ?a..?z or c in ?A..?Z, do: word?(rest, n + 1)
  defp word?(rest, n), do: rest in ["", "."] and n < 20

  # A loose JWT: eyJ….eyJ….…, with an empty signature or not.
  defp jwt(text) do
    spans = text |> Search.matches(:jwt) |> jwt_spans(text, 0, [])
    Search.hide(text, spans)
  end

  defp jwt_spans([], _text, _past, spans), do: Enum.reverse(spans)

  defp jwt_spans([{at, _size} | rest], text, past, spans) do
    with true <- at >= past and (at == 0 or not name?(:binary.at(text, at - 1))),
         header = name(from(text, at), 0),
         <<".", payload::binary>> <- from(text, at + header),
         <<"eyJ", _more::binary>> <- payload,
         length = name(payload, 0),
         <<".", signature::binary>> <- from(payload, length) do
      to = at + header + 1 + length + 1 + name(signature, 0)
      jwt_spans(rest, text, to, [{at, to} | spans])
    else
      _not_a_jwt -> jwt_spans(rest, text, past, spans)
    end
  end

  @doc """
  The text with the value of each parameter with a secret's name replaced by `[redacted]`.

  The parameter: at the start of the text or after ?, &, ; or a space, a name and the equals sign. The
  start matters: OpenTelemetry records the query without the ? (url.query = "token=…&id=7"). From each
  equals sign, the name is read backward, up to the separator; the value goes up to the &, the #, the
  quote or the space. What `FitaSh.Redact.Objects` has already redacted stays: the value in quotes, or
  the whole `[redacted]`. What can't be a secret stays too (`max_tokens=500`), and so does the name the policy
  allows.
  """
  @spec params(String.t(), Redact.t()) :: String.t()
  def params(text, policy) do
    spans = text |> Search.matches(:equal) |> param_spans(text, policy, 0, [])
    Search.hide(text, spans)
  end

  defp param_spans([], _text, _policy, _past, spans), do: Enum.reverse(spans)

  defp param_spans([{at, _size} | rest], text, policy, past, spans) do
    start = if at >= past, do: name_start(text, at), else: at

    with true <- start < at and separated?(text, start),
         name = binary_part(text, start, at - start),
         true <- Names.param?(name) and not done?(from(text, at + 1)),
         to = at + 1 + value(from(text, at + 1), 0),
         true <- Redact.secret_param?(policy, name, binary_part(text, at + 1, to - at - 1)) do
      param_spans(rest, text, policy, to, [{at + 1, to} | spans])
    else
      _not_a_secret -> param_spans(rest, text, policy, past, spans)
    end
  end

  defp done?(<<"[redacted]", rest::binary>>), do: rest == "" or ends?(rest)
  defp done?(rest), do: quoted?(rest)

  defp ends?(<<c, _rest::binary>>) when c in ~c",}])\"'&#", do: true
  defp ends?(rest), do: Search.space(rest) > 0

  defp quoted?(<<?\\, rest::binary>>), do: quoted?(rest)
  defp quoted?(<<c, _rest::binary>>), do: c in ~c"\"'"
  defp quoted?(<<>>), do: false

  defp name_start(_text, 0), do: 0

  defp name_start(text, at),
    do: if(name?(:binary.at(text, at - 1)), do: name_start(text, at - 1), else: at)

  defp separated?(_text, 0), do: true

  defp separated?(text, at) do
    c = :binary.at(text, at - 1)

    # a name after `\\u0085` or `\\x1c` is one too, though they end no value
    c in ~c"?&;" or c in 0x1C..0x1F or Search.space_before(text, at) > 0 or
      (at >= 2 and binary_part(text, at - 2, 2) == "\u0085")
  end

  defp value(<<c, _rest::binary>>, n) when c in ~c"&#\"'", do: n

  defp value(<<_c, rest::binary>> = text, n),
    do: if(Search.space(text) > 0, do: n, else: value(rest, n + 1))

  defp value(<<>>, n), do: n

  defp spaces(<<c, rest::binary>>) when c in ~c" \t", do: 1 + spaces(rest)
  defp spaces(_text), do: 0

  # of any kind
  defp spaces(text, n) do
    case Search.space(text) do
      0 -> n
      size -> spaces(from(text, size), n + size)
    end
  end

  defp name(<<c, rest::binary>>, n) when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in ~c"-_",
    do: name(rest, n + 1)

  defp name(_rest, n), do: n

  defp name?(c), do: alnum?(c) or c in ~c"-_"
  defp alnum?(c), do: c in ?a..?z or c in ?A..?Z or c in ?0..?9
end
