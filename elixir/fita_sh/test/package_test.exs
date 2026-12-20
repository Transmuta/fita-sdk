defmodule FitaSh.PackageTest do
  @moduledoc "What the package promises from outside: no dependencies, the version and the name in the requests."
  use ExUnit.Case, async: true

  test "the main package has no dependencies at all" do
    assert Mix.Project.config()[:deps] == []
    apps = Application.spec(:fita_sh, :applications)
    optional = Application.spec(:fita_sh, :optional_applications)

    # :telemetry only comes in as optional: it starts earlier when the app has it, and without it nothing changes
    assert optional == [:telemetry]

    assert Enum.sort(apps -- optional) ==
             Enum.sort([:kernel, :stdlib, :elixir, :logger, :inets, :ssl, :public_key, :crypto])
  end

  test "the version starts at 0.1.0 and goes in the User-Agent and in the errors' sdk" do
    assert Mix.Project.config()[:version] == "0.1.0"
    assert FitaSh.Client.version() == "0.1.0"
    assert FitaSh.Client.user_agent() == "fita-sh-elixir/0.1.0"
  end
end
