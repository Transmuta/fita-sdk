defmodule FitaSh.Plug do
  @moduledoc """
  Phoenix's logged-in user becomes the user of the request: the logs, errors, flags and trace from then on
  carry that user, as inside `FitaSh.with_user/2`. Only the id, never the name or the email.

      # lib/my_app_web/router.ex, after whatever puts the user in the connection
      pipeline :browser do
        # ...
        plug :fetch_current_scope_for_user
        plug FitaSh.Plug
      end

  Reads `current_scope.user.id` (today's `phx.gen.auth`) or `current_user.id` (the earlier one) from the
  `assigns`. The code's `FitaSh.with_user/2` wins over it. Turn it off with `plug FitaSh.Plug, user:
  false`, or in the whole app with `config :fita_sh, capture_user: false`.

  It doesn't depend on Plug: it is a module with `init/1` and `call/2`, which only reads the connection's
  `assigns` and returns it unchanged. The user lasts until the end of the request: the SDK forgets it at
  the start and at the end of each one, because Bandit's process serves the next request of the same
  connection, which can be another user's. Without that cleanup attached (without `:telemetry`), the plug
  sets no user.
  """

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, opts) do
    if Keyword.get(List.wrap(opts), :user, true) != false and FitaSh.Integrations.boundaries?() do
      FitaSh.Guard.run(:plug, :ok, fn -> FitaSh.Integrations.put_user(conn.assigns) end)
    end

    conn
  catch
    _kind, _reason -> conn
  end
end
