defmodule FitaSh.LoggerHandler do
  @moduledoc """
  The log the app already writes: an Erlang `:logger` handler, which gets everything that goes through
  Elixir's `Logger` (and through `:logger`), in the process that wrote it. That is why the log carries
  the user of `FitaSh.with_user/2`, the flag variants and the active span, like those of `FitaSh.info/2`.

    * the `Logger` metadata (`Logger.metadata/1` and the call's) becomes fields, except the runtime's own
      (`pid`, `mfa`, `file`, `line`…);
    * the crash report (the process that went down, with `crash_reason`) also becomes an unhandled error
      in Errors, with the stacktrace;
    * the SDK's own warnings (the `[:fita_sh]` domain) and what happens inside the SDK don't come back
      here, and OTP's progress reports are left out, as in the default handler.

  `:logger` removes a handler that raises; this one swallows its own errors.
  """

  alias FitaSh.{Capture, Client, Errors, Guard, LogLine, Logs, Redact, Text}

  @internal [
    :time,
    :gl,
    :pid,
    :mfa,
    :file,
    :line,
    :domain,
    :report_cb,
    :error_logger,
    :crash_reason,
    :logger_formatter,
    :ansi_color,
    :application,
    :module,
    :function,
    :erl_level,
    :initial_call,
    :registered_name,
    :callers,
    :ancestors,
    :otel_trace_id,
    :otel_span_id,
    :otel_trace_flags,
    :otel_ctx,
    :fita_sh
  ]

  @doc false
  # :logger calls it when adding the handler
  def adding_handler(config), do: {:ok, config}

  @doc false
  def log(%{level: level, msg: msg, meta: meta}, _config) do
    if not Guard.inside?() and not skip?(meta) do
      Guard.run(:logger, :ok, fn ->
        capture_crash(meta)
        message = msg |> message(meta, level, Client.policy()) |> String.trim_trailing()
        send_log(msg, meta, message, level(level), Map.merge(report_fields(msg), fields(meta)))
      end)
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  # the text the app wrote alone as JSON, with its own message (`FitaSh.LogLine`); the Logger's metadata wins
  # over the line's fields
  defp send_log(msg, meta, message, level, fields) do
    case json_line(msg, meta, message, level) do
      {:ok, line} ->
        own = Map.new(fields, fn {key, value} -> {to_string(key), value} end)
        Logs.log(line.level, line.message, Map.merge(line.fields, own), "logger")

      :text ->
        Logs.log(level, message, fields, "logger")
    end
  end

  defp json_line({:string, _chardata}, meta, message, level)
       when not is_map_key(meta, :crash_reason),
       do: LogLine.read(message, level)

  defp json_line(_msg, _meta, _message, _level), do: :text

  defp skip?(%{domain: [:fita_sh | _]}), do: true
  defp skip?(%{domain: [:otp, :sasl | _]}), do: true
  defp skip?(%{fita_sh: true}), do: true
  defp skip?(_meta), do: false

  # a process crash is an error too, besides the log; `capture_crashes: false` leaves only the log
  defp capture_crash(%{crash_reason: reason}) do
    with %{capture_crashes: true} <- Client.config(),
         {error, stack} <- Errors.from_exit(reason),
         do: Capture.automatic(error, %{}, stack)
  end

  defp capture_crash(_meta), do: :ok

  defp level(level) when level in [:emergency, :alert, :critical, :error], do: :error
  defp level(:warning), do: :warn
  defp level(level) when level in [:notice, :info], do: :info
  defp level(_debug), do: :debug

  # The crash the HTTP server writes (Bandit, Cowboy) already comes as text, with the arguments of the
  # function and, in a FunctionClauseError, the whole connection (headers and cookies). The text is built
  # again from the reason of the crash, redacted.
  defp message({:string, _chardata}, %{crash_reason: {reason, stack}}, _level, policy)
       when is_list(stack) do
    {kind, reason} =
      case reason do
        {:nocatch, value} -> {:throw, value}
        other -> {:error, other}
      end

    Exception.format_banner(kind, Redact.scrub(reason, policy), []) <>
      "\n" <> Exception.format_stacktrace(Redact.scrub(stack, policy))
  catch
    _kind, _reason -> "(the crash couldn't be written)"
  end

  # The text the app wrote, as it wrote it.
  defp message({:string, chardata}, _meta, _level, _policy), do: Text.from_chardata(chardata)

  # The report (a map or a keyword list, the crash of a process, the GenServer that went down) is turned
  # into text here, from a copy without the value of the fields with a sensitive name: the text of
  # `Logger.info(%{senha: ...})`, the last message and the state of the GenServer don't carry the
  # password. What Elixir had already translated is translated again, from the copy.
  defp message({:report, report}, meta, level, policy) do
    {translated, report} = untranslated(report)
    clean = Redact.scrub(report, policy)
    text = if translated, do: retranslate(clean, level), else: by_callback(clean, meta)
    text || Text.describe(clean)
  end

  defp message({format, args}, _meta, _level, policy) when is_list(args),
    do: format(format, Redact.scrub(args, policy))

  defp message(other, _meta, _level, policy), do: other |> Redact.scrub(policy) |> Text.describe()

  # the text the owner of the report knows how to write (`:logger`'s `report_cb`), or `nil` without it
  defp by_callback(report, %{report_cb: callback}) when is_function(callback, 1) do
    {format, args} = callback.(report)
    format(format, args)
  catch
    _kind, _reason -> nil
  end

  defp by_callback(report, %{report_cb: callback}) when is_function(callback, 2) do
    %{depth: :unlimited, chars_limit: :unlimited, single_line: false}
    |> then(&callback.(report, &1))
    |> Text.from_chardata()
  catch
    _kind, _reason -> nil
  end

  defp by_callback(_report, _meta), do: nil

  defp untranslated(%{elixir_translation: _} = report),
    do: {true, Map.delete(report, :elixir_translation)}

  defp untranslated([{:elixir_translation, _} | report]), do: {true, report}
  defp untranslated(report), do: {false, report}

  # Elixir's translator, again, over the redacted copy.
  defp retranslate(report, level) do
    data =
      case report do
        %{label: label, report: inner} when map_size(report) == 2 -> {label, inner}
        other -> {:logger, other}
      end

    min_level = :logger.get_primary_config()[:level] || :info

    case Logger.Translator.translate(min_level, level, :report, data) do
      {:ok, chardata} -> Text.from_chardata(chardata)
      {:ok, chardata, _meta} -> Text.from_chardata(chardata)
      _none -> nil
    end
  catch
    _kind, _reason -> nil
  end

  defp format(format, args) do
    format |> :io_lib.format(args) |> Text.from_chardata()
  catch
    _kind, _reason -> Text.describe({format, args})
  end

  # The app's simple report (`Logger.info(%{event: "login", id: 7})`) also becomes fields; a crash and
  # OTP's reports don't.
  defp report_fields({:report, report}) do
    {translated, report} = untranslated(report)

    cond do
      translated -> %{}
      is_map(report) and not is_struct(report) and not is_map_key(report, :label) -> report
      is_list(report) and report != [] and Keyword.keyword?(report) -> Map.new(report)
      true -> %{}
    end
  end

  defp report_fields(_msg), do: %{}

  defp fields(meta), do: Map.drop(meta, @internal)
end
