defmodule FitaSh.Routine do
  @moduledoc """
  The routine nobody is behind (`contract/routine.json`): the orchestrator's health probe and the scrape of the
  metrics endpoint. Kubernetes calls the probe every few seconds in every pod, and each call became a trace that
  spent the plan's quota and filled the search with lines nobody opens. A request to one of these paths becomes
  neither a trace nor a point of `http.server.request.duration`.

  The app adds its own paths (`ignore_paths: ["/saude"]`, or `FITA_IGNORE_PATHS=/saude,/ping`) to the default list,
  and `trace_routine: true` (or `FITA_TRACE_ROUTINE=true`) keeps everything, as if the list were empty. The tracing
  package also leaves out, under the same `trace_routine`, the routine of the libraries that run in the background
  (`FitaSh.Tracing.Processor`).
  """

  @default ~w(/health /healthz /ready /readyz /livez /metrics)

  @doc "The paths always left out."
  @spec default_paths() :: [String.t()]
  def default_paths, do: @default

  @doc "The app's list, from `FITA_IGNORE_PATHS`: separated by commas, empty pieces dropped."
  @spec read_list(String.t() | nil) :: [String.t()]
  def read_list(nil), do: []

  def read_list(value) when is_binary(value) do
    value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  @doc "The list in force: the default one plus the app's, or none when the app keeps the routine."
  @spec paths(list(), boolean()) :: [String.t()]
  def paths(_extra, true), do: []

  def paths(extra, false) when is_list(extra) do
    own =
      for path <- extra, is_binary(path), String.trim(path) != "", do: normalize(String.trim(path))

    Enum.uniq(@default ++ own)
  end

  def paths(_extra, false), do: @default

  @doc "Whether the request's path is in the list: equal to one of them, or under one of them."
  @spec ignored?(term(), [String.t()]) :: boolean()
  def ignored?(_path, []), do: false

  def ignored?(path, list) when is_binary(path) do
    bare = path |> String.split(["?", "#"], parts: 2) |> hd() |> routed() |> normalize()
    Enum.any?(list, &(bare == &1 or String.starts_with?(bare, &1 <> "/")))
  end

  def ignored?(_path, _list), do: false

  # The path as the server routes it: the %-escapes decoded and `.` and `..` resolved. Without it,
  # `/healthz/../admin` would pass for the probe, and the request to /admin would go untraced.
  defp routed(path) do
    decoded =
      try do
        URI.decode(path)
      rescue
        ArgumentError -> path
      end

    decoded
    |> String.split("/")
    |> Enum.reduce([], fn
      segment, kept when segment in ["", "."] -> kept
      "..", kept -> Enum.drop(kept, 1)
      segment, kept -> [segment | kept]
    end)
    |> Enum.reverse()
    |> then(&("/" <> Enum.join(&1, "/")))
  end

  defp normalize(path) do
    path = if String.starts_with?(path, "/"), do: path, else: "/" <> path

    case String.trim_trailing(path, "/") do
      "" -> "/"
      trimmed -> trimmed
    end
  end
end
