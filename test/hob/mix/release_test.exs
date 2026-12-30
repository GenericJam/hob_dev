defmodule Mix.Tasks.Hob.ReleaseTest do
  # Runs the task as an author does, in a VM of its own, on a small app. The app has no
  # dependencies: this repository's compiled modules are put on the path in :dev, as hob_dev would
  # be, and the production build doesn't get them.
  use ExUnit.Case, async: false

  import HobDev.Release.TestSupport, only: [write_tree!: 2]

  @moduletag :tmp_dir
  @moduletag timeout: 300_000

  if :os.type() != {:unix, :linux} do
    @moduletag skip: "makes real packages, which needs the Linux packager's tools"
  end

  @id "com.example.sample-notes"

  @identity """
  defmodule SampleNotes do
    @behaviour Hob.Application
    @impl true
    def mount(_args), do: {:ok, []}
    @impl true
    def identity, do: Hob.Application.Identity.new!(id: "#{@id}", name: "Sample Notes")
  end
  """

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "sample_notes")
    write_tree!(root, %{"mix.exs" => mix_exs("1.0.0"), "lib/sample_notes.ex" => @identity})
    {:ok, root: root}
  end

  defp mix_exs(version) do
    """
    defmodule SampleNotes.MixProject do
      use Mix.Project

      # Mix would take this repository's modules off the path, as no dependency has them.
      def project, do: [app: :sample_notes, version: "#{version}", prune_code_paths: false]
      def application, do: [extra_applications: [:logger]]
    end
    """
  end

  defp complete(root) do
    write_tree!(root, %{
      "hob.exs" => """
      import Config
      config :hob_dev, publisher: "Example Co <hello@example.com>", categories: ["Office"]
      """,
      "priv/branding/icon.png" => "png",
      "priv/branding/generated/hicolor/48x48/apps/#{@id}.png" => "png"
    })
  end

  defp hob_release(root, args \\ [], path \\ System.get_env("PATH")) do
    modules = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/{hob,hob_dev}/ebin"))
    elixir = Path.expand("../../bin", Application.app_dir(:elixir))
    home = Path.join(Path.dirname(root), "home")
    xdg = for {"XDG_" <> _rest = name, _value} <- System.get_env(), do: {name, nil}

    System.cmd(
      Path.join(elixir, "elixir"),
      Enum.flat_map(modules, &["-pa", &1]) ++ [Path.join(elixir, "mix"), "hob.release"] ++ args,
      cd: root,
      env: [{"MIX_ENV", "dev"}, {"HOME", home}, {"PATH", path} | xdg],
      stderr_to_stdout: true
    )
  end

  defp packages(root), do: root |> Path.join("dist/*") |> Path.wildcard(match_dot: true)

  test "one report has everything that is missing, and nothing is built", %{root: root} do
    write_tree!(root, %{
      "lib/sample_notes.ex" => "defmodule SampleNotes, do: nil",
      "hob.exs" => "import Config\nconfig :hob_dev, publishr: \"Me\", linux: [max_glibc: \"new\"]"
    })

    for args <- [["--check"], []] do
      assert {output, 1} = hob_release(root, args)

      for said <- [
            "No module that uses Hob.Application says what the app is called",
            "hob.exs names no publisher",
            "unknown option :publishr",
            "max_glibc must be a version",
            "priv/branding/icon.png is missing",
            "Nothing was built"
          ],
          do: assert(output =~ said)

      refute File.exists?(Path.join(root, "_build/prod"))
      refute File.exists?(Path.join(root, "dist"))
    end
  end

  test "an app that doesn't compile is one of the problems", %{root: root} do
    write_tree!(root, %{"lib/broken.ex" => "defmodule Broken do"})
    assert {output, 1} = hob_release(root, ["--check"])
    assert output =~ "The app doesn't compile"
    assert output =~ "There is no hob.exs"
    refute output =~ "No module that uses Hob.Application"
  end

  test "--check builds nothing when all is there", %{root: root} do
    complete(root)
    assert {output, 0} = hob_release(root, ["--check"])
    assert output =~ "Sample Notes 1.0.0 (#{@id}), for Linux"
    refute File.exists?(Path.join(root, "_build/prod"))
    refute File.exists?(Path.join(root, "dist"))
  end

  test "it packages for this system only, and says why", %{root: root} do
    assert {output, 1} = hob_release(root, ["--target", "macos"])
    assert output =~ "usage: mix hob.release [--check]"
    assert output =~ "a release carries that system's Erlang"
  end

  test "makes both packages, and nothing of an earlier build gets into the next", %{root: root} do
    complete(root)

    write_tree!(root, %{
      "priv/old.txt" => "",
      "lib/old.ex" => "defmodule SampleNotes.Old, do: nil"
    })

    assert {output, 0} = hob_release(root)
    assert [deb, tarball] = root |> packages() |> Enum.sort()
    assert deb =~ "sample-notes_1.0.0_" and tarball =~ "sample_notes-1.0.0-linux-"

    # Checked with something that isn't ours.
    {sums, 0} = System.cmd("sha256sum", [deb, tarball])
    for line <- String.split(sums, "\n", trim: true), do: assert(output =~ hd(String.split(line)))
    assert output =~ "Not checked:"

    files = contents(tarball)
    assert Enum.any?(files, &(&1 =~ "sample_notes-1.0.0/priv/old.txt"))
    assert Enum.any?(files, &(&1 =~ "Elixir.SampleNotes.Old.beam"))
    refute Enum.any?(files, &(&1 =~ "hob_dev"))

    # As Mix leaves it where it can't make links: a copy.
    priv = Path.join(root, "_build/prod/lib/sample_notes/priv")
    File.rm!(priv)
    File.cp_r!(Path.join(root, "priv"), priv)
    File.rm!(Path.join(root, "priv/old.txt"))
    File.rm!(Path.join(root, "lib/old.ex"))
    File.write!(Path.join(root, "mix.exs"), mix_exs("1.1.0"))

    assert {output, 0} = hob_release(root)
    refute output =~ "1.0.0"
    assert [_, _, _, _] = packages(root)

    files =
      root |> Path.join("dist/sample_notes-1.1.0-*") |> Path.wildcard() |> hd() |> contents()

    assert Enum.any?(files, &(&1 =~ "sample_notes-1.1.0/ebin/"))
    refute Enum.any?(files, &(&1 =~ ~r/1\.0\.0|old\.txt|Old\.beam/))
  end

  test "a mix.exs with releases: the app's is built, without its own tarball", %{root: root} do
    complete(root)
    releases = "[other: [], sample_notes: [steps: [:assemble, :tar], version: \"9.0.0\"]]"

    File.write!(
      Path.join(root, "mix.exs"),
      String.replace(mix_exs("1.0.0"), "version: ", "releases: #{releases}, version: ")
    )

    assert {_output, 0} = hob_release(root)
    assert [_deb, tarball] = root |> packages() |> Enum.sort()
    files = contents(tarball)
    assert Enum.any?(files, &(&1 =~ "releases/1.0.0/"))
    refute Enum.any?(files, &(&1 =~ ".tar.gz"))
  end

  test "a release that only fails in production ends with status 1 and no packages", context do
    complete(context.root)

    write_tree!(context.root, %{
      "lib/fails.ex" => "if Mix.env() == :prod, do: raise(\"no production here\")"
    })

    assert {output, 1} = hob_release(context.root)
    assert output =~ "no production here"
    assert output =~ "The release doesn't build"
    assert output =~ "No packages were made"
    assert packages(context.root) == []
  end

  test "what the packager refuses ends with status 1 and no packages", %{root: root} do
    complete(root)

    File.write!(
      Path.join(root, "hob.exs"),
      "import Config\nconfig :hob_dev, publisher: \"Me\", linux: [max_glibc: \"2.2\"]"
    )

    assert {output, 1} = hob_release(root)
    assert output =~ "These need a newer glibc than 2.2"
    assert output =~ "No packages were made"
    assert packages(root) == []
  end

  test "a tool that goes in the middle of packaging is named, and leaves no packages", context do
    complete(context.root)
    # Everything but readelf, which is here until the packager has started the app with timeout.
    tools = Path.join(context.tmp_dir, "tools")
    File.mkdir!(tools)
    for name <- File.ls!("/usr/bin"), do: File.ln_s!("/usr/bin/" <> name, Path.join(tools, name))
    File.rm!(Path.join(tools, "timeout"))

    write_tree!(tools, %{
      "timeout" => "#!/bin/sh\nrm '#{tools}/readelf'\nexec /usr/bin/timeout \"$@\"\n"
    })

    path = Enum.map_join(["elixir", "erl"], ":", &folder_of/1) <> ":" <> tools

    assert {output, 1} = hob_release(context.root, [], path)
    assert output =~ "readelf not found. On Debian and Ubuntu: sudo apt install binutils"
    assert output =~ "No packages were made"
    assert packages(context.root) == []
  end

  # On its own: PATH would bring back the readelf beside it.
  defp folder_of(program) do
    folder = program |> System.find_executable() |> Path.dirname()
    if folder in ["/usr/bin", "/bin"], do: "/nowhere", else: folder
  end

  defp contents(tarball) do
    {listing, 0} = System.cmd("tar", ["-tzf", tarball])
    String.split(listing, "\n", trim: true)
  end
end
