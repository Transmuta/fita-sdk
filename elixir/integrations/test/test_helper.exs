# Ecto needs a real database: FITA_SDK_TEST_DATABASE_URL, in a database of these tests' own (created here
# if it doesn't exist). Without it, the Ecto tests are left out and the rest runs.
alias FitaShIntegrations.Repo

exclude =
  case System.get_env("FITA_SDK_TEST_DATABASE_URL") do
    url when is_binary(url) and url != "" ->
      _ = Repo.__adapter__().storage_up(Repo.config())
      {:ok, _} = Repo.start_link()
      Repo.query!("CREATE TABLE IF NOT EXISTS orders (id serial PRIMARY KEY, customer text)")
      Repo.query!("INSERT INTO orders (id, customer) VALUES (1, 'ana') ON CONFLICT DO NOTHING")
      []

    _unset ->
      IO.puts("FITA_SDK_TEST_DATABASE_URL isn't set: the Ecto tests are left out.")
      [:postgres]
  end

{:ok, _} = FitaShIntegrations.Endpoint.start_link()
ExUnit.start(exclude: exclude)
