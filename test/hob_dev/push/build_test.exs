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

  test "what mix.exs has for another system is left out, with what it needs, and nothing else" do
    entry = fn needs ->
      needs = Enum.map(needs, &{&1, ">= 0.0.0", []})
      {:hex, :x, "1.0.0", "a", [:mix], needs, "hexpm", "b"}
    end

    lock = %{
      for_windows: entry.([:below, :shared]),
      below: entry.([:for_windows]),
      shared: entry.([]),
      only_tests: entry.([]),
      # Its line in mix.exs is gone. Mix doesn't take it out of the lock.
      removed: entry.([])
    }

    source = """
    [{:shared, "~> 1.0"}, {:only_tests, "~> 1.0", only: :test}] ++
      if windows?() do
        [{:for_windows, "~> 1.0"}, {:folder, path: "../folder"}, {:not_locked, "~> 1.0"}]
      end
    """

    left_out = Build.left_out(source, lock, [:shared, :only_tests])
    assert Enum.sort(Map.keys(left_out)) == ["below", "folder", "for_windows"]
    assert left_out["folder"] == <<0::256>>
    assert left_out["below"] != left_out["for_windows"]
  end

  test "a folder that can't be read is an error that names it" do
    assert Build.read(%Build{dirs: %{"a" => "/nonexistent"}}) ==
             {:error, {"/nonexistent", :enoent}}
  end
end
