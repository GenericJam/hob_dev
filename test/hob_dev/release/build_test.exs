defmodule HobDev.Release.BuildTest do
  # Changes the working directory.
  use ExUnit.Case, async: false

  import HobDev.Release.TestSupport, only: [write_tree!: 2]
  import HobDev.TestSupport.Files, only: [no_links: 0]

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

  defp run(root) do
    project = [app: :notes, version: "1.0.0", build_path: Path.join(root, "_build")]
    File.cd!(root, fn -> Build.run(project, Path.join(root, "release")) end)
  end

  @tag skip: no_links()
  test "a link where production is built is refused, and what it leads to stays",
       %{tmp_dir: root} do
    precious = Path.join(root, "elsewhere/lib/notes/precious")

    for {link, target} <- [{"_build/prod/lib", "elsewhere/lib"}, {"_build/prod", "elsewhere"}] do
      write_tree!(root, %{"elsewhere/lib/notes/precious" => "", "_build/.keep" => ""})
      link = Path.join(root, link)
      File.mkdir_p!(Path.dirname(link))
      File.ln_s!(Path.join(root, target), link)

      assert {:error, sentence} = run(root)
      assert sentence =~ "#{link} is a link"
      assert File.exists?(precious)
      File.rm_rf!(Path.join(root, "_build"))
    end
  end

  test "a file where production is built is a sentence, not a crash", %{tmp_dir: root} do
    for path <- ["_build/prod/lib", "_build/prod", "_build"] do
      write_tree!(root, %{path => "mine"})
      assert {:error, sentence} = run(root)
      assert sentence =~ "_build"
      refute sentence =~ "mix release failed"
      assert File.read!(Path.join(root, path)) == "mine"
      File.rm_rf!(Path.join(root, "_build"))
    end
  end
end
