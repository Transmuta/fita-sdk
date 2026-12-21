defmodule FitaSh.ReleaseTest do
  @moduledoc """
  The deploy's version. Without one, the SDK warns once and sends none: the project's fixed version (`RELEASE_VSN`,
  which a Mix release always has) looked real and never changed, and Fita couldn't tell which deploy an error
  started in.
  """
  use FitaSh.Case, async: false

  alias FitaSh.Config

  @release_vars ~w(RENDER_GIT_COMMIT RAILWAY_GIT_COMMIT_SHA HEROKU_SLUG_COMMIT SOURCE_VERSION
                   GITHUB_SHA CI_COMMIT_SHA FLY_IMAGE_REF RELEASE_VSN FITA_RELEASE)

  setup do
    found = for name <- @release_vars, value = System.get_env(name), do: {name, value}
    Enum.each(@release_vars, &System.delete_env/1)
    on_exit(fn -> System.put_env(found) end)
  end

  defp release_warnings, do: Enum.filter(warnings(), &(&1 =~ "FITA_RELEASE"))

  test "the version of the Mix release (RELEASE_VSN) isn't the deploy's" do
    System.put_env("RELEASE_VSN", "0.1.0")
    assert {:ok, %{release: nil}, _} = Config.resolve(key: "fita_br_sec_test1234567890")
  end

  test "the commit the platform reports still is" do
    System.put_env("FLY_IMAGE_REF", "registry.fly.io/app:deployment-01")

    assert {:ok, %{release: "registry.fly.io/app:deployment-01"}, _} =
             Config.resolve(key: "fita_br_sec_test1234567890")
  end

  test "without one, warns once, saying how to set it in Kubernetes, and sends no version", %{
    fake: fake
  } do
    start(fake, release: nil)
    FitaSh.info("a")
    FitaSh.info("b")
    assert FitaSh.flush(3000)
    assert [warning] = release_warnings()
    assert warning =~ "Kubernetes"
    assert Enum.all?(items(FakeFita.requests(fake, "/v1/logs")), &(not Map.has_key?(&1, "release")))
  end

  test "with FITA_RELEASE, the option or the platform's commit, there is no warning", %{fake: fake} do
    start(fake, release: "9f3c2ab")
    assert release_warnings() == []
    FitaSh.close(500)
    reset()
    System.put_env("GITHUB_SHA", "abc")
    start(fake, release: nil)
    assert release_warnings() == []
  end

  test "in development (nothing goes out) there is no warning", %{fake: fake} do
    start(fake, release: nil, env: :dev)
    assert release_warnings() == []
  end
end
