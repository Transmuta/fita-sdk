defmodule FitaSh.Cost do
  @moduledoc """
  How the cost of a rule grows with the size of the text (`cost_growth_about`, in `contract/driver_text.json`), and not
  how long it takes: a slow machine passes, and a quadratic rule doesn't.
  """
  import ExUnit.Assertions

  @doc "The text of the pieces `[[text, times]]` of a case, each one written fewer times when `part` is above 1."
  def pieces(pieces, part \\ 1),
    do: Enum.map_join(pieces, fn [text, n] -> String.duplicate(text, max(div(n, part), 1)) end)

  @doc "Fails when `run` takes more, on the whole text, than what a linear rule would."
  def assert_linear(name, input, growth, run) do
    ratio = ratio(input, growth, run)
    assert ratio <= growth["max_ratio"], "#{name}: #{Float.round(ratio, 2)} times longer"
  end

  @doc "How many times longer the whole text takes than a part of it, measured again when it is over the limit."
  def ratio(input, %{"tries" => tries} = growth, run) do
    {whole, part} = {pieces(input), pieces(input, growth["part"])}
    {once, _result} = :timer.tc(fn -> run.(whole) end)
    assert once <= growth["max_ms"] * 1000, "#{once} us, in one run"

    Enum.reduce_while(1..tries, :infinity, fn _try, best ->
      best = min(best, best(whole, tries, run) / best(part, tries, run))
      if best <= growth["max_ratio"], do: {:halt, best}, else: {:cont, best}
    end)
  end

  defp best(text, tries, run), do: Enum.min(for _ <- 1..tries, do: time(text, 1, run))

  # at least 1 ms, or the clock is what is measured
  defp time(text, times, run) do
    {us, _result} = :timer.tc(fn -> for _ <- 1..times, do: run.(text) end)
    if us >= 1000, do: us / times, else: time(text, times * 2, run)
  end
end
