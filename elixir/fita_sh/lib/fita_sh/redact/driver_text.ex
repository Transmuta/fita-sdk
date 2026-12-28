defmodule FitaSh.Redact.DriverText do
  @moduledoc """
  What a driver writes in a text and never leaves the app (`contract/driver_text.json`): the password in a connection
  address (`FitaSh.Redact.Addresses`), and the values of the row that a database quotes in its error
  (`FitaSh.Redact.Rows`, and here, the lines of Postgres), with the statement a library repeats beside it
  (`FitaSh.Redact.Statements`). The app repeats that text in its own errors and logs, so it is looked for in every
  text, and no option lets it through.

  What says where it broke stays: the user and the host, the constraint, the table and the columns.

  Each search walks the text only once, without regular expressions (the reason is in `FitaSh.Redact.text/2`).
  """

  alias FitaSh.Redact
  alias FitaSh.Redact.{Addresses, Rows, Search, Statements}

  # the two spaces only Postgres writes, in the languages of the server Fita's customers use
  @labels for label <-
                ~w(DETAIL DETALHE DETALLE CONTEXT CONTEXTO QUERY CONSULTA STATEMENT COMANDO SENTENCIA),
              break <- ["\n", "\\n"],
              do: "#{break}#{label}:  "
  @numbered for label <- ~w(LINE LINHA LINEA LÍNEA),
                break <- ["\n", "\\n"],
                do: "#{break}#{label} "
  # the line break, which `inspect` writes as `\n`
  @breaks ["\n", "\\n"]
  # how much of a line says whether its value is already gone
  @line 2000

  @doc "Where the lines of Postgres start (`FitaSh.Redact.Search`)."
  def lines, do: @labels ++ @numbered

  @doc "The text without the passwords and the values a driver wrote in it."
  @spec hide(String.t()) :: String.t()
  def hide(text) do
    if Search.has?(text, :driver),
      do: text |> Addresses.hide() |> Statements.hide() |> Rows.hide() |> hide_lines(),
      else: text
  end

  # ----- the lines of Postgres -----

  defp hide_lines(text) do
    spans = text |> Search.matches(:line) |> line_spans(text, 0, [])
    Search.hide(text, spans)
  end

  defp line_spans([], _text, _past, spans), do: Enum.reverse(spans)

  defp line_spans([{at, size} | rest], text, past, spans) do
    with true <- at >= past,
         from when is_integer(from) <- line_start(text, at, size),
         # the sentence stays when its value is already gone: it says the constraint's columns
         false <- hidden?(text, from) do
      to = line_end(text, from)
      line_spans(rest, text, to, [{from, to} | spans])
    else
      _not_hidden -> line_spans(rest, text, past, spans)
    end
  end

  defp line_start(text, at, size) do
    if binary_part(text, at, size) in @numbered,
      do: after_number(from(text, at + size), at + size, 0),
      else: at + size
  end

  # `LINE 1: `
  defp after_number(<<c, rest::binary>>, at, n) when c in ?0..?9 and n < 9,
    do: after_number(rest, at + 1, n + 1)

  defp after_number(<<": ", _rest::binary>>, at, n) when n > 0, do: at + 2
  defp after_number(_rest, _at, _n), do: nil

  defp hidden?(text, from) do
    size = min(byte_size(text) - from, @line)
    [line | _more] = text |> binary_part(from, size) |> :binary.split(@breaks)

    String.starts_with?(line, Redact.redacted()) or
      String.contains?(line, [")=(#{Redact.redacted()}", "contains (#{Redact.redacted()}"])
  end

  defp line_end(text, from) do
    case Search.find(text, from, @breaks) do
      {at, n} -> if another?(from(text, at + n)), do: at, else: line_end(text, at + n)
      nil -> byte_size(text)
    end
  end

  # what may come after one: another of its lines, a library's, or the stack
  defp another?(<<c, _rest::binary>>) when c in ~c"[(", do: true
  defp another?("Caused by: " <> _rest), do: true
  defp another?(<<c, rest::binary>>) when c in ~c" \t", do: stack?(rest)
  defp another?(line), do: label?(line, 0)

  defp stack?(<<c, rest::binary>>) when c in ~c" \t", do: stack?(rest)
  defp stack?(rest), do: String.starts_with?(rest, ["at ", "... "])

  # `HINT: `, `POSIÇÃO: `
  defp label?(<<c::utf8, rest::binary>>, n) when (c in ?A..?Z or c in ~c"ÇÃÉÍ") and n < 12,
    do: label?(rest, n + 1)

  defp label?(": " <> _rest, n), do: n >= 4
  defp label?(" " <> rest, n), do: n >= 4 and after_number(rest, 0, 0) != nil
  defp label?(_line, _n), do: false

  defp from(text, at) when at < byte_size(text), do: binary_part(text, at, byte_size(text) - at)
  defp from(_text, _at), do: ""
end
