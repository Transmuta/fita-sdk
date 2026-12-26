defmodule FitaSh.Tracing.Tesla do
  @moduledoc """
  The trace goes on in the service called with **Tesla**: the middleware puts the `traceparent` on the calls to the
  addresses in `trace_propagation_targets`, and on no other.

      Tesla.client([
        {Tesla.Middleware.BaseUrl, "https://stock.internal"},
        Tesla.Middleware.Telemetry,
        FitaSh.Tracing.Tesla
      ])

  It goes after `BaseUrl` (it needs the whole address) and after `FollowRedirects`. A request that already has a
  `traceparent` keeps that one.
  """

  # Tesla is the app's: it is only reached from a client of its own
  @compile {:no_warn_undefined, Tesla}

  @doc false
  def call(env, next, _options) do
    headers =
      if Tesla.get_header(env, "traceparent") == nil,
        do: FitaSh.Tracing.headers(env.url),
        else: []

    env |> Tesla.put_headers(headers) |> Tesla.run(next)
  end
end
