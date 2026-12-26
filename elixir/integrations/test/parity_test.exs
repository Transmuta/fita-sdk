defmodule FitaShIntegrations.ParityTest do
  @moduledoc """
  What only the real libraries can prove: what a Postgres error carries, Req and Tesla as breadcrumbs and with the
  `traceparent`, and a job that Oban stores and runs in the trace of who queued it.
  """
  use FitaSh.Case, async: false

  import Ecto.Query

  alias FitaSh.Tracing.Oban, as: Jobs
  alias FitaSh.Tracing.Req, as: TraceReq
  alias FitaShIntegrations.{ChargeWorker, Customer, Endpoint, Repo}

  require OpenTelemetry.Tracer, as: Tracer

  @ana "ana.row@example.com"

  setup %{fake: fake} do
    :ets.delete_all_objects(:fita_sh_tracing_waiting)
    {:ok, {_ip, port}} = Endpoint.server_info(:http)
    %{base: "http://127.0.0.1:#{port}", fake: fake}
  end

  defp errors(fake) do
    assert FitaSh.flush(3000)
    Enum.map(FakeFita.requests(fake, "/api/1/envelope/"), &envelope_event/1)
  end

  defp bodies(fake),
    do: fake |> FakeFita.requests() |> Enum.map_join("\n", & &1.body)

  defp spans(fake) do
    assert FitaSh.flush(3000)

    fake
    |> FakeFita.requests("/v1/traces")
    |> Enum.flat_map(&JSON.decode!(&1.body)["resourceSpans"])
    |> Enum.flat_map(fn rs -> Enum.flat_map(rs["scopeSpans"], & &1["spans"]) end)
  end

  describe "an error of the database" do
    @describetag :postgres

    setup do
      Repo.query!("DROP TABLE IF EXISTS sdk_customers")

      Repo.query!("""
      CREATE TABLE sdk_customers (
        id serial PRIMARY KEY, email text NOT NULL UNIQUE,
        age int CONSTRAINT adult CHECK (age >= 18), parent_id int REFERENCES sdk_customers(id))
      """)

      Repo.insert!(%Customer{email: @ana, age: 30})
      :ok
    end

    test "goes with the code and the names, and never with the row, the query or its values", %{
      fake: fake
    } do
      start(fake)
      query = from(c in Customer, where: c.email == ^@ana)

      cases = [
        fn -> Repo.query!("INSERT INTO sdk_customers (email) VALUES ('#{@ana}')") end,
        fn -> Repo.query!("INSERT INTO sdk_customers (email) VALUES ($1)", [@ana]) end,
        fn ->
          Repo.query!("INSERT INTO sdk_customers (email, age) VALUES ($1, 3)", ["other." <> @ana])
        end,
        fn -> Repo.query!("INSERT INTO sdk_customers (email, age) VALUES (null, 30)") end,
        fn ->
          Repo.query!("INSERT INTO sdk_customers (email, parent_id) VALUES ('x#{@ana}', 987654)")
        end,
        fn -> Repo.query!("SELECT '#{@ana}'::int") end,
        fn -> Repo.query!("SELECT nothing FROM sdk_customers WHERE email = '#{@ana}'") end,
        fn -> Repo.query!("SELECT $1::int", [@ana]) end,
        fn -> Repo.insert!(%Customer{email: @ana}) end,
        fn -> Repo.insert_all(Customer, [%{email: @ana}]) end,
        fn -> Repo.insert_all(Customer, [%{email: %{is: @ana}}]) end,
        fn -> Repo.get!(Customer, @ana) end,
        fn -> Repo.one!(from(c in query, where: c.age == 1)) end,
        fn -> Repo.update!(Ecto.Changeset.change(%Customer{id: 99, email: @ana}, age: 40)) end,
        fn ->
          Repo.insert!(
            %Customer{}
            |> Ecto.Changeset.change(email: @ana)
            |> Ecto.Changeset.add_error(:age, "no")
          )
        end
      ]

      for fun <- cases do
        Tracer.with_span "request", %{} do
          try do
            fun.()
            flunk("it should have failed")
          rescue
            # however it is written: the event, a log's fields, the text of the log, `inspect`
            error ->
              FitaSh.capture_error(error, %{}, stacktrace: __STACKTRACE__)
              FitaSh.error("refused", error)
              require Logger
              Logger.error(Exception.format(:error, error, __STACKTRACE__))
              if is_struct(error, Postgrex.Error), do: Logger.error("as a term: #{inspect(error)}")
          end
        end
      end

      events = errors(fake)
      assert length(events) == length(cases)
      text = bodies(fake)

      codes =
        events
        |> Enum.map(& &1["extra"]["error.code"])
        |> Enum.reject(&is_nil/1)
        |> Enum.frequencies()

      assert %{"23505" => 3, "23514" => 1, "23502" => 1, "23503" => 1, "22P02" => 1, "42703" => 1} =
               codes

      unique = Enum.find(events, &(&1["extra"]["error.code"] == "23505"))

      assert %{
               "error.table" => "sdk_customers",
               "error.constraint" => "sdk_customers_email_key",
               "error.schema" => "public",
               "error.severity" => "ERROR"
             } = unique["extra"]

      by_changeset =
        Enum.find(events, &(hd(&1["exception"]["values"])["type"] == "Ecto.ConstraintError"))

      assert by_changeset["extra"]["error.constraint"] == "sdk_customers_email_key"

      events_of_spans = for span <- spans(fake), event <- span["events"], do: inspect(event)
      refute Enum.any?(events_of_spans, &(&1 =~ @ana))
      for line <- String.split(text, "\\n"), do: refute(line =~ @ana, line)
    end
  end

  describe "the calls of Req and Tesla" do
    test "are steps of the request, with the status, and the traceparent goes only to the targets",
         %{
           fake: fake
         } do
      start(fake, trace_propagation_targets: ["127.0.0.1"])
      FakeFita.respond(fake, "/gone", {404, [], ""})

      FakeFita.respond(
        fake,
        "/away",
        {302, [{"location", String.replace(fake.url, "127.0.0.1", "localhost") <> "/landed"}], ""}
      )

      req = [base_url: fake.url, retry: false] |> Req.new() |> TraceReq.attach()

      tesla =
        Tesla.client(
          [{Tesla.Middleware.BaseUrl, fake.url}, Tesla.Middleware.Telemetry, FitaSh.Tracing.Tesla],
          Tesla.Adapter.Httpc
        )

      FitaSh.with_user("u1", fn ->
        Tracer.with_span "request", %{kind: :server} do
          Req.get!(req, url: "/gone?token=x")
          Req.get!(req, url: "/away")
          Req.get!(req, url: "/kept", headers: [{"traceparent", "the-app's"}])
          Tesla.get!(tesla, "/tesla/#{@ana}")
          Req.get!(String.replace(fake.url, "127.0.0.1", "localhost") <> "/plain", retry: false)
          assert {:error, _} = Req.get("http://127.0.0.1:1/refused", retry: false)
          FitaSh.capture_error(%RuntimeError{message: "x"})
        end
      end)

      assert [%{"breadcrumbs" => %{"values" => steps}}] = errors(fake)

      assert Enum.map(
               steps,
               &{&1["data"]["url"] |> URI.parse() |> Map.get(:path), &1["data"]["status_code"]}
             ) == [
               {"/gone", 404},
               {"/away", 302},
               {"/landed", 200},
               {"/kept", 200},
               {"/tesla/[redacted]", 200},
               {"/plain", 200},
               {"/refused", nil}
             ]

      header = fn path -> hd(FakeFita.requests(fake, path)).headers["traceparent"] end
      request = Enum.find(spans(fake), &(&1["name"] == "request"))
      assert header.("/gone") == "00-#{request["traceId"]}-#{request["spanId"]}-01"
      assert header.("/away") =~ request["traceId"]
      # another address: the redirect loses it
      assert header.("/landed") == nil
      assert header.("/kept") == "the-app's"
      assert header.("/tesla") =~ request["traceId"]
      assert header.("/plain") == nil
    end
  end

  describe "a job stored by Oban" do
    @describetag :postgres

    test "runs in the trace of the request that queued it, with or without its meta", %{fake: fake} do
      Ecto.Migrator.run(Repo, [{1, FitaShIntegrations.ObanTables}], :up, all: true, log: false)
      Repo.query!("DELETE FROM oban_jobs")
      start(fake)

      {:ok, _} =
        start_supervised(
          {Oban,
           repo: Repo,
           queues: [charges: 2],
           plugins: false,
           notifier: Oban.Notifiers.PG,
           stage_interval: 100}
        )

      trace_id =
        Tracer.with_span "request", %{kind: :server} do
          {:ok, _} = Oban.insert(ChargeWorker.new(%{}))
          [_, _] = Oban.insert_all([ChargeWorker.new(%{}), ChargeWorker.new(%{})])

          {:ok, job} =
            %{mode: "crash"}
            |> ChargeWorker.new(max_attempts: 1)
            |> Jobs.trace()
            |> Oban.insert()

          assert %{"traceparent" => _} = Repo.get!(Oban.Job, job.id).meta
          elem(FitaSh.Tracing.current(), 0)
        end

      done = fn ->
        Repo.aggregate(from(j in Oban.Job, where: j.state in ["completed", "discarded"]), :count)
      end

      assert Enum.any?(1..100, fn _ -> done.() == 4 || (Process.sleep(50) && false) end)
      Process.sleep(100)
      jobs = Enum.filter(spans(fake), &(&1["kind"] == 5))
      assert length(jobs) == 4
      assert Enum.all?(jobs, &(&1["traceId"] == trace_id))
      assert [%{"contexts" => %{"trace" => %{"trace_id" => ^trace_id}}}] = errors(fake)
    end
  end
end

defmodule FitaShIntegrations.ObanTables do
  @moduledoc false
  use Ecto.Migration
  def up, do: Oban.Migration.up()
  def down, do: Oban.Migration.down()
end
