defmodule HobDev.Push.BuildTest do
  use ExUnit.Case, async: true

  alias HobDev.Push.Build

  # This repository is the project. Two others are in `Mix.Tasks.Hob.PushTest`.
  test "names the app, what may be replaced, and every other dependency by its lock" do
    {:ok, build} = Build.current(nil)
    assert build.app == "hob_dev"
    assert build.project == :crypto.hash(:sha256, File.read!("mix.exs"))
    assert is_map_key(build.dirs, "hob_dev") and not is_map_key(build.dirs, "phoenix")

    # Only what runs with the app, and with a hash that is its own.
    refute is_map_key(build.deps, "credo")
    [phoenix, plug] = for name <- ["phoenix", "plug"], do: Map.fetch!(build.deps, name)
    assert phoenix != plug
    refute <<0::256>> in [phoenix, plug]

    {:ok, %{"hob_dev" => modules}} =
      Build.read(%{build | dirs: Map.take(build.dirs, ["hob_dev"])})

    assert is_map_key(modules, "Elixir.HobDev.Push.Build")
  end

  test "a folder that can't be read is an error that names it" do
    assert Build.read(%Build{dirs: %{"a" => "/nonexistent"}}) ==
             {:error, {"/nonexistent", :enoent}}
  end
end
