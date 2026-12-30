defmodule HobDev.Release.LinuxTest do
  # Not async: some tests change PATH.
  use ExUnit.Case, async: false
  use ExUnitProperties

  import HobDev.ReleaseGenerators

  alias HobDev.Release.Linux
  alias HobDev.Release.Linux.Files

  @moduletag :tmp_dir

  if :os.type() != {:unix, :linux} do
    @moduletag skip: "packages for Linux are made on Linux"
  end

  @id "com.example.my-notes"
  @tools ~w(dpkg-deb dpkg-shlibdeps readelf strip tar)

  # A release as far as packaging looks at one: real programs where they are read as such, and
  # a start script that says what it was started with.
  setup %{tmp_dir: tmp} do
    release = Path.join(tmp, "release")
    program = Path.join([:code.root_dir(), "erts-#{:erlang.system_info(:version)}", "bin/heart"])

    for file <- ~w(beam.smp beam.debug.smp),
        do: put(release, "erts-17.1/bin/#{file}", File.read!(program), 0o755)

    put(release, "lib/my_notes-1.2.0-rc.1/ebin/my_notes.app", "", 0o600)
    put(release, "lib/my_notes-1.2.0-rc.1/priv/helper.so", File.read!(program), 0o755)

    for file <- ~w(gpui_nif.so gpui_nif_vanilla.so gpui_nif_vanilla-inspect.so),
        do: put(release, "lib/gpui_native-0.3.0/priv/native/#{file}", "", 0o755)

    put(release, "releases/start_erl.data", "17.1 1.2.0-rc.1", 0o600)
    put(release, "releases/COOKIE", "cookie", 0o600)
    put(release, "releases/1.2.0-rc.1/env.sh", "# export RELEASE_DISTRIBUTION=name\n", 0o600)

    put(
      release,
      "releases/1.2.0-rc.1/my_notes.rel",
      ~s({release,{"my_notes","1.2.0-rc.1"},{erts,"17.1"},) <>
        ~s([{my_notes,"1.2.0-rc.1",permanent},{gpui_native,"0.3.0"}]}.),
      0o600
    )

    put(
      release,
      "bin/my_notes",
      ~S"""
      #!/bin/sh
      printf '%s\n' "$*" "$0" "$RELEASE_TMP" "$ERL_CRASH_DUMP" "$RELEASE_DISTRIBUTION" "${RELEASE_VSN-unset}"
      """,
      0o755
    )

    for file <- ~w(tmp/my_notes.runtime.config erl_crash.dump bin/erl_crash.dump),
        do: put(release, file, "secret", 0o600)

    icons = Path.join(tmp, "icons")
    for size <- [48, 256], do: put(icons, icon(size), "png", 0o600)

    app = sample_app(release_dir: release, icons_dir: icons)
    {:ok, app: app, output: Path.join(tmp, "dist")}
  end

  describe "package/3" do
    test "makes a .deb of root's files that everyone can read", %{app: app, output: output} do
      assert {:ok, result} = Linux.package(app, output)
      assert Path.basename(result.deb) =~ ~r/\Amy-notes_1\.2\.0~rc\.1_(amd64|arm64)\.deb\z/

      listing = result.deb |> run!("dpkg-deb", ["--contents"]) |> String.split("\n", trim: true)
      files = Map.new(listing, &deb_entry/1)

      for {path, {mode, owner}} <- files do
        assert owner == "root/root"

        assert mode in ["drwxr-xr-x", "-rwxr-xr-x", "-rw-r--r--", "lrwxrwxrwx"],
               "#{path} is #{mode}"
      end

      assert {"-rw-r--r--", _root} = files["./opt/my_notes/releases/COOKIE"]
      assert {"-rwxr-xr-x", _root} = files["./opt/my_notes/launch"]
      assert {"lrwxrwxrwx", _root} = files["./usr/bin/my_notes -> /opt/my_notes/launch"]
      assert files["./usr/share/applications/#{@id}.desktop"]
      assert files["./usr/share/metainfo/#{@id}.metainfo.xml"]
      assert files["./usr/share/icons/hicolor/48x48/apps/#{@id}.png"]
      assert files["./usr/share/icons/hicolor/256x256/apps/#{@id}.png"]

      assert field(result.deb, "Package") == "my-notes"
      assert field(result.deb, "Version") == "1.2.0~rc.1"
      assert field(result.deb, "Depends") == result.depends
      assert result.depends =~ ~r/\Alibc6 \(>= \d/
      assert result.glibc =~ ~r/\A2\.\d+\z/
    end

    test "leaves out what only a developer needs, or what a run left behind",
         %{app: app, output: output, tmp_dir: tmp} do
      assert {:ok, result} = Linux.package(app, output)
      run!(result.deb, "dpkg-deb", ["-x"], [Path.join(tmp, "deb")])
      tree = Map.keys(tree(Path.join(tmp, "deb/opt/my_notes")))

      assert "erts-17.1/bin/beam.smp" in tree
      assert "lib/gpui_native-0.3.0/priv/native/gpui_nif_vanilla.so" in tree

      for left_out <- [
            "erts-17.1/bin/beam.debug.smp",
            "lib/gpui_native-0.3.0/priv/native/gpui_nif.so",
            "lib/gpui_native-0.3.0/priv/native/gpui_nif_vanilla-inspect.so",
            "tmp",
            "erl_crash.dump",
            "bin/erl_crash.dump"
          ],
          do: refute(left_out in tree, "#{left_out} is packaged")
    end

    test "changes nothing in the release, and leaves only the packages in the output folder",
         %{app: app, output: output} do
      before = tree(app.release_dir)
      assert {:ok, result} = Linux.package(app, output)

      assert tree(app.release_dir) == before

      assert Enum.sort(File.ls!(output)) ==
               Enum.sort(Enum.map([result.deb, result.tarball], &Path.basename/1))
    end

    test "works from and into folders with awkward names", %{app: app, tmp_dir: tmp} do
      odd = Path.join(tmp, ~S|a "b" $c [d] {e,f} * é|)
      File.mkdir_p!(odd)
      File.rename!(app.release_dir, Path.join(odd, "release"))
      File.rename!(app.icons_dir, Path.join(odd, "icons"))
      app = %{app | release_dir: Path.join(odd, "release"), icons_dir: Path.join(odd, "icons")}

      assert {:ok, result} = Linux.package(app, Path.join(odd, "dist"))
      assert run!(result.deb, "dpkg-deb", ["--contents"]) =~ "48x48/apps/#{@id}.png"
    end

    test "warns of a maintainer without an address", %{app: app, output: output} do
      assert {:ok, %{warnings: [warning | _tools]}} =
               Linux.package(%{app | publisher: "Example Co"}, output)

      assert warning =~ ~s("Example Co", has no address)

      assert {:ok, result} = Linux.package(app, output, maintainer: "Me <me@example.com>")
      assert field(result.deb, "Maintainer") == "Me <me@example.com>"
      refute Enum.any?(result.warnings, &(&1 =~ "address"))
    end

    test "refuses a file that needs a newer glibc than allowed", %{app: app, output: output} do
      assert {:error, message} = Linux.package(app, output, max_glibc: "2.2")
      assert message =~ "newer glibc than 2.2"
      assert message =~ ~r"erts-17.1/bin/beam.smp needs 2\.\d+"
      assert message =~ "lib/my_notes-1.2.0-rc.1/priv/helper.so"
      assert File.ls!(output) == []

      assert {:ok, _result} = Linux.package(app, output, max_glibc: "2.999")
    end
  end

  describe "package/3 refuses" do
    test "a folder without a release", %{app: app, output: output} do
      assert {:error, message} = Linux.package(%{app | release_dir: "/nowhere"}, output)
      assert message =~ "No release of my_notes in /nowhere"
    end

    test "a release of another version", %{app: app, output: output} do
      assert {:error, message} = Linux.package(%{app | version: "1.2.0"}, output)
      assert message =~ "holds version 1.2.0-rc.1, not 1.2.0"
    end

    test "a release with files of an earlier one", %{app: app, output: output} do
      put(app.release_dir, "lib/my_notes-1.1.0/ebin/my_notes.app", "", 0o644)
      put(app.release_dir, "releases/1.1.0/env.sh", "", 0o644)
      put(app.release_dir, "erts-16.0/bin/beam.smp", "", 0o755)

      assert {:error, message} = Linux.package(app, output)
      assert message =~ "erts-16.0, lib/my_notes-1.1.0, releases/1.1.0"
    end

    test "a release without Erlang", %{app: app, output: output} do
      File.rm_rf!(Path.join(app.release_dir, "erts-17.1"))
      assert {:error, message} = Linux.package(app, output)
      assert message =~ "include_erts"
    end

    test "a release for another system", %{app: app, output: output} do
      put(app.release_dir, "erts-17.1/bin/beam.smp", <<0xCFFAEDFE::32, 0::256>>, 0o755)
      assert {:error, message} = Linux.package(app, output)
      assert message =~ "beam.smp isn't a Linux program"
    end

    test "a release that turns distribution on", %{app: app, output: output} do
      env = Path.join(app.release_dir, "releases/1.2.0-rc.1/env.sh")

      for line <- ["export RELEASE_DISTRIBUTION=name", ~S(  RELEASE_DISTRIBUTION="sname")] do
        File.write!(env, "export RELEASE_DISTRIBUTION=none\n#{line}\n")
        assert {:error, message} = Linux.package(app, output)
        assert message =~ "turns Erlang distribution on"
      end

      File.write!(env, ~s(export RELEASE_DISTRIBUTION="none"\n))
      assert {:ok, _result} = Linux.package(app, output)
    end

    test "a development build", %{app: app, output: output} do
      native = Path.join(app.release_dir, "lib/gpui_native-0.3.0/priv/native")
      File.rm!(Path.join(native, "gpui_nif_vanilla.so"))

      assert {:error, message} = Linux.package(app, output)
      assert message =~ "MIX_ENV=prod"
    end

    test "an app without icons", %{app: app, output: output} do
      assert {:error, message} = Linux.package(%{app | identifier: "com.example.other"}, output)
      assert message =~ "mix gpui.icon --platforms"
    end
  end

  describe "tools" do
    test "missing ones are named together, with how to get them", %{app: app} = context do
      with_path(context, @tools -- ["dpkg-shlibdeps", "strip"], fn ->
        assert {:error, message} = Linux.package(app, context.output)
        assert message =~ "Not found: dpkg-shlibdeps, strip."
        assert message =~ "sudo apt install dpkg-dev binutils"
      end)
    end

    # tar runs last, when the .deb is already made. dpkg-deb uses it too, to read.
    for {tool, args} <- [
          {"readelf", ""},
          {"dpkg-shlibdeps", ""},
          {"dpkg-deb", "--build"},
          {"tar", "-czf"}
        ] do
      test "when #{tool} fails, its message is passed on and nothing is left", context do
        broken = Path.join(context.tmp_dir, "broken")

        script = """
        #!/bin/sh
        case "$*" in *#{unquote(args)}*) echo 'disk full' >&2; exit 3 ;; esac
        exec #{System.find_executable(unquote(tool))} "$@"
        """

        put(broken, unquote(tool), script, 0o755)

        with_env("PATH", broken <> ":" <> System.get_env("PATH"), fn ->
          assert {:error, message} = Linux.package(context.app, context.output)
          assert message =~ "#{unquote(tool)} failed (exit 3):\ndisk full"
          assert File.ls!(context.output) == []
        end)
      end
    end
  end

  describe "glibc_needed/1" do
    test "is the newest version among those needed" do
      output = """
      Version symbols section '.gnu.version' contains 3 entries:
        000:   0 (*local*)       2 (GLIBC_2.99)   3 (GLIBC_2.34)

      Version needs section '.gnu.version_r' contains 1 entry:
       Addr: 0x0000000000000b00  Offset: 0x00000b00  Link: 7 (.dynstr)
        000000: Version: 1  File: libc.so.6  Cnt: 4
        0x0010:   Name: GLIBC_2.9  Flags: none  Version: 6
        0x0020:   Name: GLIBC_2.34  Flags: none  Version: 5
        0x0030:   Name: GLIBC_PRIVATE  Flags: none  Version: 4
        0x0040:   Name: GLIBC_2.2.5  Flags: none  Version: 2
        0x0050:   Name: GCC_3.0  Flags: none  Version: 2
      """

      assert Linux.glibc_needed(output) == "2.34"
      assert Linux.glibc_needed(output <> "  Name: GLIBC_ABI_DT_RELR  Flags: none") == "2.36"
      assert Linux.glibc_needed("No version information found in this file.") == nil
    end

    property "no version needed is newer" do
      versions = StreamData.list_of(StreamData.integer(0..60), min_length: 1, max_length: 8)

      check all(minors <- versions) do
        output = Enum.map_join(minors, "\n", &"  0x0010:   Name: GLIBC_2.#{&1}  Flags: none")
        assert Linux.glibc_needed(output) == "2.#{Enum.max(minors)}"
      end
    end
  end

  property "dpkg sorts packages as semantic versioning does" do
    check all(left <- version(), right <- version(), max_runs: 60) do
      relation = %{lt: "lt", eq: "eq", gt: "gt"}[Version.compare(left, right)]
      versions = [Files.debian_version(left), relation, Files.debian_version(right)]
      assert {"", 0} = System.cmd("dpkg", ["--compare-versions" | versions])
    end
  end

  property "sh reads a quoted text back" do
    check all(text <- line(), max_runs: 50) do
      assert {^text, 0} = System.cmd("sh", ["-c", "printf %s " <> Files.shell_quote(text)])
    end
  end

  describe "launch" do
    test "writes in the user's folders, whatever another app's release has set", context do
      home = Path.join(context.tmp_dir, "home")
      runtime = Path.join(context.tmp_dir, "runtime")
      File.mkdir_p!(runtime)
      {:ok, result} = Linux.package(context.app, context.output)
      launch = Path.join([unpack(result.tarball, context.tmp_dir), "lib/my_notes/launch"])
      start = Path.join(Path.dirname(launch), "bin/my_notes")
      dump = home <> "/.cache/my_notes/erl_crash.dump"
      theirs = [RELEASE_VSN: "9", RELEASE_TMP: "/theirs", RELEASE_DISTRIBUTION: "name"]

      in_runtime = [HOME: home, XDG_CACHE_HOME: nil, XDG_RUNTIME_DIR: runtime] ++ theirs
      {uid, 0} = System.cmd("id", ["-u"])
      tmp = runtime <> "/my_notes-" <> String.trim(uid)
      assert started(launch, in_runtime) == ["start", start, tmp, dump, "none", "unset"]
      assert Bitwise.band(File.stat!(tmp).mode, 0o777) == 0o700

      without = Keyword.replace!(in_runtime, :XDG_RUNTIME_DIR, nil)
      tmp = home <> "/.cache/my_notes/tmp"
      assert started(launch, without) == ["start", start, tmp, dump, "none", "unset"]
      assert Bitwise.band(File.stat!(tmp).mode, 0o777) == 0o700
    end
  end

  describe "install.sh and uninstall.sh" do
    setup %{app: app, output: output, tmp_dir: tmp} do
      {:ok, result} = Linux.package(app, output)
      {:ok, unpacked: unpack(result.tarball, tmp), home: Path.join(tmp, "home")}
    end

    property "in any folder: the entry starts the app, and removing it leaves what was there",
             context do
      present =
        StreamData.list_of(
          StreamData.member_of([
            "bin/mine",
            "lib/theirs/file",
            "share/applications/other.desktop",
            "share/icons/hicolor/48x48/apps/other.png",
            "share/metainfo/other.xml"
          ])
        )

      check all(name <- folder_name(), present <- present, max_runs: 25) do
        parent = Path.join(context.tmp_dir, "prefixes")
        prefix = Path.join(parent, name)
        File.rm_rf!(parent)
        File.mkdir_p!(parent)

        for path <- present, do: put(prefix, path, "theirs", 0o644)

        before = tree(parent)
        assert {_said, 0} = install(context, [prefix])

        program = entry_program(Path.join(prefix, "share/applications/#{@id}.desktop"))
        assert program == Path.join(prefix, "bin/my_notes")
        assert ["start", start | _rest] = started(program, HOME: context.home)
        assert start == Path.join(prefix, "lib/my_notes/bin/my_notes")

        installed = tree(parent)
        assert {_said, 0} = install(context, [prefix])
        assert tree(parent) == installed

        assert {"My Notes is removed.\n", 0} = uninstall(prefix)
        assert tree(parent) == before
      end
    end

    test "goes to ~/.local without a folder, and to a relative one", context do
      assert {_said, 0} = install(context, [])
      assert File.regular?(Path.join(context.home, ".local/lib/my_notes/launch"))

      assert {_said, 0} = install(context, ["below/here"])
      program = Path.join(context.tmp_dir, "below/here/bin/my_notes")

      assert entry_program(
               Path.join(context.tmp_dir, "below/here/share/applications/#{@id}.desktop")
             ) == program
    end

    test "refuses a folder that the app wouldn't start from, or none", context do
      before = tree(context.tmp_dir)

      for folder <- ["a%b", "a=b", "a\\b", "a\nb", "a\n", "a\tb", "", "-x", "--help"] do
        assert {_said, 1} = install(context, [folder]), "accepted #{inspect(folder)}"
      end

      assert tree(context.tmp_dir) == before
    end

    test "leaves alone a folder or program of the same name that isn't the app", context do
      for path <- ["lib/my_notes/file", "bin/my_notes"] do
        prefix = Path.join(context.tmp_dir, "theirs")
        File.rm_rf!(prefix)
        put(prefix, path, "theirs", 0o644)
        before = tree(prefix)

        assert {said, 1} = install(context, [prefix])
        assert said =~ "exists and isn't this app"
        assert tree(prefix) == before
      end
    end

    test "an update removes what the new version no longer has", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      assert {_said, 0} = install(context, [prefix])
      put(prefix, "lib/my_notes/old", "", 0o644)

      File.rm_rf!(Path.join(context.app.icons_dir, "hicolor/48x48"))
      {:ok, result} = Linux.package(context.app, context.output)
      newer = Path.join(context.tmp_dir, "newer")
      assert {_said, 0} = install(%{context | unpacked: unpack(result.tarball, newer)}, [prefix])

      refute File.exists?(Path.join(prefix, "lib/my_notes/old"))
      refute File.exists?(Path.join(prefix, "share/icons/hicolor/48x48"))
      assert File.exists?(Path.join([prefix, "share", "icons", icon(256)]))

      assert {_said, 0} = uninstall(prefix)
      refute File.exists?(prefix)
    end

    test "an update that can't be copied keeps the installed version", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      assert {_said, 0} = install(context, [prefix])
      before = tree(prefix)
      File.rm_rf!(Path.join(context.unpacked, "lib"))

      assert {_said, 1} = install(context, [prefix])
      assert tree(prefix) == before
    end

    test "uninstall.sh does nothing where the app wasn't installed, or once moved", context do
      before = tree(context.unpacked)
      assert {said, 1} = uninstall(context.unpacked)
      assert said =~ "isn't installed in"
      assert tree(context.unpacked) == before

      prefix = Path.join(context.tmp_dir, "prefix")
      assert {_said, 0} = install(context, [prefix])
      moved = Path.join(context.tmp_dir, "moved")
      File.rename!(prefix, moved)
      before = tree(moved)
      assert {said, 1} = uninstall(moved)
      assert said =~ "has been moved"
      assert tree(moved) == before
    end

    test "works when lib and bin are links to other places", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      elsewhere = Path.join(context.tmp_dir, "elsewhere")
      File.mkdir_p!(prefix)

      for folder <- ["lib", "programs", "bin"], do: File.mkdir_p!(Path.join(elsewhere, folder))
      File.ln_s!(Path.join(elsewhere, "lib"), Path.join(prefix, "lib"))
      File.ln_s!(Path.join(elsewhere, "programs"), Path.join(prefix, "bin"))
      put(elsewhere, "bin/my_notes", "theirs", 0o755)
      before = tree(context.tmp_dir)

      assert {_said, 0} = install(context, [prefix])
      assert ["start" | _rest] = started(Path.join(prefix, "bin/my_notes"), HOME: context.home)
      File.rm_rf!(context.home)

      assert {_said, 0} = uninstall(prefix)
      assert tree(context.tmp_dir) == before
    end

    test "refreshes an icon cache that is there, and never makes one", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      icons = Path.join(prefix, "share/icons/hicolor")
      cache = Path.join(icons, "icon-theme.cache")
      assert {_said, 0} = install(context, [prefix])
      refute File.exists?(cache)
      assert {_said, 0} = uninstall(prefix)

      # A stand-in, as GTK isn't on every machine: it notes how it was called.
      File.mkdir_p!(icons)
      File.write!(cache, "old")
      bin = Path.join(context.tmp_dir, "gtk")
      put(bin, "gtk-update-icon-cache", "#!/bin/sh\necho \"$*\" > '#{cache}'\n", 0o755)

      with_env("PATH", bin <> ":" <> System.get_env("PATH"), fn ->
        assert {_said, 0} = install(context, [prefix])
        assert File.read!(cache) == "-q -f -t #{icons}\n"
        File.write!(cache, "old")
        assert {_said, 0} = uninstall(prefix)
        assert File.read!(cache) == "-q -f -t #{icons}\n"
      end)
    end
  end

  defp icon(size), do: "hicolor/#{size}x#{size}/apps/#{@id}.png"

  defp put(root, path, content, mode) do
    path = Path.join(root, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    File.chmod!(path, mode)
  end

  # Every path below `root` with its kind, mode and content.
  defp tree(root) do
    for path <- Path.wildcard(escape_wildcard(root) <> "/**", match_dot: true), into: %{} do
      stat = File.lstat!(path)

      content =
        case stat.type do
          :regular -> File.read!(path)
          :symlink -> File.read_link!(path)
          :directory -> nil
        end

      {Path.relative_to(path, root), {stat.type, stat.mode, content}}
    end
  end

  defp escape_wildcard(path), do: String.replace(path, ~r/[\[\]{}*?,\\]/, "\\\\\\0")

  defp run!(package, tool, args, more \\ []) do
    {output, 0} = System.cmd(tool, args ++ [package | more])
    output
  end

  defp field(deb, name), do: deb |> run!("dpkg-deb", ["-f"], [name]) |> String.trim()

  # drwxr-xr-x root/root         0 2026-12-30 11:08 ./opt/
  defp deb_entry(line) do
    [mode, owner, _size, _date, _time, path] = String.split(line, ~r/\s+/, parts: 6)
    {String.trim_trailing(path, "/"), {mode, owner}}
  end

  defp unpack(tarball, folder) do
    File.mkdir_p!(folder)
    {_output, 0} = System.cmd("tar", ["-xzf", tarball, "-C", folder])
    Path.join(folder, Path.basename(tarball, ".tar.gz"))
  end

  defp install(context, args) do
    System.cmd(Path.join(context.unpacked, "install.sh"), args,
      cd: context.tmp_dir,
      env: [{"HOME", context.home}, {"CDPATH", "/usr"}],
      stderr_to_stdout: true
    )
  end

  defp uninstall(prefix),
    do: System.cmd(Path.join(prefix, "lib/my_notes/uninstall.sh"), [], stderr_to_stdout: true)

  defp started(program, env) do
    env = for {name, value} <- env, do: {Atom.to_string(name), value}
    {output, 0} = System.cmd(program, [], env: env)
    String.split(output, "\n", trim: true)
  end

  # Reads Exec= back as the Desktop Entry Specification says to: first the escapes of a string
  # value, then those of a quoted argument.
  defp entry_program(entry) do
    [_line, value] = Regex.run(~r/^Exec=(.*)$/m, File.read!(entry))
    refute value =~ "%"
    # Every backslash is doubled. GLib forgives a single one, the specification doesn't.
    refute String.replace(value, "\\\\", "") =~ "\\"
    argument = String.replace(value, "\\\\", "\\")
    assert [_all, quoted] = Regex.run(~r/\A"((?:[^"`$\\]|\\["`$\\])*)"\z/u, argument)
    Regex.replace(~r/\\(["`$\\])/, quoted, "\\1")
  end

  # PATH with only `tools` on it.
  defp with_path(context, tools, fun) do
    folder = Path.join(context.tmp_dir, "path")
    File.mkdir_p!(folder)
    for tool <- tools, do: File.ln_s!(System.find_executable(tool), Path.join(folder, tool))
    with_env("PATH", folder, fun)
  end

  defp with_env(name, value, fun) do
    before = System.fetch_env!(name)
    System.put_env(name, value)

    try do
      fun.()
    after
      System.put_env(name, before)
    end
  end
end
