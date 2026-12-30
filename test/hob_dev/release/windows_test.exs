defmodule HobDev.Release.WindowsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Release.App
  alias HobDev.Release.Windows

  @moduletag :tmp_dir

  # The tools here are shell scripts standing in for Windows programs.
  if match?({:win32, _name}, :os.type()), do: @moduletag(skip: "needs a Unix shell")

  @unsigned "an unsigned program"

  # As much of a release built on Windows as staging looks at, with the real elixir.bat.
  setup %{tmp_dir: tmp} do
    release = Path.join(tmp, "rel/my_notes")

    write(release, %{
      "releases/start_erl.data" => "17.0 1.2.3",
      "releases/1.2.3/env.bat" => "@echo off\nrem the app's own\n",
      "releases/1.2.3/vm.args" => "+Q 65536\n",
      "releases/1.2.3/elixir.bat" =>
        File.read!(Application.app_dir(:elixir, "../../bin/elixir.bat")),
      "bin/my_notes.bat" => "start",
      "erts-17.0/bin/erl.exe" => program(@unsigned),
      "erts-17.0/bin/beam.smp.dll" => "beam",
      "erts-17.0/bin/beam.smp.pdb" => "symbols",
      "lib/notes-1.2.3/ebin/Elixir.Notes.beam" => "module",
      "erl_crash.dump" => "from trying it here"
    })

    write(tmp, %{
      "icons/icon.ico" => "icon",
      "hob_launcher.exe" => program("launcher"),
      "crt/msvcp140.dll" => "1",
      "crt/vcruntime140.dll" => "2",
      "crt/vcruntime140_1.dll" => "3"
    })

    app = %App{
      name: "Café Notes",
      otp_app: "my_notes",
      version: "1.2.3",
      identifier: "com.example.my-notes",
      publisher: "Example Co",
      release_dir: release,
      icons_dir: Path.join(tmp, "icons")
    }

    {:ok,
     app: app,
     folder: Path.join(tmp, "dist/Café Notes"),
     launcher: Path.join(tmp, "hob_launcher.exe"),
     crt: Path.join(tmp, "crt")}
  end

  defp write(root, files) do
    for {name, contents} <- files do
      path = Path.join(root, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    end
  end

  # A program's header as far as the entry that points at its signature, then `rest`.
  defp program(rest, signature_size \\ 0, {magic, directory} \\ {0x20B, 112}) do
    header = <<magic::little-16, 0::size(directory - 2)-unit(8), 0::32-unit(8)>>
    dos = <<"MZ", 0::58-unit(8), 80::little-32, 0::16-unit(8)>>

    <<dos::binary, "PE", 0, 0, 0::20-unit(8), header::binary, 1::32, signature_size::little-32,
      rest::binary>>
  end

  defp contents(root) do
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, root), File.read!(path)}
  end

  defp tool(tmp, name, script) do
    path = Path.join(tmp, name)
    File.write!(path, "#!/bin/sh\n" <> script)
    File.chmod!(path, 0o755)
    path
  end

  describe "stage/4" do
    test "lays out what a user gets, and leaves the release as it was", context do
      %{app: app, folder: folder} = context
      before = contents(app.release_dir)
      assert Windows.stage(app, folder, context.launcher, context.crt) == :ok
      staged = contents(folder)

      assert Enum.sort(Map.keys(staged)) == [
               "Café Notes.exe",
               "Café Notes.ico",
               "bin/my_notes.bat",
               "erts-17.0/bin/beam.smp.dll",
               "erts-17.0/bin/erl.exe",
               "erts-17.0/bin/msvcp140.dll",
               "erts-17.0/bin/my_notes.exe",
               "erts-17.0/bin/vcruntime140.dll",
               "erts-17.0/bin/vcruntime140_1.dll",
               "launcher.cfg",
               "lib/notes-1.2.3/ebin/Elixir.Notes.beam",
               "releases/1.2.3/elixir.bat",
               "releases/1.2.3/env.bat",
               "releases/1.2.3/vm.args",
               "releases/start_erl.data"
             ]

      assert staged["erts-17.0/bin/my_notes.exe"] == before["erts-17.0/bin/erl.exe"]
      assert staged["releases/1.2.3/elixir.bat"] =~ "my_notes.exe"
      assert staged["releases/1.2.3/env.bat"] =~ ~r/DISTRIBUTION=none.*the app's own/s
      assert staged["releases/1.2.3/vm.args"] == "+Q 65536\n"
      assert contents(app.release_dir) == before
    end

    test "a link in the release is followed, not cleaned out at its other end", context do
      %{app: app, folder: folder, tmp_dir: tmp} = context
      write(tmp, %{"elsewhere/helper.pdb" => "precious", "elsewhere/helper.exe" => "helper"})
      File.ln_s!(Path.join(tmp, "elsewhere"), Path.join(app.release_dir, "lib/notes-1.2.3/priv"))

      assert Windows.stage(app, folder, context.launcher, context.crt) == :ok
      assert File.read!(Path.join(tmp, "elsewhere/helper.pdb")) == "precious"
      priv = Path.join(folder, "lib/notes-1.2.3/priv")
      assert File.ls!(priv) == ["helper.exe"]
      assert File.lstat!(priv).type == :directory
    end

    test "replaces an earlier stage and nothing else", context do
      %{app: app, folder: folder} = context
      stage = fn folder -> Windows.stage(app, folder, context.launcher, context.crt) end

      assert stage.(folder) == :ok
      write(folder, %{"lib/notes-1.2.2/ebin/Elixir.Old.beam" => "stale"})
      assert stage.(folder) == :ok
      refute File.exists?(Path.join(folder, "lib/notes-1.2.2"))

      documents = Path.join(context.tmp_dir, "documents")
      write(documents, %{"thesis.txt" => "years of work"})
      assert {:error, message} = stage.(documents)
      assert message =~ "holds something else"
      assert contents(documents) == %{"thesis.txt" => "years of work"}
    end

    test "never stages over, into or around the release", context do
      %{app: app, tmp_dir: tmp} = context
      before = contents(app.release_dir)

      for folder <- [
            app.release_dir,
            Path.join(app.release_dir, "dist"),
            Path.dirname(app.release_dir),
            Path.join(tmp, "other/../rel/MY_NOTES")
          ] do
        assert {:error, message} = Windows.stage(app, folder, context.launcher, context.crt)
        assert message =~ "overlap"
      end

      assert contents(app.release_dir) == before
    end

    test "says what is wrong with a release that can't be packaged", context do
      %{app: app} = context
      in_release = &Path.join(app.release_dir, &1)

      refused = fn app ->
        assert {:error, message} =
                 Windows.stage(app, context.folder, context.launcher, context.crt)

        refute File.exists?(context.folder)
        message
      end

      assert refused.(%{app | version: "1.2.4"}) =~ "version 1.2.3, not 1.2.4"
      assert refused.(%{app | name: "\n"}) =~ "name"
      assert refused.(%{app | icons_dir: "/nowhere"}) =~ "missing: /nowhere/icon.ico"

      write(app.release_dir, %{"erts-17.0/bin/my_notes.exe" => "taken"})
      assert refused.(app) =~ "my_notes.exe already"
      File.rm!(in_release.("erts-17.0/bin/my_notes.exe"))

      File.rm!(in_release.("bin/my_notes.bat"))
      assert refused.(app) =~ "missing: " <> in_release.("bin/my_notes.bat")

      File.rm!(in_release.("erts-17.0/bin/erl.exe"))
      assert refused.(app) =~ "not a Windows release"

      File.rm!(in_release.("releases/start_erl.data"))
      assert refused.(app) =~ "no release in"
    end

    test "refuses a path that is too long once installed, and only then", context do
      %{app: app} = context
      # C:\Users\<20>\AppData\Local\Programs\Café Notes\ and lib/x/ leave this much.
      room = 259 - 9 - 20 - 24 - 11 - 6
      longest = "lib/x/" <> String.duplicate("a", room)

      write(app.release_dir, %{longest => ""})
      assert Windows.stage(app, context.folder, context.launcher, context.crt) == :ok

      write(app.release_dir, %{(longest <> "b") => ""})

      assert {:error, message} =
               Windows.stage(app, context.folder, context.launcher, context.crt)

      assert message =~ "too long" and message =~ longest <> "b"
    end
  end

  describe "zip/2" do
    test "holds every staged file under its own name", context do
      assert Windows.stage(context.app, context.folder, context.launcher, context.crt) == :ok
      zip = Path.join(context.tmp_dir, "notes.zip")
      assert Windows.zip(context.folder, zip) == {:ok, zip}

      assert {:ok, files} = :zip.extract(String.to_charlist(zip), [:memory])

      assert Map.new(files, fn {name, file} -> {List.to_string(name), file} end) ==
               contents(context.folder)
    end
  end

  describe "brand/3" do
    setup context do
      :ok = Windows.stage(context.app, context.folder, context.launcher, context.crt)
      {:ok, program: Path.join(context.folder, "erts-17.0/bin/my_notes.exe")}
    end

    # Writes its arguments beside itself, and the name into the program as Windows stores text.
    defp rcedit(tmp) do
      tool(tmp, "rcedit", """
      printf '%s\\n' "$@" > "$0.args"
      printf 'Café Notes' | iconv -t UTF-16LE >> "$1"
      """)
    end

    test "gives the program the app's icon, name and version", context do
      rcedit = rcedit(context.tmp_dir)
      assert Windows.brand(context.app, context.folder, %{rcedit: rcedit}) == :ok

      args = String.split(File.read!(rcedit <> ".args"), "\n", trim: true)
      assert [program, "--set-icon", icon, "--set-file-version", "1.2.3.0" | strings] = args
      assert program == context.program
      assert icon == Path.join(context.folder, "Café Notes.ico")

      assert Enum.join(strings, "|") =~ "--set-version-string|CompanyName|Example Co|"
    end

    test "takes off the signature first", context do
      for header <- [{0x20B, 112}, {0x10B, 96}] do
        File.write!(context.program, program("signed", 64, header))
        rcedit = rcedit(context.tmp_dir)
        unsigned = Path.join(context.tmp_dir, "unsigned.exe")
        File.write!(unsigned, program(@unsigned, 0, header))

        signtool =
          tool(context.tmp_dir, "signtool", """
          [ "$1 $2" = "remove /s" ] || exit 1
          cp '#{unsigned}' "$3"
          """)

        tools = %{rcedit: rcedit, signtool: signtool}
        assert Windows.brand(context.app, context.folder, tools) == :ok
        assert File.read!(context.program) =~ @unsigned
      end
    end

    test "doesn't believe a tool that changed nothing", context do
      idle = tool(context.tmp_dir, "idle", "exit 0")

      assert {:error, message} = Windows.brand(context.app, context.folder, %{rcedit: idle})
      assert message =~ "doesn't carry the app's name"

      File.write!(context.program, program("signed", 64))
      tools = %{rcedit: rcedit(context.tmp_dir), signtool: idle}
      assert {:error, message} = Windows.brand(context.app, context.folder, tools)
      assert message =~ "still signed"
    end
  end

  describe "build_installer/4" do
    setup context do
      :ok = Windows.stage(context.app, context.folder, context.launcher, context.crt)
      {:ok, installer: Path.join(context.tmp_dir, "dist/Café Notes-Setup.exe")}
    end

    test "gives Inno Setup a script in UTF-8 and returns what it made", context do
      iscc =
        tool(context.tmp_dir, "iscc", """
        [ "$1" = /Q ] || exit 1
        cp "$2" "$(dirname "$2")/Café Notes-Setup.exe"
        """)

      assert Windows.build_installer(context.app, context.folder, :user, %{iscc: iscc}) ==
               {:ok, context.installer}

      assert <<0xEF, 0xBB, 0xBF, script::binary>> = File.read!(context.installer)
      assert script =~ String.replace(context.folder, "/", "\\") <> "\\*"
    end

    test "an installer from an earlier run doesn't count", context do
      File.write!(context.installer, "yesterday's")
      iscc = tool(context.tmp_dir, "iscc", "echo 'nothing to do'")

      assert {:error, message} =
               Windows.build_installer(context.app, context.folder, :user, %{iscc: iscc})

      assert message =~ "made no #{context.installer}" and message =~ "nothing to do"
    end

    test "a failure shows what the tool said", context do
      iscc = tool(context.tmp_dir, "iscc", "echo 'Error on line 7' >&2; exit 2")

      assert {:error, message} =
               Windows.build_installer(context.app, context.folder, :user, %{iscc: iscc})

      assert message =~ "failed with 2" and message =~ "Error on line 7"
    end
  end

  describe "sign/2" do
    test "passes the path as one argument and checks for the signature", context do
      file = Path.join(context.tmp_dir, "My Notes; exit 1.exe")
      signed = Path.join(context.tmp_dir, "signed.exe")
      File.write!(file, program(@unsigned))
      File.write!(signed, program("signed", 64))
      signer = tool(context.tmp_dir, "signer", ~s([ "$1" = /q ] && cp '#{signed}' "$2"))

      assert Windows.sign(file, [signer, "/q", "{file}"]) == :ok
      assert File.read!(file) == File.read!(signed)

      File.write!(file, program(@unsigned))
      assert {:error, message} = Windows.sign(file, ["true", "{file}"])
      assert message =~ "is not signed"
    end

    test "refuses a command that can't work" do
      assert {:error, message} = Windows.sign("a.exe", ["true", "/q"])
      assert message =~ "no {file}"
      assert {:error, message} = Windows.sign("a.exe", ["no-such-signer", "{file}"])
      assert message =~ "no-such-signer was not found"
    end
  end

  describe "the tools" do
    test "a missing one is named, with where to get it", context do
      assert {:error, message} = Windows.vc_runtime()
      assert message =~ "vswhere not found" and message =~ "Build Tools"

      assert {:error, message} = Windows.package(context.app, context.tmp_dir)
      assert message =~ "rcedit not found" and message =~ "github.com/electron/rcedit"

      tools = %{rcedit: "/nowhere/rcedit.exe"}
      assert {:error, message} = Windows.package(context.app, context.tmp_dir, tools: tools)
      assert message =~ "no rcedit at /nowhere/rcedit.exe"
    end

    test "the newest VC++ runtime is the one used", context do
      vswhere =
        tool(context.tmp_dir, "vswhere", ~S(printf 'C:\\14.40\\CRT\r\nC:\\14.44\\CRT\r\n'))

      assert Windows.vc_runtime(%{vswhere: vswhere}) == {:ok, ~S(C:\14.44\CRT)}
    end

    test "the launcher is built outside the dependency, for this app", context do
      cargo =
        tool(context.tmp_dir, "cargo", """
        [ -f Cargo.toml ] && [ -f .cargo/config.toml ] || exit 1
        [ "$1 $2 $3 $4" = "build --release --locked --target-dir" ] || exit 1
        mkdir -p "$5/release"
        echo "$HOB_LAUNCHER_NAME|$HOB_LAUNCHER_VERSION|$HOB_LAUNCHER_ICON" > "$5/release/hob_launcher.exe"
        """)

      target = Path.join(context.tmp_dir, "launcher")
      assert {:ok, launcher} = Windows.build_launcher(context.app, target, %{cargo: cargo})
      assert Path.dirname(launcher) == Path.join(target, "release")

      icon = Path.join(context.app.icons_dir, "icon.ico")
      assert File.read!(launcher) == "Café Notes|1.2.3.0|#{icon}\n"
    end
  end

  describe "the launcher's source" do
    test "is in the Hex package, and what cargo builds from it is not" do
      files = Mix.Project.config()[:package][:files]
      {tracked, 0} = System.cmd("git", ["ls-files", "priv/windows_launcher"])

      packaged? = fn path ->
        Enum.any?(files, &(path == &1 or String.starts_with?(path, &1 <> "/")))
      end

      sources = tracked |> String.split() |> Enum.reject(&(Path.basename(&1) == ".gitignore"))
      assert "priv/windows_launcher/src/main.rs" in sources
      assert Enum.reject(sources, packaged?) == []
      refute packaged?.("priv/windows_launcher/target/release/hob_launcher")
    end
  end
end
