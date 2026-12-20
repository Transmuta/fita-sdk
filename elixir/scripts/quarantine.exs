# The dependency quarantine: no version locked in a mix.lock can have been published on Hex less than
# 7 days ago. A version that is too new hasn't had time to be examined by anyone, and that is how a
# compromised package gets in.
#
#   elixir scripts/quarantine.exs fita_sh_tracing/mix.lock e2e/mix.lock
#
# Exits with 1 and lists what is too new.
#
#   elixir scripts/quarantine.exs --newest opentelemetry "~> 1.7"
#
# Prints the newest version of the package within the range that is already out of quarantine (no
# pre-releases and no retired ones): the one CI uses to test the top of the range.
Application.ensure_all_started([:inets, :ssl])

days = 7
cutoff = DateTime.add(DateTime.utc_now(), -days * 86_400)

ssl = [
  verify: :verify_peer,
  cacerts: :public_key.cacerts_get(),
  customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
]

published = fn name, version ->
  url = ~c"https://hex.pm/api/packages/#{name}/releases/#{version}"

  case :httpc.request(:get, {url, [{~c"user-agent", ~c"fita-sdk-ci"}]}, [ssl: ssl, timeout: 15_000], body_format: :binary) do
    {:ok, {{_, 200, _}, _, body}} ->
      {:ok, at, _} = body |> JSON.decode!() |> Map.fetch!("inserted_at") |> DateTime.from_iso8601()
      at

    other ->
      raise "could not read #{name} #{version} on Hex: #{inspect(other, limit: 5)}"
  end
end

http_get = fn url ->
  case :httpc.request(:get, {url, [{~c"user-agent", ~c"fita-sdk-ci"}]}, [ssl: ssl, timeout: 15_000], body_format: :binary) do
    {:ok, {{_, 200, _}, _, body}} -> JSON.decode!(body)
    other -> raise "could not read #{url} on Hex: #{inspect(other, limit: 5)}"
  end
end

case System.argv() do
  ["--newest", package, requirement] ->
    %{"releases" => releases} = http_get.(~c"https://hex.pm/api/packages/#{package}")

    newest =
      releases
      |> Enum.filter(fn %{"version" => version, "inserted_at" => inserted} ->
        {:ok, at, _} = DateTime.from_iso8601(inserted)
        Version.match?(version, requirement) and DateTime.compare(at, cutoff) != :gt
      end)
      |> Enum.reject(&(&1["retirement"] || http_get.(String.to_charlist(&1["url"]))["retirement"]))
      |> Enum.map(& &1["version"])
      |> Enum.max_by(&Version.parse!/1, Version, fn -> nil end)

    if newest, do: IO.puts(newest), else: raise("no version of #{package} #{requirement} out of quarantine")
    System.halt(0)

  _locks ->
    :ok
end

read_lock = fn path ->
  {:ok, quoted} = path |> File.read!() |> Code.string_to_quoted(emit_warnings: false)
  {locked, _binding} = Code.eval_quoted(quoted)
  locked
end

problems =
  for lock <- System.argv(),
      {_name, {:hex, package, version, _, _, _, "hexpm", _}} <- read_lock.(lock) do
    at = published.(package, version)
    IO.puts("#{lock}: #{package} #{version}, published on #{Date.to_iso8601(DateTime.to_date(at))}")
    if DateTime.compare(at, cutoff) == :gt, do: "#{package} #{version} (#{lock})"
  end
  |> Enum.reject(&is_nil/1)

if problems == [] do
  IO.puts("everything was published more than #{days} days ago.")
else
  IO.puts(:stderr, "published less than #{days} days ago:\n" <> Enum.map_join(problems, "\n", &"  #{&1}"))
  System.halt(1)
end
