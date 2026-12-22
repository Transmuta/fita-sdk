defmodule FitaSh.Tracing.Refusal do
  @moduledoc """
  The refusal of a validation isn't a failure. A rule that refuses the request with a sentence for the person
  ("Open the receiving account to see the fees") answers normally, and nothing broke; but the framework's
  instrumentation marks the span with the error status (`opentelemetry_ash` does it for every `{:error, _}` of
  an action), and Fita counted a failure, sent the whole trace and listed it among the failed ones.

  A refusal is the error status of an Ash span (one with `ash.*` attributes) whose message is the one of the
  invalid input class of Splode, which Ash is built on: the first `<Class> Error` header is `Invalid Error`, which Splode only writes
  when every error inside is an invalid input. The span goes without the error, with the refusal in
  `refusal.type` (`invalid`) and `refusal.message` (the sentences, for whoever wants to filter). A span that also
  has the `exception` event (something raised) stays as it was, and so do the other classes (`Forbidden`,
  `Framework`, `Unknown`).
  """

  import FitaSh.Tracing.SpanRecord, only: [span: 1, span: 2, event: 1, status: 1]

  alias FitaSh.Tracing.SpanRecord

  @header ~r/^(\w+) Error$/m
  @max_message 1024

  @doc "The span without the failure, when it is a refusal; otherwise, as it came."
  @spec unmark(tuple()) :: tuple()
  def unmark(span(status: status(code: :error, message: message), events: events) = span)
      when is_binary(message) do
    with true <- ash?(span(span, :attributes)),
         "Invalid" <- class(message),
         false <- Enum.any?(SpanRecord.events(events), &exception?/1) do
      span(span(span, status: :undefined),
        attributes:
          :otel_attributes.set(
            %{"refusal.type" => "invalid", "refusal.message" => sentences(message)},
            span(span, :attributes)
          )
      )
    else
      _not_a_refusal -> span
    end
  end

  def unmark(span), do: span

  # the span of an Ash action, as `opentelemetry_ash` opens it: another span's text could have the header too
  defp ash?(attributes) do
    attributes
    |> SpanRecord.attributes()
    |> Map.keys()
    |> Enum.any?(&String.starts_with?(to_string(&1), "ash."))
  end

  defp class(message) do
    case Regex.run(@header, message, capture: :all_but_first) do
      [class] -> class
      nil -> nil
    end
  end

  # the bullets under the header, without the stack Ash puts after them
  defp sentences(message) do
    message
    |> String.split("\n")
    |> Enum.drop_while(&(not Regex.match?(@header, &1)))
    |> Enum.filter(&String.starts_with?(&1, "* "))
    |> Enum.map_join("\n", &String.trim_leading(&1, "* "))
    |> String.slice(0, @max_message)
  end

  defp exception?(event(name: name)), do: name in ["exception", :exception]
  defp exception?(_event), do: false
end
