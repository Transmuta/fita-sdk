defmodule FitaSh.Redact.Documents do
  @moduledoc """
  The CPF, the CNPJ and the card in the middle of a text, found by the format and checked by the check
  digits (the card, by Luhn), so that any number of the same size doesn't vanish from the log.

  Walks the text only once, forward, without regular expressions (the reason is in
  `FitaSh.Redact.text/2`).
  """

  alias FitaSh.Redact
  alias FitaSh.Redact.Search

  @doc "The text with each document and card replaced by `[redacted]`."
  @spec hide(String.t()) :: String.t()
  def hide(text),
    do: if(Search.has?(text, :digit), do: documents(text, text, 0, true, 0, []), else: text)

  # Runs of 11 to 19 digits, with a period, dash, slash or space between them, that touch neither an
  # ASCII letter nor a digit on either side: the release SHA, a UUID and a hexadecimal id aren't
  # documents. The cost: a CPF glued to a letter ("CPF52998224725") isn't found by the text (a field
  # with a sensitive name is still hidden by its name). `free?` says whether the byte before lets a run
  # start here.
  defp documents(<<c, _::binary>> = rest, text, at, true, copied, out) when c in ?0..?9 do
    case digit_run(rest, 0, [], 0, nil) do
      nil ->
        documents(from(rest, 1), text, at + 1, false, copied, out)

      {size, digits} ->
        {copied, out} =
          if document?(digits),
            do: {at + size, [out, binary_part(text, copied, at - copied), Redact.redacted()]},
            else: {copied, out}

        documents(from(rest, size), text, at + size, false, copied, out)
    end
  end

  defp documents(<<c, rest::binary>>, text, at, _free?, copied, out)
       when c in ?0..?9 or c in ?a..?z or c in ?A..?Z,
       do: documents(rest, text, at + 1, false, copied, out)

  defp documents(<<_c, rest::binary>>, text, at, _free?, copied, out),
    do: documents(rest, text, at + 1, true, copied, out)

  defp documents(<<>>, text, _at, _free?, 0, _out), do: text

  defp documents(<<>>, text, _at, _free?, copied, out),
    do: IO.iodata_to_binary([out, from(text, copied)])

  # The longest run that ends before a byte that is neither a letter nor a digit: {size, digits}.
  defp digit_run(<<c, rest::binary>>, size, digits, n, best) when c in ?0..?9 and n < 19 do
    digits = [c | digits]
    n = n + 1
    size = size + 1
    best = if n >= 11 and not touches?(rest), do: {size, digits}, else: best
    digit_run(rest, size, digits, n, best)
  end

  defp digit_run(<<between, c, _::binary>> = text, size, digits, n, best)
       when n > 0 and n < 19 and between in ~c" ./-" and c in ?0..?9,
       do: digit_run(from(text, 1), size + 1, digits, n, best)

  defp digit_run(_rest, _size, _digits, _n, nil), do: nil

  defp digit_run(_rest, _size, _digits, _n, {size, digits}),
    do: {size, digits |> Enum.reverse() |> Enum.map(&(&1 - ?0))}

  defp touches?(<<c, _::binary>>), do: c in ?a..?z or c in ?A..?Z or c in ?0..?9
  defp touches?(<<>>), do: false

  defp from(text, at), do: binary_part(text, at, byte_size(text) - at)

  # the weights of each check digit, from left to right
  @cpf [Enum.to_list(10..2//-1), Enum.to_list(11..2//-1)]
  @cnpj [[5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2], [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2]]

  # digits that are all the same (a zeroed UUID) pass all three checks, and aren't a document
  defp document?([first | rest] = digits) do
    n = length(digits)

    not Enum.all?(rest, &(&1 == first)) and
      ((n == 11 and checks?(digits, @cpf)) or (n == 14 and checks?(digits, @cnpj)) or
         (n in 13..19 and luhn?(digits)))
  end

  # modulo 11, which is the same in the CPF and the CNPJ: only the weights change
  defp checks?(digits, weights) do
    Enum.all?(weights, fn row ->
      rest = [row, digits] |> Enum.zip_with(fn [w, d] -> w * d end) |> Enum.sum() |> rem(11)
      Enum.at(digits, length(row)) == if(rest < 2, do: 0, else: 11 - rest)
    end)
  end

  # from back to front, every other digit counts double (and a two-digit double, the sum of its digits)
  defp luhn?(digits) do
    digits
    |> Enum.reverse()
    |> Enum.with_index(fn
      d, i when rem(i, 2) == 0 -> d
      d, _odd when d > 4 -> d * 2 - 9
      d, _odd -> d * 2
    end)
    |> Enum.sum()
    |> rem(10) == 0
  end
end
