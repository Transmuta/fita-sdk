defmodule FitaSh.Tracing.Req do
  @moduledoc """
  The trace goes on in the service called with **Req**: the step puts the `traceparent` on the calls to the
  addresses in `trace_propagation_targets`, and on no other. A redirect to another address loses it.

      Req.new(base_url: "https://stock.internal") |> FitaSh.Tracing.Req.attach() |> Req.get!(url: "/items/7")

  A request that already has a `traceparent` (the app's, or another instrumentation's) keeps that one.
  """

  # Req is the app's: it is only reached from a request of its own
  @compile {:no_warn_undefined, Req.Request}

  @ours :fita_sh_traceparent

  @doc "Attaches the step to the request."
  @spec attach(struct()) :: struct()
  def attach(request),
    do: Req.Request.append_request_steps(request, [{@ours, &__MODULE__.put_header/1}])

  @doc false
  def put_header(request) do
    # Req runs the steps again on a redirect
    request =
      if Req.Request.get_private(request, @ours),
        do: Req.Request.delete_header(request, "traceparent"),
        else: request

    with [] <- Req.Request.get_header(request, "traceparent"),
         [{name, value}] <- request.url |> URI.to_string() |> FitaSh.Tracing.headers() do
      request |> Req.Request.put_header(name, value) |> Req.Request.put_private(@ours, true)
    else
      _none -> request
    end
  end
end
