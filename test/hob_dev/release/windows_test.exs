defmodule HobDev.Release.WindowsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog
  import HobDev.Release.TestSupport

  alias HobDev.Release.{Notices, Windows}

  @moduletag :tmp_dir
  # What the licence notices of a made-up release lack.
  @moduletag :capture_log

  # The tools here are shell scripts standing in for Windows programs.
  if match?({:win32, _name}, :os.type()), do: @moduletag(skip: "needs a Unix shell")

  @unsigned "an unsigned program"

  setup :windows_release

  # As much of a release built on Windows as staging looks at, with the real elixir.bat.
  @doc false
  def windows_release(%{tmp_dir: tmp}) do
    release = Path.join(tmp, "rel/sample_notes")

    write_tree!(release, %{
      "releases/start_erl.data" => "17.0 1.2.3",
      "releases/1.2.3/sample_notes.rel" => "",
      "releases/1.2.3/env.bat" => "@echo off\nrem the app's own\n",
      "releases/1.2.3/vm.args" => "+Q 65536\n",
      "releases/1.2.3/elixir.bat" =>
        File.read!(Application.app_dir(:elixir, "../../bin/elixir.bat")),
      "bin/sample_notes.bat" => "start",
      "erts-17.0/bin/erl.exe" => program(@unsigned),
      "erts-17.0/bin/beam.smp.dll" => "beam",
      "erts-17.0/bin/beam.smp.pdb" => "symbols",
      "lib/notes-1.2.3/ebin/Elixir.Notes.beam" => "module",
      "erl_crash.dump" => "from trying it here"
    })

    write_tree!(tmp, %{
      "icons/icon.ico" => "icon",
      "hob_launcher.exe" => program("launcher"),
      "crt/msvcp140.dll" => "1",
      "crt/vcruntime140.dll" => "2",
      "crt/vcruntime140_1.dll" => "3"
    })

    app =
      sample_app(
        name: "Café Notes",
        release_dir: release,
        icons_dir: Path.join(tmp, "icons")
      )

    {:ok,
     app: app,
     folder: Path.join(tmp, "dist/Café Notes"),
     launcher: Path.join(tmp, "hob_launcher.exe"),
     crt: Path.join(tmp, "crt")}
  end

  @doc false
  # A program's header as far as the entry that points at its signature, then `rest`.
  def program(rest, signature_size \\ 0, {magic, directory} \\ {0x20B, 112}) do
    header = <<magic::little-16, 0::size(directory - 2)-unit(8), 0::32-unit(8)>>
    dos = <<"MZ", 0::58-unit(8), 80::little-32, 0::16-unit(8)>>

    <<dos::binary, "PE", 0, 0, 0::20-unit(8), header::binary, 1::32, signature_size::little-32,
      rest::binary>>
  end

  @doc false
  def contents(root) do
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, root), File.read!(path)}
  end

  @doc false
  def tool(tmp, name, script) do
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
               "THIRD-PARTY-NOTICES.txt",
               "bin/sample_notes.bat",
               "erts-17.0/bin/beam.smp.dll",
               "erts-17.0/bin/erl.exe",
               "erts-17.0/bin/msvcp140.dll",
               "erts-17.0/bin/sample_notes.exe",
               "erts-17.0/bin/vcruntime140.dll",
               "erts-17.0/bin/vcruntime140_1.dll",
               "launcher.cfg",
               "lib/notes-1.2.3/ebin/Elixir.Notes.beam",
               "releases/1.2.3/elixir.bat",
               "releases/1.2.3/env.bat",
               "releases/1.2.3/sample_notes.rel",
               "releases/1.2.3/vm.args",
               "releases/start_erl.data"
             ]

      assert staged["erts-17.0/bin/sample_notes.exe"] == before["erts-17.0/bin/erl.exe"]
      assert staged["releases/1.2.3/elixir.bat"] =~ "sample_notes.exe"
      assert staged["releases/1.2.3/env.bat"] =~ ~r/DISTRIBUTION=none.*the app's own/s
      assert staged["releases/1.2.3/vm.args"] == "+Q 65536\n"
      assert contents(app.release_dir) == before
    end

    test "puts the licence notices beside the launcher, and logs what they lack", context do
      %{app: app, folder: folder} = context
      {:ok, notices} = Notices.collect(app.release_dir)

      log =
        capture_log(fn ->
          assert Windows.stage(app, folder, context.launcher, context.crt) == :ok
        end)

      assert File.read!(Path.join(folder, "THIRD-PARTY-NOTICES.txt")) == notices.text
      assert notices.warnings != []
      for warning <- notices.warnings, do: assert(log =~ warning)
    end

    test "a link in the release is followed, not cleaned out at its other end", context do
      %{app: app, folder: folder, tmp_dir: tmp} = context

      write_tree!(tmp, %{"elsewhere/helper.pdb" => "precious", "elsewhere/helper.exe" => "helper"})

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
      write_tree!(folder, %{"lib/notes-1.2.2/ebin/Elixir.Old.beam" => "stale"})
      assert stage.(folder) == :ok
      refute File.exists?(Path.join(folder, "lib/notes-1.2.2"))

      documents = Path.join(context.tmp_dir, "documents")
      write_tree!(documents, %{"thesis.txt" => "years of work"})
      assert {:error, message} = stage.(documents)
      assert message =~ "holds something other than this app"
      assert contents(documents) == %{"thesis.txt" => "years of work"}
    end

    test "a folder with another app's launcher.cfg is left alone", context do
      other = sample_app(identifier: "com.example.other")
      config = HobDev.Release.Windows.Files.launcher_config(other)

      for config <- [config, "somebody else's"] do
        write_tree!(context.folder, %{"launcher.cfg" => config, "thesis.txt" => "years of work"})

        assert {:error, message} =
                 Windows.stage(context.app, context.folder, context.launcher, context.crt)

        assert message =~ "holds something other than this app"
        assert File.exists?(Path.join(context.folder, "thesis.txt"))
      end
    end

    test "a stage that was cut short can be done again", context do
      %{app: app, folder: folder} = context
      unreadable = Path.join(app.release_dir, "lib/notes-1.2.3/ebin/Elixir.Notes.beam")
      File.chmod!(unreadable, 0o000)

      assert {:error, message} = Windows.stage(app, folder, context.launcher, context.crt)
      assert message =~ "Can't copy" and message =~ "permission denied"
      assert File.ls!(folder) != []

      File.chmod!(unreadable, 0o644)
      assert Windows.stage(app, folder, context.launcher, context.crt) == :ok
    end

    test "links that lead nowhere, or would be copied for ever, are refused first", context do
      %{app: app, folder: folder} = context
      dangling = Path.join(app.release_dir, "lib/dangling")
      File.ln_s!("/nowhere/at/all", dangling)
      assert {:error, message} = Windows.stage(app, folder, context.launcher, context.crt)
      assert message == "#{dangling} is a link that leads nowhere."
      File.rm!(dangling)

      # Together, two links to a folder they are in double what is copied at every level.
      for name <- ["up", "again"],
          do: File.ln_s!("..", Path.join(app.release_dir, "lib/notes-1.2.3/" <> name))

      assert {:error, message} = Windows.stage(app, folder, context.launcher, context.crt)
      assert message =~ ~r"lib/notes-1.2.3/(up|again) is a link back"
      refute File.exists?(folder)
    end

    test "a link to where the package is made, or to what holds it, is refused", context do
      %{app: app, folder: folder} = context
      File.mkdir_p!(folder)
      link = Path.join(app.release_dir, "lib/out")

      for target <- [folder, Path.dirname(folder)] do
        File.ln_s!(target, link)
        assert {:error, message} = Windows.stage(app, folder, context.launcher, context.crt)
        assert message == "#{link} is a link to where the package is made."
        assert File.ls!(folder) == []
        File.rm!(link)
      end
    end

    test "a folder of the release that can't be read is an error", context do
      %{app: app, folder: folder} = context
      closed = Path.join(app.release_dir, "lib/notes-1.2.3")
      File.chmod!(closed, 0o000)
      on_exit(fn -> File.chmod!(closed, 0o755) end)
      assert {:error, message} = Windows.stage(app, folder, context.launcher, context.crt)
      assert message == "Can't read #{closed}: permission denied."
    end

    test "never stages over, into or around the release", context do
      %{app: app, tmp_dir: tmp} = context
      File.ln_s!(app.release_dir, Path.join(tmp, "link"))
      File.ln_s!("link", Path.join(tmp, "link-to-link"))
      before = contents(app.release_dir)

      for folder <- [
            app.release_dir,
            Path.join(app.release_dir, "dist"),
            Path.dirname(app.release_dir),
            Path.join(tmp, "other/../rel/SAMPLE_NOTES"),
            Path.join(tmp, "link/Café Notes"),
            Path.join(tmp, "link-to-link/deep/er")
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
      assert refused.(%{app | icons_dir: "/nowhere"}) =~ "Missing: /nowhere/icon.ico"

      write_tree!(app.release_dir, %{"erts-17.0/bin/sample_notes.exe" => "taken"})
      assert refused.(app) =~ "sample_notes.exe already"
      File.rm!(in_release.("erts-17.0/bin/sample_notes.exe"))

      File.rm!(in_release.("bin/sample_notes.bat"))
      assert refused.(app) =~ "Missing: " <> in_release.("bin/sample_notes.bat")

      File.rm!(in_release.("erts-17.0/bin/erl.exe"))
      assert refused.(app) =~ "isn't a Windows release"

      File.rm!(in_release.("releases/start_erl.data"))
      assert refused.(app) =~ "There is no release in"
    end

    test "refuses a path that is too long once installed, and only then", context do
      %{app: app} = context
      # C:\Users\<20>\AppData\Local\Programs\Café Notes\ and lib/x/ leave this much.
      room = 259 - 9 - 20 - 24 - 11 - 6
      longest = "lib/x/" <> String.duplicate("a", room)

      write_tree!(app.release_dir, %{longest => ""})
      assert Windows.stage(app, context.folder, context.launcher, context.crt) == :ok

      write_tree!(app.release_dir, %{(longest <> "b") => ""})

      assert {:error, message} =
               Windows.stage(app, context.folder, context.launcher, context.crt)

      assert message =~ "Too long" and message =~ longest <> "b"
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
      {:ok, program: Path.join(context.folder, "erts-17.0/bin/sample_notes.exe")}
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
      file = Path.join(context.tmp_dir, "Sample Notes; exit 1.exe")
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
      assert message =~ "There is no rcedit at /nowhere/rcedit.exe"
    end

    test "the newest VC++ runtime is the one used", context do
      vswhere =
        tool(context.tmp_dir, "vswhere", ~S(printf 'C:\\14.40\\CRT\r\nC:\\14.44\\CRT\r\n'))

      assert Windows.vc_runtime(%{vswhere: vswhere}) == {:ok, ~S(C:\14.44\CRT)}
    end

    test "the launcher is built outside the dependency, for this app", context do
      cargo =
        tool(context.tmp_dir, "cargo", """
        [ -f Cargo.toml ] || exit 1
        [ "$1 $2 $3 $4" = "build --release --locked --target-dir" ] || exit 1
        mkdir -p "$5/release"
        echo "$HOB_LAUNCHER_NAME|$HOB_LAUNCHER_VERSION|$HOB_LAUNCHER_ICON|$RUSTFLAGS" > "$5/release/hob_launcher.exe"
        """)

      target = Path.join(context.tmp_dir, "launcher")
      assert {:ok, launcher} = Windows.build_launcher(context.app, target, %{cargo: cargo})
      assert Path.dirname(launcher) == Path.join(target, "release")

      icon = Path.join(context.app.icons_dir, "icon.ico")
      assert File.read!(launcher) == "Café Notes|1.2.3.0|#{icon}|-C target-feature=+crt-static\n"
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

defmodule HobDev.Release.WindowsPackageTest do
  # These change the environment that tools are looked for in.
  use ExUnit.Case, async: false

  import HobDev.Release.TestSupport
  import HobDev.Release.WindowsTest, only: [windows_release: 1, program: 2, contents: 1, tool: 3]

  alias HobDev.Release.Windows

  @moduletag :tmp_dir
  @moduletag :capture_log
  if match?({:win32, _name}, :os.type()), do: @moduletag(skip: "needs a Unix shell")

  setup :windows_release

  # Stand-ins that write down that they were called, and on what.
  setup %{tmp_dir: tmp} = context do
    log = Path.join(tmp, "log")
    File.write!(Path.join(tmp, "signed.exe"), program("signed", 64))
    File.write!(Path.join(tmp, "plain.exe"), program("plain", 0))

    tools = %{
      cargo:
        tool(tmp, "cargo", """
        mkdir -p "$5/release"
        cp '#{context.launcher}' "$5/release/hob_launcher.exe"
        echo "$5" > '#{tmp}/build'
        """),
      vswhere: tool(tmp, "vswhere", "echo '#{context.crt}'"),
      rcedit:
        tool(tmp, "rcedit", """
        echo "brand $(basename "$1")" >> '#{log}'
        printf 'Café Notes' | iconv -t UTF-16LE >> "$1"
        """),
      iscc:
        tool(tmp, "iscc", """
        echo "compile $(basename "$2")" >> '#{log}'
        cp '#{tmp}/plain.exe' "$(dirname "$2")/Café Notes-Setup.exe"
        """)
    }

    signer =
      tool(tmp, "signer", """
      echo "sign $(basename "$1")" >> '#{log}'
      cp '#{tmp}/signed.exe' "$1"
      """)

    {:ok, tools: tools, sign: [signer, "{file}"], log: log, out: Path.join(tmp, "out")}
  end

  test "package/3 signs each program before it is packed, and the installer last", context do
    %{app: app, out: out} = context
    before = contents(app.release_dir)
    folder = Path.join(out, "Café Notes")

    assert Windows.package(app, out, tools: context.tools, sign: context.sign) ==
             {:ok,
              %{
                folder: folder,
                zip: folder <> "-windows-x64.zip",
                installer: folder <> "-Setup.exe"
              }}

    assert context.log |> File.read!() |> String.split("\n", trim: true) == [
             "brand sample_notes.exe",
             "sign Café Notes.exe",
             "sign sample_notes.exe",
             "compile installer.iss",
             "sign Café Notes-Setup.exe"
           ]

    {:ok, zipped} = :zip.extract(~c"#{folder}-windows-x64.zip", [:memory])
    zipped = Map.new(zipped, fn {name, file} -> {List.to_string(name), file} end)
    signed = File.read!(Path.join(context.tmp_dir, "signed.exe"))
    assert zipped == contents(folder)
    assert zipped["Café Notes.exe"] == signed
    assert zipped["erts-17.0/bin/sample_notes.exe"] == signed
    assert File.read!(folder <> "-Setup.exe") == signed

    assert out |> File.ls!() |> Enum.sort() ==
             ["Café Notes", "Café Notes-Setup.exe", "Café Notes-windows-x64.zip", "installer.iss"]

    refute File.exists?(String.trim(File.read!(Path.join(context.tmp_dir, "build"))))
    assert contents(app.release_dir) == before
  end

  test "package/3 installs for whom it is told", %{app: app, out: out, tools: tools} do
    for {options, privileges} <- [{[], "lowest"}, {[scope: :machine], "admin"}] do
      assert {:ok, _made} = Windows.package(app, out, [tools: tools] ++ options)
      script = File.read!(Path.join(out, "installer.iss"))
      assert script =~ "\nPrivilegesRequired=#{privileges}\n"
    end
  end

  test "package/3 writes nothing when it can't go where it is told", context do
    %{app: app, tools: tools} = context
    before = contents(app.release_dir)
    assert {:error, message} = Windows.package(app, app.release_dir, tools: tools)
    assert message =~ "overlap"
    assert contents(app.release_dir) == before
    refute File.exists?(context.log)
  end

  test "package/3 has a sentence for a name that isn't text", %{app: app, out: out} do
    assert {:error, message} = Windows.package(%{app | name: <<"My", 0xFF>>}, out)
    assert message =~ "The app's name must be one line of text"
  end

  test "an app may be called what its launcher is built as", context do
    app = %{context.app | name: "launcher"}
    iscc = tool(context.tmp_dir, "iscc", ~S[echo > "$(dirname "$2")/launcher-Setup.exe"])
    rcedit = tool(context.tmp_dir, "rcedit", ~S(printf launcher | iconv -t UTF-16LE >> "$1"))
    tools = %{context.tools | iscc: iscc, rcedit: rcedit}
    assert {:ok, %{folder: folder}} = Windows.package(app, context.out, tools: tools)
    assert File.exists?(Path.join(folder, "launcher.exe"))
  end

  test "of several SDKs the newest is used, by number", context do
    %{app: app, folder: folder, tmp_dir: tmp} = context
    :ok = Windows.stage(app, folder, context.launcher, context.crt)
    File.write!(Path.join(folder, "erts-17.0/bin/sample_notes.exe"), program("signed", 64))
    variable = "ProgramFiles(x86)"
    on_exit(fn -> System.delete_env(variable) end)
    System.put_env(variable, tmp)

    for version <- ["10.0.9000.0", "10.0.26100.0", "10.0.17763.0"] do
      path = Path.join("Windows Kits/10/bin/#{version}/x64", "signtool.exe")

      write_tree!(tmp, %{
        path => "#!/bin/sh\necho #{version} >> '#{context.log}'\ncp '#{tmp}/plain.exe' \"$3\"\n"
      })
    end

    assert Windows.brand(app, folder, context.tools) == :ok
    assert File.read!(context.log) == "10.0.26100.0\nbrand sample_notes.exe\n"
  end

  test "cargo gets the launcher's flags whatever the environment has", context do
    on_exit(fn ->
      for name <- ~w(RUSTFLAGS CARGO_ENCODED_RUSTFLAGS), do: System.delete_env(name)
    end)

    System.put_env(%{"RUSTFLAGS" => "-D warnings", "CARGO_ENCODED_RUSTFLAGS" => "-Dwarnings"})

    cargo =
      tool(context.tmp_dir, "cargo", ~S"""
      mkdir -p "$5/release"
      echo "$RUSTFLAGS|${CARGO_ENCODED_RUSTFLAGS-unset}" > "$5/release/hob_launcher.exe"
      """)

    assert {:ok, launcher} = Windows.build_launcher(context.app, context.out, %{cargo: cargo})
    assert File.read!(launcher) == "-C target-feature=+crt-static|unset\n"
  end
end
