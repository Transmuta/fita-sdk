defmodule FitaSh.Tracing.Ecto do
  @moduledoc """
  The Ecto query in the trace, through the event each repo already emits (`[:my_app, :repo, :query]`, or
  its `telemetry_prefix`). The repos come from each application's `ecto_repos` and from the `[:ecto,
  :repo, :init]` event, which every repo emits when it starts.

  The span is a client one, with the time of the query (the pool queue, the query and the reading of the
  result), the database (`db.system.name`), the table, the operation and the SQL (`db.query.text`), which
  uses `$1` in place of the values. **The parameters never go**: they are the user's data. Nor does a text
  the app wrote inside the SQL (`WHERE email = 'ana@…'` goes as `WHERE email = '?'`).

  Only inside a trace (a request, a job, a task of a request): a loose query (Oban's, looking for jobs
  every second, or one from an app process with no request) doesn't become a trace with a single span.
  """

  alias FitaSh.Fields
  alias FitaSh.Tracing.Spans

  @max_query 4096
  @operations ~w(SELECT INSERT UPDATE DELETE WITH BEGIN COMMIT ROLLBACK CREATE ALTER DROP
                 TRUNCATE COPY MERGE)

  @doc "Attaches to the repos already known and to the notice of those that start later."
  def setup do
    Spans.attach({__MODULE__, :init}, [[:ecto, :repo, :init]], &__MODULE__.handle_init/4)

    for {app, _desc, _vsn} <- :application.loaded_applications(),
        repo <- List.wrap(Application.get_env(app, :ecto_repos, [])),
        is_atom(repo) do
      prefix =
        case Application.get_env(app, repo) do
          config when is_list(config) -> config[:telemetry_prefix]
          _other -> nil
        end

      attach(prefix || default_prefix(repo))
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  @doc false
  def handle_init([:ecto, :repo, :init], _measurements, meta, _config) do
    prefix =
      case meta[:opts] do
        opts when is_list(opts) -> opts[:telemetry_prefix]
        _other -> nil
      end

    case prefix || (is_atom(meta[:repo]) && default_prefix(meta[:repo])) do
      [_ | _] = prefix -> attach(prefix)
      _none -> :ok
    end
  catch
    _kind, _reason -> :ok
  end

  defp attach(prefix) when is_list(prefix) do
    Spans.attach({__MODULE__, prefix}, [prefix ++ [:query]], &__MODULE__.handle/4)
  end

  defp attach(_prefix), do: :ok

  # The prefix Ecto gives a repo without `telemetry_prefix`: MyApp.Repo becomes [:my_app, :repo].
  defp default_prefix(repo) do
    repo |> Module.split() |> Enum.map(&(&1 |> Macro.underscore() |> String.to_atom()))
  end

  @doc false
  def handle(event, measurements, meta, _config) do
    if Spans.in_trace?() and not Spans.instrumented_elsewhere?(event),
      do: query(measurements, meta)

    :ok
  catch
    _kind, _reason -> :ok
  end

  defp query(measurements, meta) do
    sql = if is_binary(meta[:query]), do: meta[:query], else: ""
    operation = operation(sql)
    source = Spans.present(meta[:source])
    repo = meta[:repo]
    name = if source, do: "#{operation} #{source}", else: operation

    attributes =
      %{
        "db.system.name" => system(repo),
        "db.operation.name" => operation,
        "db.query.text" => sql |> String.slice(0, @max_query) |> without_texts()
      }
      |> Fields.put_if("db.collection.name", source)
      |> Fields.put_if("ecto.repo", if(repo != nil and is_atom(repo), do: inspect(repo)))
      |> put_rows(meta[:result])
      |> put_times(measurements)

    total = measurements[:total_time] || 0
    span = Spans.record(name, total, %{kind: :client, attributes: attributes})

    with {:error, error} <- meta[:result], do: Spans.error(span, :error, error)
    :otel_span.end_span(span)
  end

  # each piece between quotes; with a quote escaped by a backslash, where one ends isn't known
  defp without_texts(sql) do
    case :binary.split(sql, "'", [:global]) do
      [_no_text] -> sql
      [before | rest] -> if sql =~ "\\'", do: before <> "'?'", else: hide([before | rest])
    end
  end

  defp hide([outside, _text | rest]), do: outside <> "'?'" <> hide(rest)
  defp hide([outside]), do: outside
  defp hide([]), do: ""

  defp operation(sql) do
    word =
      sql
      |> String.trim_leading()
      |> String.split([" ", "\n", "\t", "\r"], parts: 2)
      |> List.first("")
      |> String.upcase()

    if word in @operations, do: word, else: "query"
  end

  defp system(repo) when is_atom(repo) do
    adapter = if function_exported?(repo, :__adapter__, 0), do: repo.__adapter__()

    case adapter && inspect(adapter) do
      "Ecto.Adapters.Postgres" -> "postgresql"
      "Ecto.Adapters.MyXQL" -> "mysql"
      "Ecto.Adapters.SQLite3" -> "sqlite"
      "Ecto.Adapters.Tds" -> "microsoft.sql_server"
      _other -> "other_sql"
    end
  end

  defp system(_repo), do: "other_sql"

  defp put_rows(map, {:ok, %{num_rows: rows}}) when is_integer(rows),
    do: Map.put(map, "db.response.returned_rows", rows)

  defp put_rows(map, _result), do: map

  # Ecto's times, in ms: the wait for the pool, the query and the reading of the result
  defp put_times(map, measurements) do
    for key <- [:queue_time, :query_time, :decode_time],
        native = measurements[key],
        is_integer(native),
        into: map,
        do: {"ecto.#{key}_ms", System.convert_time_unit(native, :native, :microsecond) / 1000}
  end
end
