defmodule FitaShIntegrations.Repo do
  @moduledoc "The repo of the Ecto test, in a database of its own."
  use Ecto.Repo, otp_app: :fita_sh_integrations, adapter: Ecto.Adapters.Postgres
end

defmodule FitaShIntegrations.Customer do
  @moduledoc "A table with everything a database refuses: a unique column, a check, a foreign key."
  use Ecto.Schema

  schema "sdk_customers" do
    field(:email, :string)
    field(:age, :integer)
    field(:parent_id, :integer)
  end
end

defmodule FitaShIntegrations.Accounts do
  @moduledoc "The user and the scope the way `phx.gen.auth` generates them."
  defmodule User do
    @moduledoc false
    defstruct [:id, :email, :name]
  end

  defmodule Scope do
    @moduledoc false
    defstruct [:user]
  end

  @doc "The logged-in user: in the test, it comes from the `x-user` header."
  def scope_for(nil), do: nil

  def scope_for(id),
    do: %Scope{user: %User{id: String.to_integer(id), email: "ana@example.com", name: "Ana"}}
end

defmodule FitaShIntegrations.ErrorHTML do
  @moduledoc false
  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)
end

defmodule FitaShIntegrations.OrderController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]

  require Logger

  alias FitaShIntegrations.Repo

  def show(conn, %{"id" => id}) do
    Logger.info("order opened", order: id)

    # the task the request waits for carries the user and the trace
    Task.async(fn -> Logger.info("order checked in the task") end) |> Task.await()
    Plug.Conn.send_resp(conn, 200, "order #{id}")
  end

  def code(conn, _params) do
    FitaSh.with_user("from-code", fn -> Logger.info("with the user from the code") end)
    Logger.info("back to the user of the request")
    Plug.Conn.send_resp(conn, 200, "ok")
  end

  def crash(_conn, _params), do: raise(ArgumentError, "the controller broke")

  # without a clause for what arrives: the FunctionClauseError carries the whole connection in its arguments
  def clause(conn, params), do: check(conn, params["only"])

  defp check(conn, "this"), do: Plug.Conn.send_resp(conn, 200, "ok")

  def query(conn, %{"external" => external}) do
    if Process.whereis(Repo) do
      import Ecto.Query
      id = 1
      Repo.all(from(p in "orders", where: p.id == ^id, select: p.customer))
      Task.async(fn -> Repo.query!("SELECT count(*) FROM orders") end) |> Task.await()
    end

    Req.get!(external <> "/external/req?token=must-not-leak&id=7", retry: false)

    Tesla.client([Tesla.Middleware.Telemetry], Tesla.Adapter.Httpc)
    |> Tesla.get!(external <> "/external/tesla", query: [token: "must-not-leak"])

    Plug.Conn.send_resp(conn, 200, "ok")
  end
end

defmodule FitaShIntegrations.DashboardLive do
  @moduledoc false
  use Phoenix.LiveView

  require Logger

  def on_mount(:default, _params, session, socket) do
    {:cont,
     Phoenix.Component.assign(
       socket,
       :current_scope,
       FitaShIntegrations.Accounts.scope_for(session["user"])
     )}
  end

  def mount(_params, _session, socket) do
    Logger.info("dashboard mounted")
    {:ok, Phoenix.Component.assign(socket, :total, 1)}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  def handle_event("add", _params, socket),
    do: {:noreply, Phoenix.Component.update(socket, :total, &(&1 + 1))}

  def render(assigns), do: ~H"<p>total {@total}</p>"
end

defmodule FitaShIntegrations.Router do
  @moduledoc false
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Plug.Conn

  pipeline :browser do
    plug(:fetch_session)
    plug(:fetch_current_scope_for_user)
    plug(FitaSh.Plug)
  end

  scope "/", FitaShIntegrations do
    pipe_through(:browser)

    get("/orders/:id", OrderController, :show)
    get("/code", OrderController, :code)
    get("/crash", OrderController, :crash)
    get("/clause", OrderController, :clause)
    get("/query", OrderController, :query)

    live_session :dashboard, on_mount: FitaShIntegrations.DashboardLive do
      live("/dashboard", DashboardLive)
    end
  end

  # what phx.gen.auth does, with the user from the header
  def fetch_current_scope_for_user(conn, _opts) do
    case get_req_header(conn, "x-user") do
      [id] ->
        conn
        |> put_session("user", id)
        |> assign(:current_scope, FitaShIntegrations.Accounts.scope_for(id))

      [] ->
        conn
        |> delete_session("user")
        |> assign(:current_scope, nil)
    end
  end
end

defmodule FitaShIntegrations.Endpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :fita_sh_integrations

  @session [store: :cookie, key: "_integrations", signing_salt: "integrations"]

  socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]])

  plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])
  plug(Plug.Parsers, parsers: [:urlencoded], pass: ["*/*"])
  plug(Plug.Session, @session)
  plug(FitaShIntegrations.Router)
end

defmodule FitaShIntegrations.ChargeWorker do
  @moduledoc false
  use Oban.Worker, queue: :charges, max_attempts: 3

  require Logger

  @impl true
  def perform(%Oban.Job{args: %{"mode" => "crash"}}), do: raise("the charge failed")
  def perform(%Oban.Job{args: %{"mode" => "error"}}), do: {:error, "the gateway refused"}
  def perform(%Oban.Job{args: %{"mode" => "discard"}}), do: {:discard, "no balance"}

  def perform(%Oban.Job{args: %{"mode" => "capture"}}) do
    raise "captured and raised again"
  rescue
    e ->
      FitaSh.capture_error(e, %{origin: "worker"}, stacktrace: __STACKTRACE__)
      reraise e, __STACKTRACE__
  end

  def perform(%Oban.Job{args: args}) do
    Logger.info("charged", cartao: args["cartao"])
    :ok
  end
end
