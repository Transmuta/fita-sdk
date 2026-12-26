defmodule FitaSh.Config do
  @moduledoc """
  The SDK configuration: what comes from the code (`FitaSh.init/1` or `config :fita_sh, ...`) with the
  environment variables on top, because whoever runs the app (the orchestrator, the CI, the end-to-end
  test) has the last word.

  | Option | Variable | Default |
  |---|---|---|
  | `:key` | `FITA_KEY` | none: without it, the SDK doesn't start |
  | `:region` | `FITA_REGION` | the key's, which always wins (data doesn't change region) |
  | `:host` | `FITA_HOST` | the address of the key's region |
  | `:service` | `FITA_SERVICE` | `OTEL_SERVICE_NAME`, `RELEASE_NAME`, the Mix project's app, or `elixir` |
  | `:env` | `FITA_ENV` | `production` (`:dev` becomes `development`, `:prod` becomes `production`) |
  | `:release` | `FITA_RELEASE` | the commit the deploy platform reports; without one, a warning and no version |
  | `:log_level` | `FITA_LOG_LEVEL` | `info` in production, `debug` elsewhere |
  | `:enabled` | `FITA_ENABLED` | `true` |
  | `:sample_rate` | `FITA_SAMPLE_RATE` | the tracing package's, or `1` |
  | `:metrics` | `FITA_METRICS` | `:all`; `:app` sends only those from `FitaSh.metric/4`, and `:off`, none |
  | `:ignore_paths` | `FITA_IGNORE_PATHS` | the health probes and the metrics scrape (`FitaSh.Routine`); both add to it |
  | `:trace_routine` | `FITA_TRACE_ROUTINE` | `false`; `true` keeps the routine nobody is behind as traces and metrics |
  | `:ignore_static_assets` | `FITA_IGNORE_STATIC_ASSETS` | `true`; `false` keeps the GETs to static files as traces and metrics |
  | `:trace_propagation_targets` | `FITA_TRACE_PROPAGATION_TARGETS` | none: the addresses whose calls carry the `traceparent` (`FitaSh.Patterns`) |

  And the ones that only come from the code: `:redact`, `:before_send` (a function of arity 1 or
  `{module, function}`), `:batch` (`[interval: 1000, max_items: 500, max_bytes: 1_048_576]`, the
  default, which is also the limit for items and bytes; the interval, in ms, goes from 100 to 60,000),
  `:logger` (sends what the app writes through the `Logger`, on), `:capture_crashes` (sends the error of
  a process that crashes and of the script, on), `:capture_user` (the logged-in user in Phoenix becomes
  the user of the request, by id only, on), `:flush_on_exit` (waits up to 2 s for the sends at the end,
  on), `:buffer_bytes` (10 MB), `:flags_interval` (30 s, in ms, from 1 s to 1 h), `:burst` (`[max: 10_000,
  period: 5000]`, the logs that go out in each period, `false` for no cap), `:ignore_errors` (texts or expressions
  that match the errors not to send), `:breadcrumbs` (the last steps before an error, on; `[full_paths: true]` keeps
  the whole path of the addresses) and `:keep_properties` (the names of the user's properties Fita keeps).

  An unexpected value doesn't keep the SDK from starting: the default or the limit applies, with a
  warning.
  """

  # outside a release, and only then
  @compile {:no_warn_undefined, Mix.Project}

  alias FitaSh.{Burst, Keys, Metrics, Patterns, Redact, Routine, Text}

  @levels %{"debug" => 0, "info" => 1, "warn" => 2, "warning" => 2, "error" => 3}

  @regions ~w(br us de)
  @buffer_bytes 10 * 1024 * 1024
  @flags_interval 30_000
  @flags_intervals {1000, 60 * 60_000}
  @batch [interval: 1000, max_items: 500, max_bytes: 1024 * 1024]

  # Not RELEASE_VSN: every Mix release has it, with the project's fixed version (0.1.0), which looks real and
  # never changes from one deploy to the next.
  @release_vars ~w(RENDER_GIT_COMMIT RAILWAY_GIT_COMMIT_SHA HEROKU_SLUG_COMMIT SOURCE_VERSION
                   GITHUB_SHA CI_COMMIT_SHA FLY_IMAGE_REF)

  @type t :: %{
          key: Keys.sealed(),
          host: String.t(),
          service: String.t(),
          env: String.t(),
          release: String.t() | nil,
          min_level: 0..3,
          sample_rate: float() | nil,
          batch: %{interval: pos_integer(), max_items: pos_integer(), max_bytes: pos_integer()},
          capture_user: boolean(),
          dry_run: boolean(),
          before_send: (map() -> map() | nil) | nil,
          policy: Redact.t(),
          logger: boolean(),
          capture_crashes: boolean(),
          flush_on_exit: boolean(),
          buffer_bytes: pos_integer(),
          flags_interval: pos_integer(),
          metrics: Metrics.mode(),
          metrics_interval: pos_integer(),
          trace_routine: boolean(),
          ignore_paths: [String.t()],
          ignore_static_assets: boolean(),
          trace_propagation_targets: [Patterns.t()],
          burst: Burst.limits() | Burst.t(),
          ignore_errors: [Patterns.t()],
          breadcrumbs: %{on: boolean(), full_paths: boolean()},
          keep_properties: [String.t()]
        }

  @doc "The number of a level by name (`debug` 0 to `error` 3), or `nil`."
  @spec level(String.t() | nil) :: 0..3 | nil
  def level(name), do: @levels[name]

  @doc """
  The resolved configuration, `:disabled` (turned off on purpose) or `{:error, topic, warning}` with the
  reason the SDK won't start. The warnings are about values that came in unexpected.
  """
  @spec resolve(keyword() | map()) ::
          {:ok, t(), [String.t()]} | :disabled | {:error, atom(), String.t()}
  def resolve(opts) do
    o = opts |> Map.new() |> Keys.seal_option()

    if enabled?(o) do
      with {:ok, key} <- key(o), {:ok, host} <- host(o, key), do: build(o, key, host)
    else
      :disabled
    end
  end

  defp build(o, key, host) do
    public? = key.kind == :public
    policy = Redact.policy(o[:redact])
    {env, env_notes} = text("FITA_ENV", o, :env)
    env = env || "production"
    {service, service_notes} = text("FITA_SERVICE", o, :service)
    {release, release_notes} = text("FITA_RELEASE", o, :release)
    {level, level_notes} = log_level(env("FITA_LOG_LEVEL") || o[:log_level], env)
    {rate, rate_notes} = sample_rate(env("FITA_SAMPLE_RATE") || o[:sample_rate])
    {batch, batch_notes} = batch(o[:batch])
    {metrics, metrics_notes} = Metrics.mode(o[:metrics], env("FITA_METRICS"), public?)
    {buffer, buffer_notes} = buffer_bytes(o[:buffer_bytes])
    {flags_interval, flags_notes} = flags_interval(o[:flags_interval])
    {burst, burst_notes} = Burst.limits(o[:burst])
    {ignore_errors, ignore_notes} = Patterns.errors(o[:ignore_errors])
    {crumbs, crumbs_notes} = breadcrumbs(o[:breadcrumbs])
    {keep, keep_notes} = names(:keep_properties, o[:keep_properties])
    {paths, paths_notes} = names(:ignore_paths, o[:ignore_paths])

    {targets, targets_notes} =
      Patterns.targets(env("FITA_TRACE_PROPAGATION_TARGETS") || o[:trace_propagation_targets])

    trace_routine = switch("FITA_TRACE_ROUTINE", o[:trace_routine] == true)

    config = %{
      key: key,
      host: host,
      service: service || env("OTEL_SERVICE_NAME") || discover_service(),
      env: env,
      release: release || discover_release(),
      min_level: level,
      sample_rate: rate,
      batch: batch,
      capture_user: o[:capture_user] != false,
      dry_run: env == "development",
      before_send: before_send(o[:before_send]),
      policy: policy,
      logger: o[:logger] != false,
      capture_crashes: o[:capture_crashes] != false,
      flush_on_exit: o[:flush_on_exit] != false,
      buffer_bytes: buffer,
      flags_interval: flags_interval,
      metrics: metrics,
      # only the tests change it: the contract is one point per minute
      metrics_interval: positive(o[:metrics_interval], Metrics.interval()),
      trace_routine: trace_routine,
      ignore_paths:
        Routine.paths(paths ++ Routine.read_list(env("FITA_IGNORE_PATHS")), trace_routine),
      ignore_static_assets: switch("FITA_IGNORE_STATIC_ASSETS", o[:ignore_static_assets] != false),
      trace_propagation_targets: targets,
      burst: burst,
      ignore_errors: ignore_errors,
      breadcrumbs: crumbs,
      keep_properties: keep
    }

    notes = [
      env_notes,
      service_notes,
      release_notes,
      region(env("FITA_REGION") || o[:region], key),
      level_notes,
      rate_notes,
      batch_notes,
      metrics_notes,
      buffer_notes,
      flags_notes,
      burst_notes,
      ignore_notes,
      crumbs_notes,
      keep_notes,
      paths_notes,
      targets_notes,
      before_send_note(o[:before_send]),
      redact_note(o[:redact]),
      switches(o),
      public_key(public?),
      released(policy.released)
    ]

    {:ok, config, Enum.concat(notes)}
  end

  defp public_key(false), do: []

  defp public_key(true) do
    [
      "on the server, use the secret key (fita_…_sec_…): the public one only sends events and reads flags, and logs and errors will be rejected."
    ]
  end

  defp released([]), do: []

  defp released(names),
    do: [
      "redact allow lets #{Enum.join(names, ", ")} through: the value goes to Fita in the clear."
    ]

  # what turns a part on or off: anything else is read as the default, and the app may think it turned it off
  @switches ~w(enabled logger capture_crashes capture_user flush_on_exit trace_routine ignore_static_assets)a

  defp switches(o) do
    for name <- @switches,
        value = Map.get(o, name),
        not is_boolean(value),
        do: "#{name} #{Text.describe(value)} isn't true or false; using the default."
  end

  defp before_send_note(option) do
    if option != nil and before_send(option) == nil,
      do: [
        "before_send must be a function of one argument or {module, function}: nothing goes through it."
      ],
      else: []
  end

  defp redact_note(option) when is_nil(option) or is_list(option) or is_map(option), do: []

  defp redact_note(_other),
    do: [
      "redact must be a list of fields or [fields: ..., allow: ..., patterns: ...]; only the default is hidden."
    ]

  defp buffer_bytes(nil), do: {@buffer_bytes, []}
  defp buffer_bytes(n) when is_number(n) and n > 0, do: {trunc(n), []}

  defp buffer_bytes(value),
    do:
      {@buffer_bytes,
       ["buffer_bytes #{Text.describe(value)} isn't a number above 0; using #{@buffer_bytes}."]}

  # from 1 s to 1 h: a clock with 0 would ask Fita without stopping
  defp flags_interval(nil), do: {@flags_interval, []}

  defp flags_interval(n) when is_number(n) do
    {low, high} = @flags_intervals

    case trunc(min(high, max(low, n))) do
      ^n -> {n, []}
      used when used == n -> {used, []}
      used -> {used, ["flags_interval #{n} is outside #{low} to #{high}; using #{used}."]}
    end
  end

  defp flags_interval(value),
    do:
      {@flags_interval,
       ["flags_interval #{Text.describe(value)} isn't a number; using #{@flags_interval}."]}

  defp breadcrumbs(option) when option in [nil, true], do: {%{on: true, full_paths: false}, []}
  defp breadcrumbs(false), do: {%{on: false, full_paths: false}, []}

  defp breadcrumbs(option) do
    case if(is_map(option) or Keyword.keyword?(option), do: Map.new(option)) do
      %{full_paths: full?} = o when is_boolean(full?) and map_size(o) == 1 ->
        {%{on: true, full_paths: full?}, []}

      _other ->
        {%{on: true, full_paths: false},
         ["breadcrumbs must be true, false or [full_paths: true]; using the default."]}
    end
  end

  # a list of names, as text or atoms
  defp names(_option, nil), do: {[], []}

  defp names(option, list) when is_list(list) do
    kept =
      for name <- list,
          is_binary(name) or (is_atom(name) and name not in [nil, true, false]),
          text = name |> to_string() |> String.trim(),
          text != "",
          do: text

    if length(kept) == length(list),
      do: {kept, []},
      else: {kept, ["#{option} takes texts: the other items are left out."]}
  end

  defp names(option, _other), do: {[], ["#{option} must be a list of texts: none counts."]}

  # The region comes from the key: data doesn't change region. The option only checks, and warns if it
  # disagrees.
  defp region(nil, _key), do: []

  defp region(raw, key) do
    name = name(raw)

    cond do
      name == "" ->
        []

      name not in @regions ->
        [
          "the region #{Text.describe(name || raw)} doesn't exist (br, us or de); the key's applies, #{key.region}."
        ]

      name != key.region ->
        [
          "the key is from the region #{key.region}, not #{name}: the key's applies, because data doesn't change region."
        ]

      true ->
        []
    end
  end

  defp log_level(nil, env), do: {default_level(env), []}

  defp log_level(raw, env) do
    case level(name(raw)) do
      nil ->
        name = if(env == "production", do: "info", else: "debug")

        {default_level(env),
         [
           "log_level #{Text.describe(raw)} doesn't exist (debug, info, warn or error); using #{name}."
         ]}

      n ->
        {n, []}
    end
  end

  defp default_level("production"), do: 1
  defp default_level(_env), do: 0

  # `nil` when neither the variable nor the code says: then the tracing package's applies, or 1.
  defp sample_rate(nil), do: {nil, []}

  defp sample_rate(raw) do
    number =
      cond do
        is_number(raw) -> raw * 1.0
        is_binary(raw) -> parse_float(raw)
        true -> nil
      end

    case number do
      nil ->
        {1.0, ["sample_rate #{Text.describe(raw)} isn't a number between 0 and 1; using 1."]}

      n when n < 0 or n > 1 ->
        bound = min(1.0, max(0.0, n))
        {bound, ["sample_rate #{n} is outside 0 to 1; using #{bound}."]}

      n ->
        {n, []}
    end
  end

  defp parse_float(text) do
    case Float.parse(String.trim(text)) do
      {n, ""} -> n
      _other -> nil
    end
  end

  # The batch: the maximum items and bytes don't go past the default, and the interval stays between
  # 100 ms and 60 s. A value outside becomes the limit, with a warning.
  defp batch(nil), do: {Map.new(@batch), []}

  defp batch(option) do
    if is_map(option) or Keyword.keyword?(option) do
      pairs = if is_map(option), do: Map.to_list(option), else: option
      o = Map.new(pairs, fn {k, v} -> {to_string(k), v} end)
      unknown = Enum.sort(Map.keys(o) -- ~w(interval max_items max_bytes))
      unknown_note = if unknown != [], do: "ignored: #{Enum.join(unknown, ", ")}"

      {interval, interval_note} = bounded(o, :interval, 100, 60_000)
      {items, items_note} = bounded(o, :max_items, 1, @batch[:max_items])
      {bytes, bytes_note} = bounded(o, :max_bytes, 1024, @batch[:max_bytes])

      notes = Enum.reject([unknown_note, interval_note, items_note, bytes_note], &is_nil/1)
      warnings = if notes == [], do: [], else: ["batch: #{Enum.join(notes, "; ")}."]
      {%{interval: interval, max_items: items, max_bytes: bytes}, warnings}
    else
      {Map.new(@batch),
       ["batch must be a list (interval, max_items, max_bytes); using the default."]}
    end
  end

  # one batch setting within its limits: {value, warning or nil}
  defp bounded(o, name, low, high) do
    case o[Atom.to_string(name)] do
      nil -> {@batch[name], nil}
      n when not is_number(n) -> not_a_number(name, n)
      n when n < low -> {low, "#{name} #{n} is outside #{low} to #{high}, using #{low}"}
      n when n > high -> {high, "#{name} #{n} is outside #{low} to #{high}, using #{high}"}
      n -> {trunc(n), nil}
    end
  end

  defp not_a_number(name, value),
    do: {@batch[name], "#{name} #{Text.describe(value)} isn't a number, using #{@batch[name]}"}

  defp enabled?(o) do
    case env("FITA_ENABLED") do
      value when value in ["false", "0", "no", "off"] -> false
      value when value in ["true", "1", "yes", "on"] -> true
      _unset -> o[:enabled] != false
    end
  end

  defp key(o) do
    case Keys.parse(env("FITA_KEY") || option_key(o[:key])) do
      {:ok, key} ->
        # from here on, the plain key no longer travels through the SDK
        {:ok, Keys.seal(key)}

      {:error, reason} ->
        {:error, :key, "#{reason}: the SDK won't start. Set FITA_KEY to the project's secret key."}
    end
  end

  defp option_key(sealed) when is_function(sealed, 0), do: sealed.()
  defp option_key(value), do: value

  defp host(o, key) do
    case env("FITA_HOST") || o[:host] do
      nil ->
        {:ok, Keys.region_host(key.region)}

      raw ->
        case Keys.safe_host(raw) do
          nil ->
            {:error, :host,
             "the host must be HTTPS (HTTP only for localhost): the key can't cross the network unencrypted. The SDK won't start."}

          host ->
            {:ok, host}
        end
    end
  end

  defp before_send(fun) when is_function(fun, 1), do: fun

  defp before_send({module, function}) when is_atom(module) and is_atom(function),
    do: fn item -> apply(module, function, [item]) end

  defp before_send(_other), do: nil

  defp positive(n, _default) when is_number(n) and n > 0, do: trunc(n)
  defp positive(_n, default), do: default

  # The text of the variable, or of the option: {text or nil, warnings}.
  defp text(variable, o, name), do: text(name, env(variable) || o[name])

  defp text(_name, nil), do: {nil, []}
  # the two Mix names that Fita calls something else
  defp text(:env, :dev), do: {"development", []}
  defp text(:env, :prod), do: {"production", []}

  defp text(name, value) do
    case to_text(value) do
      nil -> {nil, ["#{name} #{Text.describe(value)} isn't text; using the default."]}
      text -> {if(String.trim(text) != "", do: text), []}
    end
  end

  defp name(value) do
    with text when is_binary(text) <- to_text(value), do: text |> String.trim() |> String.downcase()
  end

  # what has no text (a tuple, a map) becomes nil, with the caller's warning
  defp to_text(value) do
    to_string(value)
  catch
    _kind, _reason -> nil
  end

  @doc "The environment variable, trimmed, or `nil` if empty."
  def env(name) do
    case System.get_env(name) do
      nil -> nil
      value -> if String.trim(value) == "", do: nil, else: String.trim(value)
    end
  end

  defp discover_service do
    cond do
      name = env("RELEASE_NAME") -> name
      app = mix_app() -> Atom.to_string(app)
      true -> "elixir"
    end
  end

  # Outside a release, Mix says which app the project is.
  defp mix_app do
    if Code.ensure_loaded?(Mix.Project) and function_exported?(Mix.Project, :config, 0),
      do: Mix.Project.config()[:app]
  catch
    # in a standalone script, Mix isn't up, and asking it is an exit, not an error
    _kind, _reason -> nil
  end

  defp discover_release, do: Enum.find_value(@release_vars, &env/1)

  # the variable (true or false) wins over the code
  defp switch(variable, code) do
    case env(variable) && String.downcase(env(variable)) do
      yes when yes in ~w(true 1 on yes) -> true
      no when no in ~w(false 0 off no) -> false
      _none -> code
    end
  end
end
