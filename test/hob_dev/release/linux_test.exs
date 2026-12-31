defmodule HobDev.Release.LinuxTest do
  # Not async: some tests change PATH.
  use ExUnit.Case, async: false
  use ExUnitProperties

  import HobDev.Release.TestSupport

  alias HobDev.Release.Linux
  alias HobDev.Release.Linux.Files
  alias HobDev.Release.Notices

  @moduletag :tmp_dir

  if :os.type() != {:unix, :linux} do
    @moduletag skip: "packages for Linux are made on Linux"
  end

  @id "com.example.sample-notes"
  @tools ~w(dpkg-deb dpkg-query dpkg-shlibdeps readelf strip tar)
  @arch if :erlang.system_info(:system_architecture) |> to_string() =~ ~r/^aarch64/,
          do: {"arm64", "arm64"},
          else: {"amd64", "x64"}

  # Small programs that need each other, and two versions of the app, packaged once.
  setup_all do
    folder = Path.join(System.tmp_dir!(), "hob_dev-linux-test-#{System.pid()}")
    File.rm_rf!(folder)
    on_exit(fn -> File.rm_rf!(folder) end)
    programs = programs(Path.join(folder, "programs"))

    older = fixture(Path.join(folder, "older"), programs, version: "1.1.0")
    put(older.release_dir, "old", "", 0o644)
    newer = fixture(Path.join(folder, "newer"), programs, [])
    File.rm_rf!(Path.join(newer.icons_dir, "hicolor/48x48"))

    [older, newer] =
      for app <- [older, newer] do
        {:ok, result} = Linux.package(app, Path.join(folder, "dist"))
        unpack(result.tarball, folder)
      end

    {:ok, programs: programs, older: older, newer: newer}
  end

  # Everything a test starts gets these, so nothing lands in the folders of whoever runs it.
  setup %{tmp_dir: tmp, programs: programs} do
    names = ~w(HOME CDPATH) ++ for {"XDG_" <> _rest = name, _value} <- System.get_env(), do: name
    before = Map.new(names, &{&1, System.get_env(&1)})
    home = Path.join(tmp, "home")
    runtime = Path.join(tmp, "runtime")
    File.mkdir_p!(home)
    File.mkdir_p!(runtime)
    System.put_env(Map.new(names, &{&1, nil}))
    # CDPATH, as some shells export it and then cd goes elsewhere.
    System.put_env(%{"HOME" => home, "XDG_RUNTIME_DIR" => runtime, "CDPATH" => "/usr"})

    on_exit(fn ->
      System.delete_env("XDG_RUNTIME_DIR")
      System.put_env(before)
    end)

    app = fixture(tmp, programs, [])
    {:ok, app: app, output: Path.join(tmp, "dist"), home: home, runtime: runtime}
  end

  # A release as far as packaging looks at one. It starts as a real one does, through env.sh,
  # vm.args and the real erlexec, up to a beam.smp that only says how it was started.
  defp fixture(folder, programs, overrides) do
    release = Path.join(folder, "release")

    app =
      [version: "1.2.0-rc.1", publisher: "Example Co <hello@example.com>"]
      |> Keyword.merge(release_dir: release, icons_dir: Path.join(folder, "icons"))
      |> Keyword.merge(overrides)
      |> sample_app()

    version = app.version

    for file <- ~w(beam.smp beam.debug.smp),
        do: put(release, "erts-17.1/bin/#{file}", File.read!(programs.program), 0o755)

    erlexec =
      Path.join([:code.root_dir(), "erts-#{:erlang.system_info(:version)}", "bin/erlexec"])

    put(release, "erts-17.1/bin/erlexec", File.read!(erlexec), 0o755)

    put(
      release,
      "erts-17.1/bin/erl",
      ~S"""
      #!/bin/sh
      export BINDIR=$(dirname "$0") EMU=beam PROGNAME=erl
      export ROOTDIR=$(dirname "$(dirname "$BINDIR")")
      exec "$BINDIR/erlexec" "$@"
      """,
      0o755
    )

    # It isn't to be started, nor shipped.
    put(release, "erts-17.1/bin/epmd", "#!/bin/sh\ntouch '#{folder}/epmd-ran'\n", 0o755)
    put(release, "lib/sample_notes-#{version}/ebin/sample_notes.app", "", 0o600)

    for {file, source} <- [{"libouter.so", "outer"}, {"libinner.so.1", "inner"}],
        do:
          put(
            release,
            "lib/sample_notes-#{version}/priv/#{file}",
            File.read!(programs[source]),
            0o755
          )

    for file <- ~w(hob_nif.so hob_nif_vanilla.so hob_nif_vanilla-inspect.so),
        do: put(release, "lib/hob_native-0.3.0/priv/native/#{file}", "", 0o755)

    put(release, "releases/start_erl.data", "17.1 #{version}", 0o600)
    put(release, "releases/COOKIE", "cookie", 0o600)
    put(release, "releases/#{version}/env.sh", "# export RELEASE_DISTRIBUTION=name\n", 0o600)
    put(release, "releases/#{version}/vm.args", "## -sname is set by env.sh\n+Bd\n", 0o600)

    put(
      release,
      "releases/#{version}/sample_notes.rel",
      ~s({release,{"sample_notes","#{version}"},{erts,"17.1"},[{sample_notes,"#{version}",permanent}]}.),
      0o600
    )

    put(
      release,
      "bin/sample_notes",
      ~S"""
      #!/bin/sh
      set -e
      root=$(dirname "$(dirname "$0")")
      version=${RELEASE_VSN:-$(cut -d' ' -f2 "$root/releases/start_erl.data")}
      . "$root/releases/$version/env.sh"
      name="-${RELEASE_DISTRIBUTION:-sname} sample_notes"
      if [ "$RELEASE_DISTRIBUTION" = none ]; then name=; fi
      exec "$root/erts-17.1/bin/erl" -noshell $ELIXIR_ERL_OPTIONS $name \
        -args_file "$root/releases/$version/vm.args" -extra --no-halt "$1"
      """,
      0o755
    )

    for file <- ~w(tmp/sample_notes.runtime.config erl_crash.dump bin/erl_crash.dump),
        do: put(release, file, "secret", 0o600)

    for size <- [48, 256], do: put(app.icons_dir, icon(size), "png #{version}", 0o600)
    app
  end

  # `outer` needs `inner` and looks beside itself. `strayed` and `unversioned` need libraries of
  # this folder, which is on no other computer.
  defp programs(folder) do
    File.mkdir_p!(folder)
    source = Path.join(folder, "source.c")

    File.write!(source, """
    #include <stdio.h>
    #include <string.h>
    #include <unistd.h>
    extern char **environ;
    int in_none_of_the_others_#{System.unique_integer([:positive])}(void) { return puts("x"); }
    #ifdef PROGRAM
    int main(int argc, char **argv) {
      char path[4096] = {0};
      if (readlink("/proc/self/exe", path, sizeof path - 1) < 0) return 1;
      printf("%s %s\\n", path, argv[argc - 1]);
      for (char **e = environ; *e; e++)
        if (!strncmp(*e, "RELEASE_", 8) || !strncmp(*e, "ERL_", 4) || !strncmp(*e, "ELIXIR_", 7))
          puts(*e);
      return 0;
    }
    #endif
    """)

    build = fn name, args ->
      path = Path.join(folder, name)

      {output, status} =
        System.cmd("cc", ["-g", "-o", path, source] ++ args, stderr_to_stdout: true)

      assert status == 0, "The C compiler that these tests need failed:\n" <> output
      path
    end

    library = ["-shared", "-fPIC", "-Wl,--no-as-needed"]
    inner = build.("libinner.so.1", library ++ ["-Wl,-soname,libinner.so.1"])
    plain = build.("libplain.so", library ++ ["-Wl,-soname,libplain.so"])

    %{
      :program => build.("program", ["-DPROGRAM"]),
      "inner" => inner,
      "outer" => build.("libouter.so", library ++ [inner, "-Wl,-rpath,$ORIGIN"]),
      "strayed" => build.("libstrayed.so", library ++ [inner, "-Wl,-rpath," <> folder]),
      "unversioned" => build.("libunversioned.so", library ++ [plain, "-Wl,-rpath," <> folder])
    }
  end

  describe "package/3" do
    test "makes a .deb of root's files that everyone can read", %{app: app, output: output} do
      assert {:ok, result} = Linux.package(app, output)
      {debian, tarball} = @arch
      assert Path.basename(result.deb) == "sample-notes_1.2.0~rc.1_#{debian}.deb"
      assert Path.basename(result.tarball) == "sample_notes-1.2.0-rc.1-linux-#{tarball}.tar.gz"
      assert field(result.deb, "Architecture") == debian

      listing = result.deb |> run!("dpkg-deb", ["--contents"]) |> String.split("\n", trim: true)
      files = Map.new(listing, &deb_entry/1)

      for {path, {mode, owner}} <- files do
        assert owner == "root/root"

        assert mode in ["drwxr-xr-x", "-rwxr-xr-x", "-rw-r--r--", "lrwxrwxrwx"],
               "#{path} is #{mode}"
      end

      assert {"-rw-r--r--", _root} = files["./opt/sample_notes/releases/COOKIE"]
      assert {"-rwxr-xr-x", _root} = files["./opt/sample_notes/launch"]
      assert {"lrwxrwxrwx", _root} = files["./usr/bin/sample_notes -> /opt/sample_notes/launch"]
      assert files["./usr/share/applications/#{@id}.desktop"]
      assert files["./usr/share/metainfo/#{@id}.metainfo.xml"]
      assert files["./usr/share/icons/hicolor/48x48/apps/#{@id}.png"]
      assert files["./usr/share/icons/hicolor/256x256/apps/#{@id}.png"]

      assert field(result.deb, "Package") == "sample-notes"
      assert field(result.deb, "Version") == "1.2.0~rc.1"
      assert field(result.deb, "Depends") == result.depends
      assert result.depends =~ ~r/\Alibc6 \(>= [\d.]+\)\z/
      assert result.glibc =~ ~r/\A2\.\d+/
    end

    test "leaves out what only a developer needs, or what a run left behind",
         %{app: app, output: output, tmp_dir: tmp} do
      assert {:ok, result} = Linux.package(app, output)
      run!(result.deb, "dpkg-deb", ["-x"], [Path.join(tmp, "deb")])
      tree = Map.keys(files_in(Path.join(tmp, "deb/opt/sample_notes")))

      assert "erts-17.1/bin/beam.smp" in tree

      left_out =
        ~w(erts-17.1/bin/beam.debug.smp erts-17.1/bin/epmd tmp erl_crash.dump bin/erl_crash.dump)

      nifs =
        for file <- ["", "_vanilla", "_vanilla-inspect"],
            do: "lib/hob_native-0.3.0/priv/native/hob_nif#{file}.so"

      {kept, unused} = Enum.split_with(nifs, &(&1 =~ "_vanilla.so"))
      for file <- kept, do: assert(file in tree)
      for file <- left_out ++ unused, do: refute(file in tree, "#{file} is packaged")
    end

    test "carries the licence notices, and says what they lack", context do
      %{app: app, output: output, tmp_dir: tmp} = context
      {:ok, notices} = Notices.collect(app.release_dir)
      assert {:ok, result} = Linux.package(app, output)

      assert notices.warnings != []
      assert notices.warnings -- result.warnings == []

      deb = Path.join(tmp, "deb")
      run!(result.deb, "dpkg-deb", ["-x"], [deb])
      assert File.read!(Path.join(deb, "usr/share/doc/sample-notes/copyright")) == notices.text

      # In the app's own folder and nowhere else, so that uninstall.sh takes it away.
      prefix = Path.join(tmp, "prefix")
      assert {_output, 0} = install(unpack(result.tarball, tmp), [prefix])
      file = Path.join(prefix, "lib/sample_notes/THIRD-PARTY-NOTICES.txt")
      assert File.read!(file) == notices.text
      refute File.exists?(Path.join(prefix, "share/doc"))
      assert {_output, 0} = uninstall(prefix)
      refute File.exists?(prefix)
    end

    test "strips Erlang's programs and the libraries, and says how large all of it is",
         %{app: app, output: output, tmp_dir: tmp, programs: programs} do
      priv = "lib/sample_notes-1.2.0-rc.1/priv"
      put(app.release_dir, priv <> "/program", File.read!(programs.program), 0o755)
      assert {:ok, result} = Linux.package(app, output)
      deb = Path.join(tmp, "deb")
      run!(result.deb, "dpkg-deb", ["-x"], [deb])

      debug_info? = fn file ->
        path = Path.join([deb, "opt/sample_notes", file])
        {sections, 0} = System.cmd("readelf", ["--sections", "--wide", path])
        sections =~ ".debug_info"
      end

      for file <- ["erts-17.1/bin/beam.smp", priv <> "/libouter.so", priv <> "/libinner.so.1"],
          do: refute(debug_info?.(file), "#{file} isn't stripped")

      assert debug_info?.(priv <> "/program")

      # As dpkg-gencontrol counts: whole kilobytes for a file, one for anything else.
      sizes =
        for {_path, {type, _mode, content}} <- files_in(deb),
            do: if(type == :regular, do: ceil(byte_size(content) / 1024), else: 1)

      assert_in_delta String.to_integer(field(result.deb, "Installed-Size")), Enum.sum(sizes), 1
    end

    test "changes nothing in the release, and leaves only the packages in the output folder",
         %{app: app, output: output} do
      before = files_in(app.release_dir)
      assert {:ok, result} = Linux.package(app, output)

      assert files_in(app.release_dir) == before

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
      assert message =~ "lib/sample_notes-1.2.0-rc.1/priv/libouter.so"
      assert File.ls!(output) == []

      assert {:ok, _result} = Linux.package(app, output, max_glibc: "2.999")
    end

    test "can run twice at once", %{app: app, output: output} do
      results =
        Task.await_many(
          for(_time <- 1..2, do: Task.async(fn -> Linux.package(app, output) end)),
          60_000
        )

      assert [{:ok, same}, {:ok, same}] = results
      assert [_deb, _tarball] = File.ls!(output)
    end
  end

  describe "package/3 with libraries" do
    test "needs none of its own from Debian, wherever the release is", context do
      link = Path.join(context.tmp_dir, "link")
      File.mkdir_p!(context.output)
      File.ln_s!(context.output, link)
      assert {:ok, result} = Linux.package(context.app, link)
      refute result.depends =~ "inner"
    end

    test "refuses a file that needs one from this computer, with or without a version", context do
      for {library, needed} <- [{"strayed", "libinner.so.1"}, {"unversioned", "libplain.so"}] do
        app = with_library(context, library)
        assert {:error, message} = Linux.package(app, context.output)

        assert message =~
                 "programs/#{needed}, which opt/sample_notes/lib/sample_notes-1.2.0-rc.1/priv/library.so"

        assert message =~ "neither where the release looks for them nor in a Debian package"

        assert File.ls!(context.output) == []
      end
    end

    test "refuses one that is shipped where its user doesn't look, or not at all", context do
      priv = Path.join(context.app.release_dir, "lib/sample_notes-1.2.0-rc.1/priv")
      File.mkdir_p!(Path.join(priv, "elsewhere"))
      File.rename!(Path.join(priv, "libinner.so.1"), Path.join(priv, "elsewhere/libinner.so.1"))
      assert {:error, elsewhere} = Linux.package(context.app, context.output)
      File.rm_rf!(Path.join(priv, "elsewhere"))
      assert {:error, nowhere} = Linux.package(context.app, context.output)

      for message <- [elsewhere, nowhere],
          do: assert(message =~ ~r"\nlibinner\.so\.1, which \S+priv/libouter\.so needs\n")
    end

    test "refuses a link to one that is outside the release", context do
      library =
        Path.join(context.app.release_dir, "lib/sample_notes-1.2.0-rc.1/priv/libinner.so.1")

      File.rm!(library)
      File.ln_s!(context.programs["inner"], library)
      assert {:error, message} = Linux.package(context.app, context.output)
      assert message =~ ~r"priv/libinner\.so\.1, which \S+priv/libouter\.so needs\n"
    end

    test "doesn't take an answer that it can't read for a good one", context do
      # What dpkg-shlibdeps says besides its result makes no difference, for one that it lets pass.
      app = with_library(context, "unversioned")
      quiet = "#!/bin/sh\necho 'shlibs:Depends=libc6 (>= 2.34)'\n"
      put(context.tmp_dir, "quiet/dpkg-shlibdeps", quiet, 0o755)

      with_first_on_path(Path.join(context.tmp_dir, "quiet"), fn ->
        assert {:error, message} = Linux.package(app, context.output)
        assert message =~ "programs/libplain.so"
      end)

      for {tool, says, expected} <- [
            {"readelf", "s/NEEDED/WANTED/", "Can't read what beam.smp needs"},
            {"readelf", "s/GLIBC_/LIBC-/", "Can't read what beam.smp needs"},
            {"dpkg-query", "s/: / is where you find /", "libc.so.6, which"},
            {"dpkg-query", "s/^[^ ]*: /diversion by other from: /", "libc.so.6, which"},
            {"dpkg-shlibdeps", "s/Depends/Needs/", "found no dependencies"}
          ] do
        folder = Path.join(context.tmp_dir, "reworded-#{:erlang.phash2({tool, says})}")
        real = System.find_executable(tool)
        put(folder, tool, "#!/bin/sh\n#{real} \"$@\" 2>&1 | sed '#{says}'\n", 0o755)

        with_first_on_path(folder, fn ->
          assert {:error, message} =
                   Linux.package(fixture(folder, context.programs, []), context.output)

          assert message =~ expected
        end)
      end
    end

    defp with_library(context, library) do
      file = "lib/sample_notes-1.2.0-rc.1/priv/library.so"
      put(context.app.release_dir, file, File.read!(context.programs[library]), 0o755)
      context.app
    end
  end

  describe "package/3 refuses" do
    test "a folder without a release", %{app: app, output: output} do
      assert {:error, message} = Linux.package(%{app | release_dir: "/nowhere"}, output)
      assert message =~ "No release of sample_notes in /nowhere"
    end

    test "a release of another version", %{app: app, output: output} do
      assert {:error, message} = Linux.package(%{app | version: "1.2.0"}, output)
      assert message =~ "holds version 1.2.0-rc.1, not 1.2.0"
    end

    test "a release with files of an earlier one", %{app: app, output: output} do
      put(app.release_dir, "lib/sample_notes-1.1.0/ebin/sample_notes.app", "", 0o644)
      put(app.release_dir, "releases/1.1.0/env.sh", "", 0o644)
      put(app.release_dir, "erts-16.0/bin/beam.smp", "", 0o755)

      assert {:error, message} = Linux.package(app, output)
      assert message =~ "erts-16.0, lib/sample_notes-1.1.0, releases/1.1.0"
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

    test "a release that would start a node, wherever it says so", context do
      %{app: app, output: output, tmp_dir: tmp} = context
      nested = Path.join(tmp, "nested.args")
      File.write!(nested, "-sname notes\n")
      File.write!(Path.join(tmp, "outer.args"), "-args_file #{nested}\n")

      for {file, line} <- [
            {"env.sh", "export RELEASE_DISTRIBUTION=name"},
            {"env.sh", ~S(D=DISTRIBUTION; eval "export RELEASE_$D=sname")},
            {"env.sh", ~S(export ERL_FLAGS="-sname notes")},
            {"env.sh", ~S(export ERL_AFLAGS="+Bd -name notes@127.0.0.1")},
            {"env.sh", ~S(export ERL_ZFLAGS="-sname notes")},
            {"env.sh", ~S(export ELIXIR_ERL_OPTIONS="-sname notes")},
            {"vm.args", "-sname notes"},
            {"vm.args", "+Bd -name notes@127.0.0.1"},
            {"vm.args", "-args_file #{Path.join(tmp, "outer.args")}"},
            # As erlexec lists them, the line break makes a line that is -extra.
            {"vm.args", ~s(-config "a\n-extra"\n-sname notes)},
            {"env.sh", ~S(export ERL_FLAGS="-extra -sname notes")}
          ] do
        with_line(app, file, line, fn ->
          assert {:error, message} = Linux.package(app, output), "accepted #{line}"
          assert message =~ "turns Erlang distribution on"
          refute message =~ "epmd"
          refute File.exists?(Path.join(tmp, "epmd-ran"))
          assert File.ls!(output) == []
        end)
      end

      for {file, line} <- [
            {"env.sh", ~s(export RELEASE_DISTRIBUTION="none")},
            {"env.sh", ~S(export RELEASE_DISTRIBUTION="${RELEASE_DISTRIBUTION:-none}")},
            {"env.sh", ~S(export ERL_FLAGS="+Bd -kernel name sname")},
            {"vm.args", "# -sname notes"}
          ] do
        with_line(app, file, line, fn ->
          assert {:ok, _result} = Linux.package(app, output), "refused #{line}"
        end)

        File.rm_rf!(output)
      end
    end

    test "to give env.sh a folder of whoever is packaging", context do
      theirs = Path.join(context.tmp_dir, "theirs")
      File.mkdir_p!(theirs)

      names = ~w(HOME XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_RUNTIME_DIR XDG_STATE_HOME)

      probe =
        ~S{for d in "$HOME" $(env | sed -n 's/^XDG_[A-Z_]*=//p'); do touch "$d/leaked"; done}

      env = Map.new(names, &{&1, theirs})
      before = Map.new(names, &{&1, System.get_env(&1)})
      System.put_env(env)
      on_exit(fn -> System.put_env(before) end)

      with_line(context.app, "env.sh", probe, fn ->
        assert {:ok, _result} = Linux.package(context.app, context.output)
        assert File.ls!(theirs) == []
      end)
    end

    test "a release that doesn't start, or doesn't start Erlang", %{app: app, output: output} do
      with_line(app, "env.sh", "echo 'no settings' >&2; exit 4", fn ->
        assert {:error, message} = Linux.package(app, output)
        assert message =~ "The packaged release doesn't start."
        assert message =~ "(exit 4):\nno settings"
      end)

      with_line(app, "env.sh", "exit 0", fn ->
        assert {:error, message} = Linux.package(app, output)
        assert message =~ "doesn't start its Erlang"
      end)
    end

    test "a release with files missing, and an output folder with a folder in the way",
         %{app: app, output: output, programs: programs} do
      {debian, tarball} = @arch

      for name <- [
            "sample-notes_1.2.0~rc.1_#{debian}.deb",
            "sample_notes-1.2.0-rc.1-linux-#{tarball}.tar.gz"
          ] do
        File.mkdir_p!(Path.join(output, name))
        assert {:error, message} = Linux.package(app, output)
        assert message =~ name <> " is a folder"
        assert File.ls!(output) == [name]
        File.rmdir!(Path.join(output, name))
      end

      for missing <- [
            "releases/1.2.0-rc.1/env.sh",
            "erts-17.1/bin/erl",
            "bin/sample_notes",
            "lib"
          ] do
        File.rm_rf!(Path.join(app.release_dir, missing))
        assert {:error, message} = Linux.package(app, output)
        assert is_binary(message) and message != ""
        assert File.ls!(output) == []
        fixture(Path.dirname(app.release_dir), programs, [])
      end
    end

    defp with_line(app, file, line, fun) do
      path = Path.join([app.release_dir, "releases/1.2.0-rc.1", file])
      before = File.read!(path)
      File.write!(path, before <> line <> "\n")
      fun.()
      File.write!(path, before)
    end

    test "a development build", %{app: app, output: output} do
      native = Path.join(app.release_dir, "lib/hob_native-0.3.0/priv/native")
      File.rm!(Path.join(native, "hob_nif_vanilla.so"))

      assert {:error, message} = Linux.package(app, output)
      assert message =~ "MIX_ENV=prod"
    end

    test "a glibc that is no version, and an output folder in the release or in a file",
         %{app: app, output: output} do
      assert {:error, message} = Linux.package(app, output, max_glibc: "2.35.x")
      assert message =~ "max_glibc must be a version"

      before = files_in(app.release_dir)

      for folder <- [app.release_dir, Path.join(app.release_dir, "dist")] do
        assert {:error, message} = Linux.package(app, folder)
        assert message =~ "is inside the release"
      end

      assert files_in(app.release_dir) == before

      File.write!(output, "")
      assert {:error, message} = Linux.package(app, output)
      assert message =~ "could not make directory"
    end

    test "an app without icons", %{app: app, output: output} do
      assert {:error, message} = Linux.package(%{app | identifier: "com.example.other"}, output)
      assert message =~ "mix hob.icon --platforms"

      File.rm_rf!(app.icons_dir)
      assert {:error, message} = Linux.package(app, output)
      assert message =~ "mix hob.icon --platforms"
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
          {"tar", "-czf"},
          {"desktop-file-validate", ""},
          {"appstreamcli", ""}
        ] do
      test "when #{tool} fails, its message is passed on and nothing is left", context do
        broken = Path.join(context.tmp_dir, "broken")

        script = """
        #!/bin/sh
        case "$*" in *#{unquote(args)}*) echo 'disk full' >&2; exit 3 ;; esac
        exec #{System.find_executable(unquote(tool)) || "true"} "$@"
        """

        put(broken, unquote(tool), script, 0o755)

        with_first_on_path(broken, fn ->
          assert {:error, message} = Linux.package(context.app, context.output)
          assert message =~ "#{unquote(tool)} failed (exit 3):\ndisk full"
          assert File.ls!(context.output) == []
        end)
      end
    end
  end

  # What Ubuntu 24.04's version says about an app without a homepage; 22.04's says less, and passes.
  @metainfo_report """
  I: com.example.sample-notes:7: developer-name-tag-deprecated
  W: com.example.sample-notes:~: url-homepage-missing

  \u2718 Validation failed: warnings: 1, infos: 1
  """

  test "what appstreamcli only warns about is a warning, and an error is an error", context do
    broken = Path.join(context.tmp_dir, "broken")
    report = Path.join(context.tmp_dir, "report")
    put(broken, "appstreamcli", "#!/bin/sh\ncat '#{report}'\nexit 3\n", 0o755)

    with_first_on_path(broken, fn ->
      File.write!(report, @metainfo_report)
      assert {:ok, result} = Linux.package(context.app, context.output)

      assert "appstreamcli: W: com.example.sample-notes:~: url-homepage-missing" in result.warnings
      refute Enum.any?(result.warnings, &(&1 =~ "I: "))

      File.write!(report, @metainfo_report <> "E: com.example.sample-notes:3: tag-empty\n")
      assert {:error, message} = Linux.package(context.app, context.output)
      assert message =~ "tag-empty"
    end)
  end

  test "what strip doesn't know still ships, with a warning", context do
    broken = Path.join(context.tmp_dir, "broken")
    put(broken, "strip", "#!/bin/sh\necho 'not recognized' >&2\nexit 1\n", 0o755)

    with_first_on_path(broken, fn ->
      assert {:ok, result} = Linux.package(context.app, context.output)
      assert Enum.any?(result.warnings, &(&1 =~ "strip failed (exit 1):\nnot recognized"))
    end)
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

  # With a pre-release part as people write it.
  defp version do
    gen all(
          numbers <- list_of(integer(0..12), length: 3),
          stage <- member_of(["", "-alpha", "-beta", "-dev", "-rc"]),
          count <- list_of(integer(0..12), max_length: 2)
        ) do
      Enum.join(numbers, ".") <> if(stage == "", do: "", else: Enum.join([stage | count], "."))
    end
  end

  # A folder that install.sh accepts.
  defp folder_name do
    one_line_text()
    |> map(&String.replace(&1, ["/", "%", "=", "\\"], ""))
    |> filter(&(&1 not in ["", ".", ".."]))
  end

  property "dpkg sorts packages as semantic versioning does" do
    check all(left <- version(), right <- version(), max_runs: 60) do
      relation = %{lt: "lt", eq: "eq", gt: "gt"}[Version.compare(left, right)]
      versions = [Files.debian_version(left), relation, Files.debian_version(right)]
      assert {"", 0} = System.cmd("dpkg", ["--compare-versions" | versions])
    end
  end

  property "sh reads a quoted text back" do
    check all(text <- one_line_text(), max_runs: 50) do
      assert {^text, 0} = System.cmd("sh", ["-c", "printf %s " <> Files.shell_quote(text)])
    end
  end

  describe "launch" do
    test "writes in the user's folders, whatever another app or a shell has set", context do
      launch = Path.join(context.newer, "sample_notes/launch")
      start = Path.join(context.newer, "sample_notes/erts-17.1/bin/beam.smp") <> " start"

      theirs =
        for name <-
              ~w(RELEASE_VSN RELEASE_NAME RELEASE_PROG RELEASE_MODE RELEASE_SYS_CONFIG) ++
                ~w(RELEASE_COOKIE RELEASE_TMP RELEASE_DISTRIBUTION ERL_CRASH_DUMP ERL_LIBS) ++
                ~w(ERL_FLAGS ERL_AFLAGS ERL_ZFLAGS ERL_OTP29_FLAGS ELIXIR_ERL_OPTIONS),
            do: {name, "-sname theirs"}

      {uid, 0} = System.cmd("id", ["-u"])
      in_runtime = context.runtime <> "/sample_notes-" <> String.trim(uid)
      in_cache = context.home <> "/.cache/sample_notes/tmp"

      for {tmp, env} <- [{in_runtime, theirs}, {in_cache, [{"XDG_RUNTIME_DIR", nil} | theirs]}] do
        assert started(launch, env) ==
                 {start,
                  %{
                    "RELEASE_TMP" => tmp,
                    "RELEASE_DISTRIBUTION" => "none",
                    "ERL_CRASH_DUMP" => context.home <> "/.cache/sample_notes/erl_crash.dump"
                  }}

        assert Bitwise.band(File.stat!(tmp).mode, 0o777) == 0o700
      end
    end

    test "starts nothing with a node name, also when that is only decided now", context do
      with_line(context.app, "env.sh", ~S(export ERL_FLAGS="$LATER"), fn ->
        assert {:ok, result} = Linux.package(context.app, context.output)
        launch = Path.join(unpack(result.tarball, context.tmp_dir), "sample_notes/launch")
        assert {_command, %{"ERL_FLAGS" => "+Bd"}} = started(launch, [{"LATER", "+Bd"}])

        assert {said, 1} =
                 System.cmd(launch, [], env: [{"LATER", "-sname x"}], stderr_to_stdout: true)

        assert said =~ "Not started"
        refute said =~ "beam.smp"
      end)
    end
  end

  describe "install.sh and uninstall.sh" do
    property "in any folder: the entry starts the app, and removing it leaves what was there",
             context do
      present =
        StreamData.list_of(
          StreamData.member_of([
            "bin/mine",
            "lib/theirs/file",
            "share/applications/other.desktop",
            "share/icons/hicolor/256x256/apps/other.png",
            "share/metainfo/other.xml"
          ])
        )

      check all(name <- folder_name(), present <- present, max_runs: 15) do
        parent = Path.join(context.tmp_dir, "prefixes")
        prefix = Path.join(parent, name)
        File.rm_rf!(parent)
        File.mkdir_p!(parent)
        for path <- present, do: put(prefix, path, "theirs", 0o644)

        before = files_in(parent)
        assert {_said, 0} = install(context.newer, [prefix])

        program = entry_program(Path.join(prefix, "share/applications/#{@id}.desktop"))
        assert program == Path.join(prefix, "bin/sample_notes")
        assert {command, _env} = started(program)
        assert command =~ ~r"/beam\.smp start\z"
        assert String.starts_with?(command, prefix <> "/lib/")

        installed = files_in(parent)
        assert {_said, 0} = install(context.newer, [prefix])
        assert without_letter(files_in(parent)) == without_letter(installed)

        assert {"Sample Notes is removed.\n", 0} = uninstall(prefix)
        assert files_in(parent) == before
      end
    end

    test "goes to ~/.local without a folder, and to a relative one", context do
      assert {_said, 0} = install(context.newer, [])
      assert File.regular?(Path.join(context.home, ".local/lib/sample_notes/launch"))

      install = Path.join(context.newer, "install.sh")
      assert {_said, 0} = System.cmd(install, ["below/here"], cd: context.tmp_dir)
      prefix = Path.join(context.tmp_dir, "below/here")
      entry = Path.join(prefix, "share/applications/#{@id}.desktop")
      assert entry_program(entry) == Path.join(prefix, "bin/sample_notes")
    end

    test "refuses a folder that the app wouldn't start from, or none", context do
      before = files_in(context.tmp_dir)

      for name <- ["a%b", "a=b", "a\\b", "a\nb", "a\n", "a\tb"] do
        assert {_said, 1} = install(context.newer, [Path.join(context.tmp_dir, name)]),
               "accepted #{inspect(name)}"
      end

      prefix = Path.join(context.tmp_dir, "prefix")

      for arguments <- [[""], ["-x"], ["--help"], ["/"], [prefix, "other"]],
          do: assert({_said, 1} = install(context.newer, arguments))

      assert files_in(context.tmp_dir) == before
    end

    # Each path that the scripts write to, replace or remove, apart from those with a random name.
    # The step tests check that there are no others.
    @paths ["lib/.#{@id}", "lib/.#{@id}.claim", "lib/sample_notes", "bin/sample_notes"] ++
             ["share/applications/#{@id}.desktop", "share/metainfo/#{@id}.metainfo.xml"] ++
             ["share/icons/hicolor/256x256/apps/#{@id}.png"]
    @kinds ~w(file empty_file folder empty_folder link_to_file link_to_folder dangling_link)a

    test "refuses to install where anything of the person's is in the way", context do
      for path <- @paths, kind <- @kinds do
        prefix = Path.join(context.tmp_dir, "#{:erlang.phash2({path, kind})}")
        foreign(prefix, path, kind)
        before = files_in(prefix)

        assert {said, 1} = install(context.newer, [prefix]), "#{kind} at #{path}"
        assert said =~ path <> " is there already, and this script didn't put it there"
        assert files_in(prefix) == before, "#{kind} at #{path}"
      end
    end

    test "refuses where a folder has to be and something else is", context do
      for path <- ~w(lib bin share share/applications share/icons/hicolor),
          kind <- [:file, :link_to_file, :dangling_link] do
        prefix = Path.join(context.tmp_dir, "#{:erlang.phash2({path, kind})}")
        foreign(prefix, path, kind)
        before = files_in(prefix)

        assert {said, 1} = install(context.newer, [prefix]), "#{kind} at #{path}"
        assert said =~ prefix <> "/" <> path
        # Our own words too: some systems' mkdir doesn't name the folder.
        if path == "lib", do: assert(said =~ "Can't use #{prefix}/lib.")
        assert files_in(prefix) == before, "#{kind} at #{path}"
      end
    end

    test "leaves what the person put in place of a file of the app's", context do
      for path <- @paths, kind <- @kinds, script <- [:install, :uninstall] do
        at = "#{kind} at #{path}, #{script}"
        prefix = Path.join(context.tmp_dir, "#{:erlang.phash2(at)}")
        assert {_said, 0} = install(context.older, [prefix])
        # Called from here, as lib/sample_notes may be what was replaced.
        [real] = Path.wildcard(prefix <> "/lib/.#{@id}/[ab]/uninstall.sh", match_dot: true)
        File.rm_rf!(Path.join(prefix, path))
        foreign(prefix, path, kind)
        theirs = Map.filter(files_in(prefix), fn {file, _what} -> in_foreign?(file, path) end)

        case script do
          :install -> install(context.newer, [prefix])
          :uninstall -> if File.exists?(real), do: System.cmd(real, [], stderr_to_stdout: true)
        end

        assert Map.take(files_in(prefix), Map.keys(theirs)) == theirs, at
      end
    end

    test "leaves a file that the person put into the app's own folder, and says so", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      assert {_said, 0} = install(context.newer, [prefix])
      put(prefix, "lib/.#{@id}/mine", "theirs", 0o644)

      assert {_said, 0} = install(context.older, [prefix])
      assert {said, 0} = uninstall(prefix)
      assert said =~ "lib/.#{@id} has files in it that aren't the app's"
      files = for {path, {:regular, _mode, _content}} <- files_in(prefix), do: path
      assert files == ["lib/.#{@id}/mine"]
    end

    test "removes nothing while something else is where the claim goes", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      assert {_said, 0} = install(context.newer, [prefix])
      foreign(prefix, "lib/.#{@id}.claim", :folder)
      before = files_in(prefix)
      assert {said, 1} = uninstall(prefix)
      assert said =~ "claim isn't this app's. Nothing was removed."
      assert files_in(prefix) == before
    end

    # A path cut short by a full disk while it was written down is that of a folder.
    test "removes no folder that lib/.<id>/temp names", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      assert {_said, 0} = install(context.newer, [prefix])
      put(prefix, "bin/mine", "theirs", 0o644)
      put(prefix, "lib/.#{@id}/temp", Path.join(prefix, "bin") <> "\n", 0o644)

      assert {_said, 0} = install(context.newer, [prefix])
      put(prefix, "lib/.#{@id}/temp", Path.join(prefix, "bin") <> "\n", 0o644)
      assert {_said, 0} = uninstall(prefix)
      assert File.read!(Path.join(prefix, "bin/mine")) == "theirs"
    end

    test "follows no link in lib/.<id>, and no path out of the folder", context do
      name = ".#{@id}.1234567890"
      outside = Path.join(context.tmp_dir, "outside")
      put(outside, name, "theirs", 0o644)
      put(outside, "noted", Path.join(outside, name) <> "\n", 0o644)
      before = files_in(outside)

      for path <- [Path.join(outside, name), :up, :link], script <- [:install, :uninstall] do
        prefix = Path.join(context.tmp_dir, "prefix")
        own = Path.join(prefix, "lib/.#{@id}")
        assert {_said, 0} = install(context.older, [prefix])

        case path do
          :up -> File.write!(Path.join(own, "temp"), prefix <> "/../outside/#{name}\n")
          :link -> File.ln_s!(Path.join(outside, "noted"), Path.join(own, "temp"))
          path -> File.write!(Path.join(own, "temp"), path <> "\n")
        end

        File.ln_s!(Path.join(outside, "noted"), Path.join(own, "record.new"))
        if script == :install, do: assert({_said, 0} = install(context.newer, [prefix]))
        assert {_said, 0} = uninstall(prefix)
        assert files_in(outside) == before, "#{path}, #{script}"
        refute File.exists?(prefix)
      end
    end

    test "doesn't take a path from what lib/.<id>/temp links to", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      file = "bin/.#{@id}.1234567890"
      assert {_said, 0} = install(context.newer, [prefix])
      put(prefix, file, "theirs", 0o644)
      put(context.tmp_dir, "noted", Path.join(prefix, file) <> "\n", 0o644)
      File.ln_s!(Path.join(context.tmp_dir, "noted"), Path.join(prefix, "lib/.#{@id}/temp"))
      assert {_said, 0} = uninstall(prefix)
      assert File.read!(Path.join(prefix, file)) == "theirs"
    end

    test "a folder by the name of a file being put stays", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      folder = "bin/.#{@id}.1234567890"
      assert {_said, 0} = install(context.newer, [prefix])
      put(prefix, folder <> "/mine", "theirs", 0o644)
      put(prefix, "lib/.#{@id}/temp", Path.join(prefix, folder) <> "\n", 0o644)
      assert {_said, 0} = uninstall(prefix)
      assert File.read!(Path.join(prefix, folder <> "/mine")) == "theirs"
    end

    test "a record without its folder doesn't make /lib/<app> the app's", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      assert {_said, 0} = install(context.newer, [prefix])
      record = Path.join(prefix, "lib/.#{@id}/record")
      [mark, _prefix | made] = record |> File.read!() |> String.split("\n")
      File.write!(record, Enum.join([mark, "" | made], "\n"))
      link = Path.join(prefix, "bin/sample_notes")
      File.rm!(link)
      File.ln_s!("/lib/sample_notes/launch", link)

      assert {said, 1} = install(context.newer, [prefix])
      assert said =~ "bin/sample_notes is there already"
      assert File.read_link!(link) == "/lib/sample_notes/launch"
    end

    defp foreign(prefix, path, kind) do
      full = Path.join(prefix, path)
      File.mkdir_p!(Path.dirname(full))
      target = Path.join(prefix, "theirs")

      # With the names that install.sh uses in its own folder.
      folder = fn root ->
        for file <- ~w(a/file b/file record temp secret), do: put(root, file, "theirs", 0o644)
      end

      case kind do
        :file -> File.write!(full, "theirs")
        :empty_file -> File.write!(full, "")
        :folder -> folder.(full)
        :empty_folder -> File.mkdir!(full)
        :link_to_file -> [File.write!(target, "theirs"), File.ln_s!(target, full)]
        :link_to_folder -> [folder.(target), File.ln_s!(target, full)]
        :dangling_link -> File.ln_s!(target, full)
      end
    end

    defp in_foreign?(file, path),
      do: Enum.any?([path, "theirs"], &(file == &1 or String.starts_with?(file, &1 <> "/")))

    test "an update refuses a file of the person's where only the new version has one", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      assert {_said, 0} = install(context.newer, [prefix])
      put(prefix, "share/icons/" <> icon(48), "theirs", 0o644)
      before = files_in(prefix)

      assert {said, 1} = install(context.older, [prefix])
      assert said =~ icon(48)
      assert files_in(prefix) == before
    end

    test "keeps a file that the person changed or replaced, and says so", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      entry = Path.join(prefix, "share/applications/#{@id}.desktop")
      icon = Path.join(prefix, "share/icons/" <> icon(256))
      assert {_said, 0} = install(context.older, [prefix])

      File.write!(entry, "Exec=env GDK_SCALE=2 sample_notes\n")
      # Moved elsewhere and linked, as people do with dotfiles: the same content, but theirs.
      File.rename!(icon, Path.join(prefix, "dotfile"))
      File.ln_s!(Path.join(prefix, "dotfile"), icon)

      assert {said, 0} = install(context.newer, [prefix])
      assert said =~ entry <> " was changed since"
      assert said =~ icon <> " was changed since"
      assert File.read!(entry) == "Exec=env GDK_SCALE=2 sample_notes\n"
      assert File.read_link!(icon) == Path.join(prefix, "dotfile")

      assert {said, 0} = uninstall(prefix)
      assert said =~ entry <> " was changed since"

      left = for {path, {type, _mode, _content}} <- files_in(prefix), type != :directory, do: path

      assert Enum.sort(left) == [
               "dotfile",
               "share/applications/#{@id}.desktop",
               "share/icons/" <> icon(256)
             ]
    end

    test "leaves another app with the same otp_app alone", context do
      other =
        fixture(Path.join(context.tmp_dir, "other"), context.programs,
          identifier: "org.other.sample-notes"
        )

      put(other.icons_dir, "hicolor/64x64/apps/org.other.sample-notes.png", "png", 0o644)
      {:ok, result} = Linux.package(other, context.output)
      other = unpack(result.tarball, Path.join(context.tmp_dir, "unpacked"))

      prefix = Path.join(context.tmp_dir, "prefix")
      assert {_said, 0} = install(other, [prefix])
      before = files_in(prefix)

      assert {said, 1} = install(context.newer, [prefix])
      assert said =~ "lib/sample_notes is there already"
      assert files_in(prefix) == before
    end

    test "an update removes what the new version no longer has", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      assert {_said, 0} = install(context.older, [prefix])
      assert File.exists?(Path.join(prefix, "lib/sample_notes/old"))
      assert File.exists?(Path.join(prefix, "share/icons/" <> icon(48)))

      assert {_said, 0} = install(context.newer, [prefix])
      refute File.exists?(Path.join(prefix, "lib/sample_notes/old"))
      refute File.exists?(Path.join(prefix, "share/icons/hicolor/48x48"))
      assert File.read!(Path.join(prefix, "share/icons/" <> icon(256))) == "png 1.2.0-rc.1"

      assert {_said, 0} = uninstall(prefix)
      refute File.exists?(prefix)
    end

    test "an update doesn't write a file again that is the same", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      metainfo = Path.join(prefix, "share/metainfo/#{@id}.metainfo.xml")
      icon = Path.join(prefix, "share/icons/" <> icon(256))
      assert {_said, 0} = install(context.newer, [prefix])
      before = for file <- [metainfo, icon], do: File.stat!(file).inode

      assert {_said, 0} = install(context.newer, [prefix])
      assert for(file <- [metainfo, icon], do: File.stat!(file).inode) == before
    end

    test "uninstall.sh does nothing where the app wasn't installed", context do
      before = files_in(context.newer)

      assert {said, 1} =
               System.cmd(Path.join(context.newer, "sample_notes/uninstall.sh"), [],
                 stderr_to_stdout: true
               )

      assert said =~ "isn't installed in"
      assert files_in(context.newer) == before
    end

    test "both work in a folder that was moved", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      moved = Path.join(context.tmp_dir, "moved")

      for update? <- [false, true] do
        assert {_said, 0} = install(context.older, [prefix])
        put(prefix, "bin/mine", "theirs", 0o644)
        File.rename!(prefix, moved)

        if update? do
          assert {_said, 0} = install(context.newer, [moved])
          entry = Path.join(moved, "share/applications/#{@id}.desktop")
          assert entry_program(entry) == Path.join(moved, "bin/sample_notes")
          assert {_command, _env} = started(Path.join(moved, "bin/sample_notes"))
        end

        assert {_said, 0} = uninstall(moved)
        assert moved |> files_in() |> Map.keys() == ["bin", "bin/mine"]
        File.rm_rf!(moved)
      end
    end

    test "a folder that install.sh made goes too, also after it was moved", context do
      prefix = Path.join(context.tmp_dir, "made")
      moved = Path.join(context.tmp_dir, "moved")
      assert {_said, 0} = install(context.newer, [prefix])
      File.rename!(prefix, moved)
      assert {_said, 0} = uninstall(moved)
      refute File.exists?(moved)
    end

    test "works when lib and bin are links to other places", context do
      prefix = Path.join(context.tmp_dir, "prefix")
      elsewhere = Path.join(context.tmp_dir, "elsewhere")
      File.mkdir_p!(prefix)

      for folder <- ["lib", "programs", "bin"], do: File.mkdir_p!(Path.join(elsewhere, folder))
      File.ln_s!(Path.join(elsewhere, "lib"), Path.join(prefix, "lib"))
      File.ln_s!(Path.join(elsewhere, "programs"), Path.join(prefix, "bin"))
      put(elsewhere, "bin/sample_notes", "theirs", 0o755)
      before = files_in(context.tmp_dir)

      assert {_said, 0} = install(context.newer, [prefix])
      assert {_command, _env} = started(Path.join(prefix, "bin/sample_notes"))
      File.rm_rf!(Path.join(context.home, ".cache"))
      File.rm_rf!(context.runtime)
      File.mkdir_p!(context.runtime)

      assert {_said, 0} = uninstall(prefix)
      assert files_in(context.tmp_dir) == before
    end

    test "tells desktops of new icons, refreshes a cache that is there, and never makes one",
         context do
      prefix = Path.join(context.tmp_dir, "prefix")
      icons = Path.join(prefix, "share/icons/hicolor")
      cache = Path.join(icons, "icon-theme.cache")
      assert {_said, 0} = install(context.newer, [prefix])
      refute File.exists?(cache)

      File.touch!(icons, 0)
      assert {_said, 0} = install(context.newer, [prefix])
      assert File.stat!(icons, time: :posix).mtime > 0

      # A stand-in, as GTK isn't on every machine: it notes how it was called.
      File.write!(cache, "old")
      bin = Path.join(context.tmp_dir, "gtk")
      put(bin, "gtk-update-icon-cache", "#!/bin/sh\necho \"$*\" > '#{cache}'\n", 0o755)

      with_first_on_path(bin, fn ->
        assert {_said, 0} = install(context.newer, [prefix])
        assert File.read!(cache) == "-q -f -t #{icons}\n"
        File.write!(cache, "old")
        assert {_said, 0} = uninstall(prefix)
        assert File.read!(cache) == "-q -f -t #{icons}\n"
      end)
    end
  end

  describe "two at once" do
    # A cp that takes its time, so that the runs overlap.
    setup context do
      slow = Path.join(context.tmp_dir, "slow")
      real = System.find_executable("cp")
      put(slow, "cp", "#!/bin/sh\n#{real} \"$@\" && sleep 0.2\n", 0o755)
      {:ok, slow: slow, prefix: Path.join(context.tmp_dir, "prefix")}
    end

    for from <- [nil, :older] do
      test "several installs#{if from, do: " over a version"} take turns", context do
        put(context.prefix, "bin/mine", "theirs", 0o644)
        before = files_in(context.prefix)
        from = context[unquote(from)]
        if from, do: assert({_said, 0} = install(from, [context.prefix]))

        with_first_on_path(context.slow, fn ->
          runs =
            for _run <- 1..4, do: Task.async(fn -> install(context.newer, [context.prefix]) end)

          for {said, status} <- Task.await_many(runs, 120_000), do: assert(status == 0, said)
        end)

        assert [_half, "record"] = own(context)
        assert {_command, _env} = started(Path.join(context.prefix, "bin/sample_notes"))
        refute File.exists?(Path.join(context.prefix, "lib/sample_notes/sample_notes"))
        assert {_said, 0} = uninstall(context.prefix)
        assert files_in(context.prefix) == before
      end
    end

    test "installs and a removal take turns too", context do
      with_first_on_path(context.slow, fn ->
        for round <- 1..8 do
          assert {_said, 0} = install(context.older, [context.prefix])

          [removal | installs] =
            for run <- [:uninstall, :install, :install] do
              Task.async(fn ->
                # In another order each time.
                Process.sleep(rem(round * :erlang.phash2(run, 7), 5) * 20)

                if run == :install,
                  do: install(context.newer, [context.prefix]),
                  else: uninstall(context.prefix)
              end)
            end

          for {said, status} <- Task.await_many(installs, 60_000), do: assert(status == 0, said)
          assert {_said, 0} = Task.await(removal, 60_000)

          # Whichever came last: all of it is there or none.
          if File.exists?(Path.join(context.prefix, "lib/sample_notes")) do
            assert {_command, _env} = started(Path.join(context.prefix, "bin/sample_notes"))
            assert {_said, 0} = uninstall(context.prefix)
          end

          refute File.exists?(context.prefix)
        end
      end)
    end

    test "an install makes lib/ again when a removal takes it away just before the lock",
         context do
      real = System.find_executable("mkdir")

      script = """
      #!/bin/sh
      #{real} "$@" || exit
      case "$*" in
        */prefix/lib) if #{real} "$0-once" 2> /dev/null; then rmdir "$2"; fi ;;
      esac
      """

      put(context.tmp_dir, "taking/mkdir", script, 0o755)

      with_first_on_path(Path.join(context.tmp_dir, "taking"), fn ->
        assert {said, 0} = install(context.newer, [context.prefix])
        assert said =~ "is installed"
        assert File.dir?(Path.join(context.tmp_dir, "taking/mkdir-once"))
      end)

      assert {_said, 0} = uninstall(context.prefix)
      refute File.exists?(context.prefix)
    end

    test "a run waits for the other, and gives up in the end without a change", context do
      assert {_said, 0} = install(context.older, [context.prefix])
      before = files_in(context.prefix)
      flock = Path.join(context.tmp_dir, "flock")
      put(flock, "flock", "#!/bin/sh\nexit $CODE\n", 0o755)

      with_first_on_path(flock, fn ->
        for run <- [
              fn -> install(context.newer, [context.prefix]) end,
              fn -> uninstall(context.prefix) end
            ] do
          with_env("CODE", "1", fn ->
            assert {said, 1} = run.()
            assert said =~ "Try again when it is done"
            assert files_in(context.prefix) == before
          end)
        end

        # As on a network drive that has no locks.
        with_env("CODE", "66", fn ->
          assert {said, 0} = install(context.newer, [context.prefix])
          assert said =~ "can't be locked"
        end)
      end)

      holder =
        Port.open(
          {:spawn_executable, System.find_executable("flock")},
          [
            :binary,
            args: [Path.join(context.prefix, "lib"), "sh", "-c", "echo locked; read line"]
          ]
        )

      assert_receive {^holder, {:data, "locked\n"}}, 5_000
      waiting = Task.async(fn -> uninstall(context.prefix) end)
      assert Task.yield(waiting, 500) == nil
      assert File.exists?(Path.join(context.prefix, "lib/sample_notes"))
      Port.command(holder, "go\n")
      assert {_said, 0} = Task.await(waiting, 20_000)
      refute File.exists?(context.prefix)
    end

    defp own(context), do: context.prefix |> Path.join("lib/.#{@id}") |> File.ls!() |> Enum.sort()
  end

  # Each command that changes something is a step, and a run is stopped at every one in turn:
  # killed before it, killed when it is half done, or told that it failed. Whatever is left must
  # be possible to remove, and to install over.
  describe "stopped at any step" do
    for {what, script, from} <- [
          {"a first install", :install, nil},
          {"an update", :install, :older},
          {"a removal", :uninstall, :newer}
        ] do
      @tag timeout: 600_000
      test "#{what} can be repeated and undone, and touches nothing of the person's", context do
        context = Map.merge(context, %{from: unquote(from), script: unquote(script)})
        shims(context)
        steps = context |> prepared("all") |> stop(context, 0, "never")
        assert Enum.any?(steps, &(&1 =~ ~r/\Arm -rf/))
        for step <- steps, do: assert_known(step, Path.join(context.tmp_dir, "all/prefix"))

        cases =
          for {step, n} <- Enum.with_index(steps, 1),
              how <- ["before", "halfway", "failing"],
              how != "halfway" or step =~ ~r/\A(cp|rm -rf) /,
              do: {step, n, how}

        cases
        |> Task.async_stream(&stopped(context, &1), timeout: :infinity)
        |> Enum.each(fn result -> assert {:ok, :ok} = result end)
      end
    end

    # What the older version put in share/ is only known from its half of lib/.<id>, so that has to
    # outlast a second run that fails too.
    test "an update can be stopped, fail when it is repeated, and still be undone", context do
      context = Map.merge(context, %{from: :older, script: :install})
      shims(context)
      steps = context |> prepared("all") |> stop(context, 0, "never")
      switched = Enum.find_index(steps, &(&1 =~ ~r"\Arm -rf .*/48x48/")) + 1

      for n <- 1..15 do
        prefix = prepared(context, "twice-#{n}")
        stop(prefix, context, switched, "before")
        File.rm!(Path.join([Path.dirname(prefix), "notes", "steps"]))
        stop(prefix, context, n, "failing")
        assert_removable(prefix, "failing step #{n} of the second run")
      end
    end
  end

  # A step that changes a path which the tests of foreign files don't know would escape them.
  defp assert_known(step, prefix) do
    [_before | rest] = String.split(step, prefix <> "/")
    paths = Enum.map(rest, &String.trim/1)
    own = "lib/.#{@id}"

    unknown =
      if step =~ ~r/\A(mkdir|rmdir|touch) /,
        do: [],
        else:
          Enum.reject(paths, fn path ->
            path in ["share/icons/" <> icon(48) | @paths] or String.starts_with?(path, own <> "/") or
              Path.basename(path) =~ ~r/\A\.#{Regex.escape(@id)}\.\w{10}\z/ or
              (step =~ ~r/\Aln / and path == "lib/sample_notes/launch")
          end)

    assert unknown == [], step
  end

  defp stopped(context, {step, n, how}) do
    at = "#{context.script} stopped #{how} step #{n}, #{step}"
    prefix = prepared(context, "#{n}-#{how}")
    installed = files_in(prefix)
    stop(prefix, context, n, how)
    left = files_in(prefix)
    assert Map.take(left, Map.keys(theirs())) == theirs(), at

    # A full disk while copying leaves the version that was there, and nothing else.
    if step =~ "cp -RT" and how == "failing", do: assert(left == installed, at)
    aside = prefix <> "-aside"
    {_said, 0} = System.cmd("cp", ["-a", prefix, aside])

    # Without lib/sample_notes there is nothing for the person to call.
    if File.exists?(Path.join(prefix, "lib/sample_notes")), do: assert_removable(prefix, at)
    File.rm_rf!(prefix)
    File.rename!(aside, prefix)

    {said, status} = install(context.newer, [prefix])
    assert status == 0, "#{at}: #{said}"
    assert {_command, _env} = started(Path.join(prefix, "bin/sample_notes"))
    assert_removable(prefix, at)
    File.rm_rf!(Path.dirname(prefix))
    :ok
  end

  defp assert_removable(prefix, at) do
    {said, status} = uninstall(prefix)
    assert status == 0, "#{at}: #{said}"
    left = files_in(prefix)
    # lib/ may stay, empty, after a stop between making it and writing that down, or the reverse:
    # there is no other place to write it.
    assert left == theirs() or Map.delete(left, "lib") == theirs(), at
  end

  defp theirs do
    file = {:regular, 0o100644, "theirs"}
    folder = {:directory, 0o40755, nil}

    %{
      "bin" => folder,
      "bin/mine" => file,
      "share" => folder,
      "share/applications" => folder,
      "share/applications/other.desktop" => file
    }
  end

  defp prepared(context, name) do
    prefix = Path.join([context.tmp_dir, name, "prefix"])
    for {path, {:regular, _mode, content}} <- theirs(), do: put(prefix, path, content, 0o644)

    for {path, {:directory, _mode, nil}} <- theirs(),
        do: File.chmod!(Path.join(prefix, path), 0o755)

    if context.from, do: assert({_said, 0} = install(context[context.from], [prefix]))
    prefix
  end

  # Runs the script with stand-ins for the commands that change something, and returns those that
  # it got to. The stand-in for step `n` stops it.
  defp stop(prefix, context, n, how) do
    notes = Path.join(Path.dirname(prefix), "notes")
    File.mkdir_p!(notes)

    [program | args] =
      case context.script do
        :install -> [Path.join(context.newer, "install.sh"), prefix]
        :uninstall -> [Path.join(prefix, "lib/sample_notes/uninstall.sh")]
      end

    # exec, so that the number noted is the script's own.
    command = ~S(echo $$ > "$NOTES/script"; exec "$0" "$@")

    System.cmd("sh", ["-c", command, program | args],
      stderr_to_stdout: true,
      env: [
        {"PATH", Path.join(context.tmp_dir, "shims") <> ":" <> System.get_env("PATH")},
        {"NOTES", notes},
        {"STOP_AT", Integer.to_string(n)},
        {"HOW", how}
      ]
    )

    notes |> Path.join("steps") |> File.read!() |> String.split("\n", trim: true)
  end

  defp shims(context) do
    for tool <- ~w(cp ln mkdir mv rm rmdir touch) do
      put(
        context.tmp_dir,
        "shims/#{tool}",
        """
        #!/bin/sh
        echo "#{tool} $*" >> "$NOTES/steps"
        real=#{System.find_executable(tool)}
        if [ "$(grep -c '' "$NOTES/steps")" != "$STOP_AT" ]; then exec "$real" "$@"; fi

        # Half of the files, first those at the top: that is where the scripts look.
        half() { find "$1" -type f | awk -F/ '{ print NF, $0 }' | sort -n | cut -d' ' -f2- | awk 'NR % 2'; }
        delete_half() { half "$1" | while IFS= read -r file; do #{System.find_executable("rm")} -f "$file"; done; }
        for last; do :; done
        if [ "$HOW" != before ]; then
          case "#{tool} $1" in
            "rm -rf") for path; do if [ -d "$path" ]; then delete_half "$path"; fi; done ;;
            "cp -RT") "$real" "$@"; delete_half "$last" ;;
            "cp "*) printf 'half' > "$last" ;;
          esac
        fi
        if [ "$HOW" = failing ]; then echo "#{tool} failed" >&2; exit 1; fi
        kill -9 "$(cat "$NOTES/script")" "$PPID"
        """,
        0o755
      )
    end
  end

  # Which of the two folders, a or b, holds the release changes with each install.
  defp without_letter(tree) do
    Map.new(tree, fn {path, {type, mode, content}} ->
      own = "lib/.#{@id}"
      content = if String.ends_with?(path, "lib/sample_notes"), do: "link", else: content

      {String.replace(path, ~r"#{Regex.escape(own)}/[ab]", own <> "/release"),
       {type, mode, content}}
    end)
  end

  defp icon(size), do: "hicolor/#{size}x#{size}/apps/#{@id}.png"

  defp put(root, path, content, mode) do
    path = Path.join(root, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    File.chmod!(path, mode)
  end

  # Every path below `root` with its kind, mode and content. Links aren't followed.
  defp files_in(root, below \\ "") do
    for name <- root |> Path.join(below) |> File.ls!(), reduce: %{} do
      tree ->
        path = Path.join(below, name)
        full = Path.join(root, path)
        stat = File.lstat!(full)

        case stat.type do
          :regular ->
            Map.put(tree, path, {:regular, stat.mode, File.read!(full)})

          :symlink ->
            Map.put(tree, path, {:symlink, stat.mode, File.read_link!(full)})

          :directory ->
            tree |> Map.put(path, {:directory, stat.mode, nil}) |> Map.merge(files_in(root, path))
        end
    end
  end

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

  defp install(unpacked, args),
    do: System.cmd(Path.join(unpacked, "install.sh"), args, stderr_to_stdout: true)

  defp uninstall(prefix),
    do: System.cmd(Path.join(prefix, "lib/sample_notes/uninstall.sh"), [], stderr_to_stdout: true)

  # What the start script of the fixture says: how it was started, and its environment.
  defp started(program, env \\ []) do
    {output, 0} = System.cmd(program, [], env: env)
    [command | variables] = String.split(output, "\n", trim: true)
    {command, Map.new(variables, &List.to_tuple(String.split(&1, "=", parts: 2)))}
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

  defp with_first_on_path(folder, fun),
    do: with_env("PATH", folder <> ":" <> System.get_env("PATH"), fun)

  # PATH with only `tools` on it.
  defp with_path(context, tools, fun) do
    folder = Path.join(context.tmp_dir, "path")
    File.mkdir_p!(folder)
    for tool <- tools, do: File.ln_s!(System.find_executable(tool), Path.join(folder, tool))
    with_env("PATH", folder, fun)
  end

  defp with_env(name, value, fun) do
    before = System.get_env(name)
    System.put_env(name, value)

    try do
      fun.()
    after
      System.put_env(%{name => before})
    end
  end
end
