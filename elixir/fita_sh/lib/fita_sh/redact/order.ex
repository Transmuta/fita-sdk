defmodule FitaSh.Redact.Order do
  @moduledoc """
  What comes first in a text is what the text is: a query in the value of a driver's sentence isn't one, nor a sentence in
  the value of a query. So the search for queries (`FitaSh.Redact.QueryFields`, `FitaSh.Redact.Statements` and
  `FitaSh.Redact.QueryLog`) stops at the first one with a sentence before it, and the sentences up to there are read first
  (`FitaSh.Redact.DriverText`).

  Each search goes forward, and asks with `after?/4` where a query would start. What it stopped at stays in `rest`: how
  many bytes there are from there to the end, which is the same however much is hidden before it.
  """

  alias FitaSh.Redact.{Rows, Search}

  # Python's sentence, whose value comes before it: it counts from the start of its line
  @not_address " does not appear to be an IPv4 or IPv6 "

  @typedoc "`nil` is when every sentence before is already read."
  @type t ::
          %{
            rest: non_neg_integer(),
            next: integer(),
            line: non_neg_integer() | nil
          }
          | nil

  @doc "When nothing was read yet."
  @spec new() :: t()
  def new, do: %{rest: 0, next: -1, line: nil}

  @doc "The same for the next search, in a text that may have changed."
  @spec again(t()) :: t()
  def again(nil), do: nil
  def again(order), do: %{order | next: -1, line: nil}

  @doc "Python's sentence about what is not an address."
  @spec not_address() :: String.t()
  def not_address, do: @not_address

  @doc "Does a sentence start from `from` on and before `to`, where a query would?"
  @spec after?(t(), String.t(), non_neg_integer(), non_neg_integer()) :: {boolean(), t()}
  def after?(nil, _text, _from, _to), do: {false, nil}

  def after?(order, text, from, to) do
    order = if order.next < from, do: next(order, text, from), else: order

    if order.next < to,
      do: {true, %{order | rest: max(order.rest, byte_size(text) - to)}},
      else: {false, order}
  end

  defp next(order, text, from) do
    line = order.line || line(text)
    line_ahead = if line < from, do: byte_size(text), else: line

    next =
      case Search.find(text, from, :sentence) do
        {at, _size} -> min(at, line_ahead)
        nil -> line_ahead
      end

    %{order | next: next, line: line}
  end

  defp line(text) do
    case Search.find(text, 0, @not_address) do
      {at, _size} -> Rows.line_start(text, 0, at)
      nil -> byte_size(text)
    end
  end
end
