defmodule HobDev.Release.BuildTest do
  # Changes the working directory.
  use ExUnit.Case, async: false

  import HobDev.Release.TestSupport, only: [write_tree!: 2]

  alias HobDev.Release.Build

  @moduletag :tmp_dir

  test "deletes the app's earlier build and nothing else, whatever the app is called",
       %{tmp_dir: root} do
    files = %{"lib/notes/old" => "", "lib/other/kept" => "", "notes/kept" => ""}
    production = Path.join(root, "_build/prod")

    for {name, deleted} <- [
          {:notes, ["lib/notes/old"]},
          {:"../notes", []},
          {:"other/../../notes", []},
          {:.., []},
          {:., []},
          {:"", []}
        ] do
      File.rm_rf!(production)
      write_tree!(production, files)
      build = [build_path: Path.join(root, "_build"), build_per_environment: true]
      project = [app: name, version: "1.0.0"] ++ build

      # There is no mix.exs here, so it ends after the deleting.
      assert {:error, sentence} =
               File.cd!(root, fn -> Build.run(project, Path.join(root, "release")) end)

      assert sentence =~ "mix release failed"
      gone = for {path, _} <- files, not File.exists?(Path.join(production, path)), do: path
      assert gone == deleted, inspect(name)
    end
  end
end
