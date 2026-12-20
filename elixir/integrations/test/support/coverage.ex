defmodule FitaShIntegrations.Coverage do
  @moduledoc """
  The coverage measure of these tests (`mix test --cover`): it looks at the SDK's two packages, which are
  dependencies here, and keeps the result in each one's `cover/` folder, for `mix test.coverage` there to
  add it to that of its own tests (`scripts/coverage.sh`).
  """

  # it comes with Erlang, and is only loaded in here
  @compile {:no_warn_undefined, :cover}

  @packages [:fita_sh, :fita_sh_tracing]

  @doc false
  # called by `mix test` before the applications start; the function it returns runs at the end
  def start(_compile_path, _opts) do
    Mix.ensure_application!(:tools)
    {:ok, _pid} = :cover.start()
    :cover.local_only()

    for package <- @packages do
      ebin = package |> Application.app_dir("ebin") |> String.to_charlist()
      true = Enum.all?(:cover.compile_beam_directory(ebin), &match?({:ok, _module}, &1))
    end

    fn ->
      for package <- @packages do
        output = Path.join(["..", Atom.to_string(package), "cover"])
        File.mkdir_p!(output)
        :ok = :cover.export(~c"#{output}/integrations.coverdata")
      end
    end
  end
end
