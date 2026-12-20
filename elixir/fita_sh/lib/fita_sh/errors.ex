defmodule FitaSh.Errors do
  @moduledoc """
  The error in the Sentry format, which Fita's ingestion reads (`POST /api/<n>/envelope/`). Using their
  protocol, and not one of our own, is what lets the same server accept the Sentry SDKs and Fita's
  without two doors.

  Elixir's stacktrace goes from the newest call to the oldest; in Sentry, the order is the opposite, and
  the last frame is where it broke. No arguments, variables or source code: only file, line, module and
  function (with the arity).

  Elixir has no cause of an error in the exception itself. The convention here is the `:cause` field of
  the exception (`defexception [:message, :cause]`): when it holds another exception, the chain follows
  it, and `exception.values` goes from the deepest cause to the error the app saw, which comes last, with
  5 at most.
  """

  alias FitaSh.{Fields, Redact, Text}

  @max_frames 50
  @max_causes 5
  @runtime_apps [
    :elixir,
    :stdlib,
    :kernel,
    :logger,
    :mix,
    :iex,
    :ex_unit,
    :eex,
    :compiler,
    :fita_sh
  ]

  @type frame :: map()
  @type value :: %{required(String.t()) => term()}

  @doc """
  The chain of the error, from the deepest cause up to it, in Sentry's `exception.values` format. The
  stacktrace (`stacktrace`) is the one of the app's error; the causes go without one, because Elixir
  doesn't keep theirs.
  """
  @spec exception_values(term(), Exception.stacktrace() | nil, Redact.t() | nil) ::
          [value()]
  def exception_values(error, stacktrace \\ nil, policy \\ nil) do
    policy = policy || Redact.policy()

    error
    |> chain([])
    |> Enum.with_index()
    |> Enum.map(fn {exception, i} -> one(exception, if(i == 0, do: stacktrace), policy) end)
    |> Enum.reverse()
  end

  defp chain(_error, acc) when length(acc) >= @max_causes, do: Enum.reverse(acc)

  defp chain(error, acc) do
    exception = normalize(error)
    acc = [exception | acc]

    case Map.get(exception, :cause) do
      nil -> Enum.reverse(acc)
      cause -> if cause in acc, do: Enum.reverse(acc), else: chain(cause, acc)
    end
  end

  @doc "The error as an exception: a text becomes a `RuntimeError`, and the rest, what Erlang would give."
  @spec normalize(term()) :: Exception.t()
  def normalize(error) do
    cond do
      is_exception(error) -> error
      is_binary(error) -> RuntimeError.exception(error)
      true -> Exception.normalize(:error, error, [])
    end
  end

  @doc """
  The error and its stacktrace inside the reason a process went down with, as `:logger` and the monitor
  bring it, or `nil` if the reason isn't an error (a requested exit).
  """
  @spec from_exit(term()) :: {term(), Exception.stacktrace()} | nil
  def from_exit({{:nocatch, value}, stack}) when is_list(stack),
    do: {Exception.normalize(:throw, value, stack), stack}

  def from_exit({reason, stack}) when is_list(stack),
    do: {Exception.normalize(:error, reason, stack), stack}

  def from_exit(_other), do: nil

  defp one(exception, stacktrace, policy) do
    value = %{
      "type" => type(exception),
      # without the value of the fields with a sensitive name: the `MatchError` of `%{senha: "..."}` goes
      # out with `senha: "[redacted]"` in the text
      "value" => Redact.exception_message(exception, policy)
    }

    frames = frames(stacktrace)
    if frames == [], do: value, else: Map.put(value, "stacktrace", %{"frames" => frames})
  end

  defp type(%module{}), do: inspect(module)

  @doc "The frames of the stacktrace, from the oldest to the newest, without the arguments."
  @spec frames(Exception.stacktrace() | nil) :: [frame()]
  def frames(stacktrace) when is_list(stacktrace) do
    stacktrace
    |> Enum.take(@max_frames)
    |> Enum.flat_map(&frame/1)
    |> Enum.reverse()
  end

  def frames(_none), do: []

  defp frame({module, function, arity, location}) when is_atom(module) and is_atom(function) do
    frame = %{
      "module" => inspect(module),
      "function" => "#{inspect(module)}.#{function}/#{count(arity)}",
      "in_app" => known_in_app?(module)
    }

    [place(frame, location)]
  end

  defp frame({fun, arity, location}) when is_function(fun),
    do: [place(%{"function" => "fn/#{count(arity)}", "in_app" => true}, location)]

  defp frame(_other), do: []

  # in place of the arity, the stacktrace sometimes brings the arguments: of those, only the count
  defp count(args) when is_list(args), do: length(args)
  defp count(arity), do: arity

  defp place(frame, location) do
    frame
    |> Fields.put_if("filename", file_name(location[:file]))
    |> Fields.put_if("lineno", location[:line])
  end

  defp file_name(file) when is_list(file) and file != [], do: List.to_string(file)
  defp file_name(file) when is_binary(file) and file != "", do: file
  defp file_name(_none), do: nil

  # The app's code, and not Elixir's, Erlang's, a dependency's or this SDK's. The app is the applications
  # that no other loaded one lists as a dependency (the ones at the top).
  defp in_app?(module) do
    case :application.get_application(module) do
      {:ok, app} -> app not in @runtime_apps and not dependency?(app) and not otp?(module)
      :undefined -> not otp?(module)
    end
  end

  # Finding which application a module belongs to goes through all of them: the answer for each module is
  # kept (there are, at most, as many as the app has modules).
  defp known_in_app?(module) do
    key = {:in_app, module}

    case :ets.lookup_element(:fita_sh_state, key, 2, nil) do
      nil ->
        answer = in_app?(module)
        :ets.insert(:fita_sh_state, {key, answer})
        answer

      answer ->
        answer
    end
  rescue
    ArgumentError -> in_app?(module)
  end

  defp dependency?(app) do
    loaded = :application.loaded_applications()
    key = {__MODULE__, :dependencies, length(loaded)}

    deps =
      case :persistent_term.get(key, nil) do
        nil ->
          deps =
            for {name, _desc, _vsn} <- loaded,
                field <- [:applications, :included_applications, :optional_applications],
                dep <- List.wrap(Application.spec(name, field)),
                into: MapSet.new(),
                do: dep

          :persistent_term.put(key, deps)
          deps

        deps ->
          deps
      end

    MapSet.member?(deps, app)
  end

  defp otp?(module) do
    case :code.which(module) do
      path when is_list(path) -> List.starts_with?(path, :code.root_dir())
      _other -> false
    end
  end

  @doc "An event id: 32 hexadecimal letters, as Sentry asks."
  @spec event_id() :: String.t()
  def event_id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  @doc """
  The Sentry envelope with one event: header, item header and the event, one per line. The item's
  `length` is the size of the event in bytes (and not in characters).
  """
  @spec envelope(map(), map()) :: String.t()
  def envelope(%{} = event, sdk) do
    body = Text.encode!(event)

    header =
      Text.encode!(%{
        "event_id" => event["event_id"],
        "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "sdk" => sdk
      })

    item = Text.encode!(%{"type" => "event", "length" => byte_size(body)})
    header <> "\n" <> item <> "\n" <> body <> "\n"
  end
end
