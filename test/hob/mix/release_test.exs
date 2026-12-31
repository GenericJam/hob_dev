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

  @id "org.example.sample-notes"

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

  defp hob_release(root, args \\ [], env \\ []) do
    modules = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/{hob,hob_dev}/ebin"))
    elixir = Path.expand("../../bin", Application.app_dir(:elixir))
    home = Path.join(Path.dirname(root), "home")
    xdg = for {"XDG_" <> _rest = name, _value} <- System.get_env(), do: {name, nil}

    # Elixir takes an empty value for none, and env doesn't.
    empty = for {name, ""} <- env, do: name <> "="

    System.cmd(
      "env",
      empty ++
        [Path.join(elixir, "elixir")] ++
        Enum.flat_map(modules, &["-pa", &1]) ++ [Path.join(elixir, "mix"), "hob.release"] ++ args,
      cd: root,
      env: [{"MIX_ENV", "dev"}, {"HOME", home}] ++ xdg ++ env,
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

  test "an identity that is invalid, or not the only one, is a problem", %{root: root} do
    write_tree!(root, %{"lib/sample_notes.ex" => String.replace(@identity, @id, "notes")})
    assert {output, 1} = hob_release(root, ["--check"])

    assert output =~
             "SampleNotes.identity/0 fails with ArgumentError: application identity id must be"

    assert output =~ "There is no hob.exs"

    # Mix can miss a file that changes again within the second.
    File.rm_rf!(Path.join(root, "_build"))

    other =
      @identity |> String.replace("SampleNotes", "Other") |> String.replace(@id, "org.other")

    write_tree!(root, %{"lib/sample_notes.ex" => @identity, "lib/other.ex" => other})
    assert {output, 1} = hob_release(root, ["--check"])
    assert output =~ "several identities"
    assert output =~ @id and output =~ "org.other"
  end

  test "an identity/0 that gives something else, or raises, doesn't hide the rest", context do
    %{root: root} = context

    for {body, said} <- [
          {":oops", "SampleNotes.identity/0 doesn't return an identity"},
          {"nil", "SampleNotes.identity/0 doesn't return an identity"},
          {~S|raise("no name yet")|,
           "SampleNotes.identity/0 fails with RuntimeError: no name yet"}
        ] do
      File.rm_rf!(Path.join(root, "_build"))
      source = String.replace(@identity, ~r/Hob\.Application\.Identity\.new!.*/, body)
      write_tree!(root, %{"lib/sample_notes.ex" => source})
      assert {output, 1} = hob_release(root, ["--check"])
      assert output =~ said
      assert output =~ "There is no hob.exs"
      assert output =~ "priv/branding/icon.png is missing"
    end

    # Where it raised.
    assert {output, 1} = hob_release(root, ["--check"])
    assert output =~ "lib/sample_notes.ex:6"
  end

  test "one run at a time, and a run that is killed is no obstacle", context do
    %{root: root, tmp_dir: tmp} = context
    complete(root)
    [building, go] = for name <- ["building", "go"], do: Path.join(tmp, name)

    write_tree!(root, %{
      "lib/slow.ex" => """
      if Mix.env() == :prod do
        File.write!("#{building}.new", System.pid())
        File.rename!("#{building}.new", "#{building}")
        # Not for ever, in case the test ends before it.
        Enum.find(1..1200, fn _try -> File.exists?("#{go}") || Process.sleep(50) == :never end) ||
          raise "nobody said go"
      end
      """
    })

    first = Task.async(fn -> hob_release(root) end)
    build = wait_for(building)
    assert {output, 1} = hob_release(root)
    assert [_all, holder] = Regex.run(~r/Another mix hob.release .* as process (\d+)\./, output)
    assert output =~ "This one did nothing"

    # The build goes on without the task that started it, so both.
    for pid <- [holder, build], do: {_output, 0} = System.cmd("kill", ["-KILL", pid])
    assert {_output, status} = Task.await(first, 60_000)
    assert status != 0
    assert Path.wildcard(Path.join(root, "dist/*")) == []

    File.write!(go, "")
    assert {_output, 0} = hob_release(root)
    assert [_deb, _tarball] = Path.wildcard(Path.join(root, "dist/*"))
  end

  defp wait_for(path, tries \\ 1200) do
    case File.read(path) do
      {:ok, content} ->
        content

      {:error, :enoent} when tries > 0 ->
        Process.sleep(50)
        wait_for(path, tries - 1)
    end
  end

  test "an umbrella's root isn't an app", %{tmp_dir: tmp} do
    root =
      write_tree!(Path.join(tmp, "umbrella"), %{
        "apps/.keep" => "",
        "mix.exs" => """
        defmodule Umbrella.MixProject do
          use Mix.Project
          def project, do: [apps_path: "apps", version: "1.0.0", prune_code_paths: false]
        end
        """
      })

    assert {output, 1} = hob_release(root, ["--check"])
    assert output =~ "Run mix hob.release in the folder of the app"
  end

  test "production is built where it is cleaned, and nothing beside that is touched", context do
    %{root: root, tmp_dir: tmp} = context
    complete(root)
    # Wherever a folder beside the project or beside the build could be meant.
    canaries = for folder <- ["", "other"], do: Path.join(folder, "prod/lib/sample_notes/mine")
    write_tree!(tmp, Map.new(canaries, &{&1, ""}))
    own = String.replace(mix_exs("1.0.0"), "version: ", "build_path: \"../other/own\", version: ")

    for {mix_exs, build_path, production} <- [
          {mix_exs("1.0.0"), "", "sample_notes/_build/prod"},
          {mix_exs("1.0.0"), Path.join(tmp, "other/build"), "other/build/hob_release_prod"},
          {own, nil, "other/own/prod"},
          {own, "", "other/own/prod"}
        ] do
      File.write!(Path.join(root, "mix.exs"), mix_exs)
      built = Path.join([tmp, production, "lib/sample_notes"])
      write_tree!(built, %{"old" => ""})

      assert {_output, 0} = hob_release(root, [], [{"MIX_BUILD_PATH", build_path}])
      assert File.exists?(Path.join(built, "ebin/sample_notes.app"))
      refute File.exists?(Path.join(built, "old"))

      for canary <- canaries,
          do: assert(File.ls!(Path.dirname(Path.join(tmp, canary))) == ["mine"])

      File.rm_rf!(Path.join(tmp, production))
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

  test "a new project's placeholders: the id is refused, the rest is a warning", context do
    %{root: root} = context
    complete(root)
    placeholder = "com.example.sample-notes"
    icon = Path.join(root, "priv/branding/icon.png")
    File.cp!(Path.expand("../../support/new_project_icon.png", __DIR__), icon)

    write_tree!(root, %{
      "lib/sample_notes.ex" => String.replace(@identity, @id, placeholder),
      "priv/branding/generated/hicolor/48x48/apps/#{placeholder}.png" => "png"
    })

    for args <- [["--check"], []] do
      assert {output, 1} = hob_release(root, args)
      assert output =~ "The id #{placeholder} is a placeholder"
      assert output =~ "can't be changed later"
      assert output =~ "Nothing was built"
    end

    # Mix can miss a file that changes again within the second.
    File.rm_rf!(Path.join(root, "_build"))
    write_tree!(root, %{"lib/sample_notes.ex" => @identity})
    assert {output, 0} = hob_release(root, ["--check"])
    assert [_there, warnings] = String.split(output, "Before you build:")
    assert warnings =~ "The app has no description"
    assert warnings =~ "The app has the icon of every new hob project"

    described =
      String.replace(mix_exs("1.0.0"), "version: ", ~s(description: "Notes.", version: ))

    write_tree!(root, %{"mix.exs" => described, "priv/branding/icon.png" => "png"})
    assert {output, 0} = hob_release(root, ["--check"])
    refute output =~ "no description"
    refute output =~ "every new hob project"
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
    assert output =~ ~r/Note:\s+\* The app needs glibc 2\.\d+ or later/
    assert output =~ "Not checked:"

    files = contents(tarball)
    assert Enum.any?(files, &(&1 =~ "sample_notes-1.0.0/priv/old.txt"))
    assert Enum.any?(files, &(&1 =~ "Elixir.SampleNotes.Old.beam"))
    refute Enum.any?(files, &(&1 =~ "hob_dev"))
    assert Enum.any?(files, &(&1 =~ ~r"/sample_notes/THIRD-PARTY-NOTICES.txt$"))
    {listing, 0} = System.cmd("dpkg-deb", ["--contents", deb])
    assert listing =~ "./usr/share/doc/sample-notes/copyright"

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

  test "nor does what a path dependency had in priv before", %{root: root, tmp_dir: tmp} do
    complete(root)

    library =
      write_tree!(Path.join(tmp, "notes_lib"), %{
        "priv/kept.txt" => "",
        "priv/old.txt" => "",
        "mix.exs" => """
        defmodule NotesLib.MixProject do
          use Mix.Project
          def project, do: [app: :notes_lib, version: "0.1.0"]
        end
        """
      })

    dependency = "deps: [{:notes_lib, path: \"../notes_lib\"}], version: "

    File.write!(
      Path.join(root, "mix.exs"),
      String.replace(mix_exs("1.0.0"), "version: ", dependency)
    )

    assert {output, 0} = hob_release(root)
    # What the licence notices lack.
    assert [_before, warnings] = String.split(output, "Warnings:")
    assert [_all, _once] = String.split(output, "notes_lib 0.1.0")
    assert warnings =~ "  * Taken for your own code"

    priv = Path.join(root, "_build/prod/lib/notes_lib/priv")
    File.rm!(priv)
    File.cp_r!(Path.join(library, "priv"), priv)
    File.rm!(Path.join(library, "priv/old.txt"))

    assert {_output, 0} = hob_release(root)
    files = root |> Path.join("dist/*.tar.gz") |> Path.wildcard() |> hd() |> contents()
    assert Enum.any?(files, &(&1 =~ "notes_lib-0.1.0/priv/kept.txt"))
    refute Enum.any?(files, &(&1 =~ "old.txt"))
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
    # Here until the packager has started the app, with timeout.
    {path, tools} = path_without(context, ["timeout"])

    write_tree!(tools, %{
      "timeout" => "#!/bin/sh\nrm '#{tools}/readelf'\nexec /usr/bin/timeout \"$@\"\n"
    })

    assert {output, 1} = hob_release(context.root, [], [{"PATH", path}])
    assert output =~ "readelf not found. On Debian and Ubuntu: sudo apt install binutils"
    assert output =~ "No packages were made"
    assert packages(context.root) == []
  end

  test "--check looks for the tools, and says what the packages will lack", context do
    complete(context.root)

    File.write!(
      Path.join(context.root, "hob.exs"),
      "import Config\nconfig :hob_dev, publisher: \"Me\""
    )

    {path, tools} = path_without(context, ["readelf", "appstreamcli"])
    assert {output, 1} = hob_release(context.root, ["--check"], [{"PATH", path}])
    assert output =~ "Not found: readelf"

    File.ln_s!("/usr/bin/readelf", Path.join(tools, "readelf"))
    assert {output, 0} = hob_release(context.root, ["--check"], [{"PATH", path}])
    assert output =~ "Before you build:"
    assert output =~ ~s("Me", has no address)
    assert output =~ "appstreamcli not found"
  end

  defp path_without(context, missing) do
    tools = Path.join(context.tmp_dir, "tools")
    File.mkdir!(tools)

    for name <- File.ls!("/usr/bin"),
        name not in missing,
        do: File.ln_s!("/usr/bin/" <> name, Path.join(tools, name))

    {Enum.map_join(["elixir", "erl"], ":", &folder_of/1) <> ":" <> tools, tools}
  end

  # Not /usr/bin, which would bring back what is missing.
  defp folder_of(program) do
    folder = program |> System.find_executable() |> Path.dirname()
    if folder in ["/usr/bin", "/bin"], do: "/nowhere", else: folder
  end

  defp contents(tarball) do
    {listing, 0} = System.cmd("tar", ["-tzf", tarball])
    String.split(listing, "\n", trim: true)
  end
end
