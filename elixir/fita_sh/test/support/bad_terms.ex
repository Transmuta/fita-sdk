defmodule FitaSh.BadTerms do
  @moduledoc """
  Terms from the app that break when read: the `String.Chars`, the `Inspect` and the `Enumerable` of each one
  raise, throw (`throw`) or exit (`exit`). They live here, and not in the test, because the implementation of a
  protocol only counts if it is compiled before the protocol's consolidation.
  """

  for {name, body} <- [
        Raises: quote(do: raise("unreadable")),
        Throws: quote(do: throw(:unreadable)),
        Exits: quote(do: exit(:unreadable)),
        # an error that can't be read either: its message throws
        RaisesBadError: quote(do: raise(FitaSh.BadTerms.BadError, code: 7))
      ] do
    module = Module.concat(__MODULE__, name)

    defmodule module do
      @moduledoc false
      defstruct [:name]
    end

    defimpl String.Chars, for: module do
      def to_string(_term), do: unquote(body)
    end

    defimpl Inspect, for: module do
      def inspect(_term, _opts), do: unquote(body)
    end

    defimpl Enumerable, for: module do
      def count(_term), do: unquote(body)
      def member?(_term, _element), do: unquote(body)
      def slice(_term), do: unquote(body)
      def reduce(_term, _acc, _fun), do: unquote(body)
    end
  end

  defmodule BadError do
    @moduledoc "An exception whose message throws instead of returning the text."
    defexception [:code]

    @impl true
    def message(_error), do: throw(:unreadable)
  end

  @doc "One of each."
  def all,
    do: [
      %__MODULE__.Raises{},
      %__MODULE__.Throws{},
      %__MODULE__.Exits{},
      %__MODULE__.RaisesBadError{}
    ]
end
