defmodule FitaSh.Redact.Colors do
  @moduledoc """
  The colours of a terminal in a text, which a logger puts around a word and some libraries in the middle of a query:
  `\\e[32m`, also written out (`\\\\u001b[32m`).
  """

  alias FitaSh.Redact.Search

  defguardp is_code(c) when c in ?0..?9 or c == ?;

  @escapes ["\\u001b", "\\x1b", "\\e", "\\033"]
  @max_codes 20

  @doc "The text without them."
  @spec strip(String.t()) :: String.t()
  def strip(text) do
    case text |> :binary.matches("[") |> Enum.flat_map(&span(text, elem(&1, 0))) do
      [] -> text
      colors -> colors |> without(text, 0, []) |> IO.iodata_to_binary()
    end
  end

  @doc "How many bytes the colour that starts at `at` has, or 0."
  @spec size(String.t(), non_neg_integer()) :: non_neg_integer()
  def size(text, at) do
    bracket = at + escape_size(from(text, at))

    with true <- bracket > at and Search.byte(text, bracket) == ?[,
         codes when is_integer(codes) <- codes(from(text, bracket + 1), 0) do
      bracket + 1 + codes - at
    else
      _none -> 0
    end
  end

  @doc "Does one end at `at`?"
  @spec before?(String.t(), non_neg_integer()) :: boolean()
  def before?(text, at),
    do: Search.byte(text, at - 1) in ~c"mM" and opened?(text, at - 2, 0)

  defp opened?(text, at, n) do
    case Search.byte(text, at) do
      ?[ -> escape(text, at) != nil
      c when is_code(c) and n < @max_codes -> opened?(text, at - 1, n + 1)
      _other -> false
    end
  end

  defp without([], text, at, out), do: [out, from(text, at)]

  defp without([{start, _to} | rest], text, at, out) when start < at,
    do: without(rest, text, at, out)

  defp without([{start, to} | rest], text, at, out),
    do: without(rest, text, to, [out, binary_part(text, at, start - at)])

  # the one whose bracket is at `at`
  defp span(text, at) do
    with size when is_integer(size) <- codes(from(text, at + 1), 0),
         start when is_integer(start) <- escape(text, at),
         do: [{start, at + 1 + size}],
         else: (_none -> [])
  end

  defp codes(<<c, _rest::binary>>, n) when c in ~c"mM", do: n + 1
  defp codes(<<c, rest::binary>>, n) when is_code(c) and n < @max_codes, do: codes(rest, n + 1)
  defp codes(_rest, _n), do: nil

  # where the escape that ends at `at` starts
  defp escape(text, at) do
    if Search.byte(text, at - 1) == 27 do
      at - 1
    else
      Enum.find_value(@escapes, fn mark ->
        size = byte_size(mark)
        if at >= size and same?(binary_part(text, at - size, size), mark), do: at - size
      end)
    end
  end

  defp escape_size(<<27, _rest::binary>>), do: 1

  defp escape_size(<<?\\, _rest::binary>> = text) do
    Enum.find_value(@escapes, 0, fn mark ->
      size = byte_size(mark)
      if byte_size(text) >= size and same?(binary_part(text, 0, size), mark), do: size
    end)
  end

  defp escape_size(_text), do: 0

  defp same?(text, mark), do: String.downcase(text, :ascii) == mark

  defp from(text, at), do: binary_part(text, at, byte_size(text) - at)
end
