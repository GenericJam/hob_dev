defmodule HobDev.Release.MacOSTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog
  import HobDev.Release.TestSupport

  alias HobDev.Release.{MacOS, Notices}

  @moduletag :tmp_dir
  # What the licence notices of a made-up release lack.
  @moduletag :capture_log

  setup_all do
    Mix.ensure_application!(:xmerl)
    :ok
  end

  describe "safe_bundle_stem/1" do
    property "is one visible file name, whatever the app is called" do
      check all(name <- awkward_text()) do
        stem = MacOS.safe_bundle_stem(name)

        assert String.valid?(stem)
        assert byte_size(stem <> ".app") in 5..255
        refute stem =~ ~r"[/:\x00-\x1F\x7F]"
        refute stem =~ ~r/\A[.\-\s]|[.\-\s]\z/u
        assert Path.expand(stem <> ".app", "/out") == "/out/#{stem}.app"
        assert MacOS.safe_bundle_stem(stem) == stem
      end
    end

    test "keeps ordinary names and replaces what a file name can't hold" do
      assert MacOS.safe_bundle_stem("My Notes") == "My Notes"
      assert MacOS.safe_bundle_stem("Café 2.0") == "Café 2.0"
      assert MacOS.safe_bundle_stem("My/App: v1") == "My-App- v1"
      assert MacOS.safe_bundle_stem("a" <> <<0xFF>> <> "b") == "a-b"
      assert MacOS.safe_bundle_stem(String.duplicate("é", 200)) == String.duplicate("é", 125)
    end

    test "falls back when nothing is left" do
      for name <- ["", "   ", "../..", ". - .", "\n", <<0xFF>>, "\u200B"],
          do: assert(MacOS.safe_bundle_stem(name) == "App")
    end
  end

  describe "info_plist/3" do
    test "describes the app" do
      plist =
        [version: "1.2.3"]
        |> sample_app()
        |> info_plist(
          [
            minimum_system_version: "14.0",
            build_version: "42",
            usage_descriptions: %{"NSCameraUsageDescription" => "Scans pages."},
            document_types: [
              %{name: "Note", role: "Editor", rank: "Owner", extensions: [".note", "txt"]},
              %{name: "Image", content_types: ["public.image"]}
            ]
          ],
          [:x86_64, :arm64]
        )

      assert plist == %{
               "CFBundleName" => "Sample Notes",
               "CFBundleDisplayName" => "Sample Notes",
               "CFBundleIdentifier" => "com.example.sample-notes",
               "CFBundleVersion" => "42",
               "CFBundleShortVersionString" => "1.2.3",
               "CFBundleExecutable" => "Sample Notes",
               "CFBundleIconFile" => "icon",
               "CFBundlePackageType" => "APPL",
               "LSMinimumSystemVersion" => "14.0",
               "NSHighResolutionCapable" => true,
               "LSArchitecturePriority" => ["arm64", "x86_64"],
               "NSCameraUsageDescription" => "Scans pages.",
               "CFBundleDocumentTypes" => [
                 %{
                   "CFBundleTypeName" => "Note",
                   "CFBundleTypeRole" => "Editor",
                   "LSHandlerRank" => "Owner",
                   "CFBundleTypeExtensions" => ["note", "txt"]
                 },
                 %{
                   "CFBundleTypeName" => "Image",
                   "CFBundleTypeRole" => "Viewer",
                   "LSItemContentTypes" => ["public.image"]
                 }
               ]
             }
    end

    test "leaves out what it isn't given" do
      plist = info_plist(sample_app())
      assert plist["LSMinimumSystemVersion"] == "13.0"

      for key <- ["LSArchitecturePriority", "CFBundleDocumentTypes"],
          do: refute(is_map_key(plist, key))
    end

    property "any text comes back as it was, less what XML can't hold" do
      check all(
              name <- string(:printable, min_length: 1, max_length: 40),
              reason <- awkward_text(),
              extension <- string([?a..?z, ?&, ?<], min_length: 1)
            ) do
        plist =
          [name: name]
          |> sample_app()
          |> info_plist(
            usage_descriptions: %{"NSCameraUsageDescription" => reason},
            document_types: [%{name: name, extensions: [extension]}]
          )

        assert plist["CFBundleName"] == representable(name)
        assert plist["NSCameraUsageDescription"] == representable(reason)

        assert [%{"CFBundleTypeName" => type, "CFBundleTypeExtensions" => [^extension]}] =
                 plist["CFBundleDocumentTypes"]

        assert type == representable(name)
      end
    end

    property "versions are three numbers for any version Mix accepts" do
      number = integer(0..999)
      label = string([?a..?z, ?0..?9], min_length: 1, max_length: 5) |> map(&("x" <> &1))

      check all(
              {major, minor, patch} <- {number, number, number},
              pre <- one_of([constant(""), map(label, &"-#{&1}.1")]),
              build <- one_of([constant(""), map(label, &"+#{&1}")])
            ) do
        numbers = "#{major}.#{minor}.#{patch}"
        app = sample_app(version: numbers <> pre <> build)
        plist = info_plist(app)

        assert plist["CFBundleShortVersionString"] == numbers
        assert plist["CFBundleVersion"] == numbers
      end
    end

    test "refuses what macOS would misread, and says what it wants instead" do
      app = sample_app()

      for {options, said} <- [
            {[build_version: "1.0.0-rc.1"], ~s(build_version must be one to three numbers)},
            {[build_version: "1.2.3.4"], ~s(not "1.2.3.4")},
            {[build_version: "1\n"], "one to three numbers"},
            {[minimum_system_version: "Ventura"], "minimum_system_version must be"},
            {[usage_descriptions: %{"NSCameraUsage" => "typo"}], ~s("NSCameraUsage")},
            {[document_types: [%{name: "Nothing"}]], ":extensions or :content_types"},
            {[document_types: [%{name: "Nothing", extensions: [], content_types: []}]],
             "Nothing"},
            {[document_types: [%{name: "Any", extensions: ["."]}]], "Any"},
            {[document_types: [%{extensions: ["note"]}]], "needs a :name"},
            {[document_types: [%{name: "Note", extentions: ["note"], extensions: ["note"]}]],
             "extentions"},
            {[minimum_sytem_version: "14.0"],
             "Unknown options for a Mac app: minimum_sytem_version"}
          ] do
        assert {:error, sentence} = MacOS.info_plist(app, options)
        assert sentence =~ said
      end

      assert MacOS.info_plist(sample_app(version: "1.0")) ==
               {:error, ~s(The app's version must be like 1.2.3, not "1.0".)}

      for identifier <- ["", "notes", "com.example.my_notes", "com..notes", "com.example.x\n"] do
        assert {:error, sentence} = MacOS.info_plist(sample_app(identifier: identifier))
        assert sentence =~ "like com.example.my-notes"
        assert sentence =~ inspect(identifier)
      end
    end
  end

  describe "entitlements_plist/1" do
    test "has the BEAM's three, each with a reason, and the caller's changes" do
      beam = Map.keys(MacOS.beam_entitlements())

      assert beam == [
               "com.apple.security.cs.allow-jit",
               "com.apple.security.cs.allow-unsigned-executable-memory",
               "com.apple.security.cs.disable-library-validation"
             ]

      assert read_plist!(MacOS.entitlements_plist()) == Map.from_keys(beam, true)

      assert %{
               "com.apple.security.cs.allow-jit" => true,
               "com.apple.security.cs.disable-library-validation" => false,
               "com.apple.security.device.camera" => true,
               "groups" => ["a", "b"]
             } =
               read_plist!(
                 MacOS.entitlements_plist(%{
                   "com.apple.security.cs.disable-library-validation" => false,
                   "com.apple.security.device.camera" => true,
                   "groups" => ["a", "b"]
                 })
               )
    end
  end

  describe "launcher_script/1" do
    # Stands in for the release's own script, and says how it was started.
    @report """
    #!/bin/sh
    printf '%s\\n' "$$" "$#" "$1" "$RELEASE_DISTRIBUTION" "$RELEASE_TMP" "$ERL_CRASH_DUMP"
    """

    property "starts the release from any folder, under any name", %{tmp_dir: dir} do
      check all(
              folder <- map(awkward_text(), &MacOS.safe_bundle_stem/1),
              name <- awkward_text(),
              otp_app <- map(awkward_text(), &MacOS.safe_bundle_stem/1),
              identifier <- string([?a..?z, ?0..?9, ?-], min_length: 1, max_length: 10),
              max_runs: 30
            ) do
        app = sample_app(name: name, otp_app: otp_app, identifier: "com.example." <> identifier)
        paths = MacOS.layout(app, Path.join(dir, folder))

        write_tree!("/", %{
          paths.launcher => launcher(app),
          Path.join([paths.release, "bin", otp_app]) => @report
        })

        temporary = Path.join(dir, "t")

        {output, 0} = System.cmd(paths.launcher, ["-psn_0_1"], env: [{"TMPDIR", temporary}])

        [_pid, "1", "start", "none", release_tmp, crash_dump] =
          String.split(output, "\n", trim: true)

        assert Path.dirname(release_tmp) == temporary
        assert Path.basename(release_tmp) =~ ~r/\Acom\.example\.#{identifier}-\d+\z/
        assert Bitwise.band(File.stat!(release_tmp).mode, 0o777) == 0o700
        assert crash_dump == release_tmp <> "/erl_crash.dump"
        File.rm_rf!(Path.join(dir, folder))
      end
    end

    test "keeps the process macOS started", %{tmp_dir: dir} do
      app = sample_app()
      paths = MacOS.layout(app, dir)

      write_tree!("/", %{
        paths.launcher => launcher(app),
        Path.join([paths.release, "bin", app.otp_app]) => @report
      })

      port =
        Port.open({:spawn_executable, paths.launcher}, [
          :binary,
          :exit_status,
          env: [{~c"TMPDIR", String.to_charlist(dir)}]
        ])

      {:os_pid, pid} = Port.info(port, :os_pid)
      assert_receive {^port, {:exit_status, 0}}, 5000
      assert_received {^port, {:data, output}}
      assert output |> String.split("\n") |> hd() == Integer.to_string(pid)
    end

    test "finds its app when started by a relative path under a CDPATH", %{tmp_dir: dir} do
      app = sample_app()
      launcher = "Sample Notes.app/Contents/MacOS/Sample Notes"

      write_tree!(dir, %{
        launcher => launcher(app),
        "Sample Notes.app/Contents/Resources/release/bin/sample_notes" => @report
      })

      assert {output, 0} =
               System.cmd("sh", ["-c", ~s("$0"), launcher],
                 cd: dir,
                 env: [{"CDPATH", dir}, {"TMPDIR", dir}]
               )

      assert output =~ "start\nnone\n"
    end

    test "doesn't start the release without its temporary folder", %{tmp_dir: dir} do
      app = sample_app()
      paths = MacOS.layout(app, dir)

      write_tree!("/", %{
        paths.launcher => launcher(app),
        Path.join([paths.release, "bin", app.otp_app]) => @report,
        Path.join(dir, "file") => ""
      })

      {output, status} =
        System.cmd(paths.launcher, [],
          env: [{"TMPDIR", Path.join(dir, "file")}],
          stderr_to_stdout: true
        )

      assert status != 0
      refute output =~ "none"
    end

    test "refuses an identifier the shell would run" do
      app = sample_app(identifier: "com.example.$(touch owned)")
      assert {:error, "macOS takes an app identifier" <> _rest} = MacOS.launcher_script(app)
    end
  end

  property "sh_quote/1 makes one word of any text" do
    check all(value <- awkward_text(), not String.contains?(value, "\0")) do
      assert {^value, 0} = System.cmd("/bin/sh", ["-c", "printf %s " <> MacOS.sh_quote(value)])
    end
  end

  describe "unshipped/1" do
    @native "lib/hob_native-0.2.0/priv/native/"

    test "drops crash dumps, instrumented emulators and Rustler's spare copy" do
      dropped = [
        "bin/erl_crash.dump",
        "erl_crash.dump",
        "erts-17.1/bin/beam.debug.smp",
        "erts-17.1/bin/beam.lcnt.emu",
        @native <> "hob_nif.so"
      ]

      kept = [
        "erts-17.1/bin/beam.smp",
        "erts-17.1/bin/beam.emu",
        "lib/notes-1.0/ebin/Elixir.Notes.Debug.beam",
        "lib/notes-1.0/priv/beam.debug.smp",
        "lib/notes-1.0/priv/erl_crash.dump",
        "lib/notes-1.0/priv/native/hob_nif.so",
        "lib/notes-1.0/priv/native/hob_nif_x.so",
        @native <> "hob_nif_vanilla.so"
      ]

      assert Enum.sort(MacOS.unshipped(dropped ++ kept)) == Enum.sort(dropped)
    end

    test "keeps the inspector's library beside a production one: a dev release loads it" do
      files = for name <- ~w(vanilla vanilla-inspect), do: @native <> "hob_nif_#{name}.so"
      assert MacOS.unshipped([@native <> "hob_nif.so" | files]) == [@native <> "hob_nif.so"]
    end

    property "whichever library a release loads stays, whatever else was built" do
      variant =
        map(
          {member_of(~w(vanilla gpui-component)), member_of(["", "-inspect"])},
          &Tuple.to_list/1
        )

      check all(
              loaded <- variant,
              others <- list_of(variant, max_length: 4),
              source_build? <- boolean(),
              spare? <- boolean()
            ) do
        source = &"#{@native}hob_nif_#{&1}.so"
        downloaded = &"#{@native}libhob_nif-v1-nif-2.15-aarch64-apple-darwin--#{&1}.so"
        name = if source_build?, do: source, else: downloaded

        files =
          [name.(loaded)] ++
            Enum.flat_map(others, &[source.(&1), downloaded.(&1)]) ++
            if(spare?, do: [@native <> "hob_nif.so"], else: [])

        refute name.(loaded) in MacOS.unshipped(files)
      end
    end

    test "keeps a plain library that is the only one" do
      assert MacOS.unshipped([@native <> "hob_nif.so"]) == []
    end
  end

  describe "broken_links/1" do
    property "accepts a relative link exactly when it stays in the bundle", %{tmp_dir: dir} do
      bundle = write_tree!(Path.join(dir, "N.app"), %{"a/b/file" => "", "c/file" => ""})
      write_tree!(dir, %{"file" => "", "a/file" => "", "c/file" => ""})
      step = member_of(["..", ".", "a", "b", "c"])

      check all(steps <- list_of(step, max_length: 6), place <- member_of(["a", "a/b", "c"])) do
        link = Path.join([bundle, place, "link"])
        target = Path.join(steps ++ ["file"])
        File.ln_s!(target, link)
        broken = MacOS.broken_links(bundle)
        # Only -e of GNU's realpath fails for a missing file, so that is asked separately.
        exists? = File.exists?(link)
        {found, _status} = System.cmd("realpath", [link], stderr_to_stdout: true)
        File.rm!(link)

        whole? = exists? and String.starts_with?(found, bundle <> "/")
        assert broken == if(whole?, do: [], else: [link])
      end
    end

    test "names absolute links, links to nothing and links that leave by another link", %{
      tmp_dir: dir
    } do
      bundle =
        write_tree!(Path.join(dir, "N.app"), %{
          "file" => "",
          "whole" => {:link, "file"},
          "nothing" => {:link, "gone"},
          "elsewhere" => {:link, "/etc/hosts"},
          "itself" => {:link, Path.join(dir, "N.app/file")},
          "deep/er/up" => {:link, "../.."},
          "deep/er/out" => {:link, "up/../N.app/file"}
        })

      assert bundle |> MacOS.broken_links() |> Enum.map(&Path.relative_to(&1, bundle)) ==
               ["deep/er/out", "elsewhere", "itself", "nothing"]
    end
  end

  describe "package/3" do
    # As Mix writes it, less what doesn't matter here.
    @erl """
    #!/bin/sh
    BINDIR="$(cd "$(dirname "$0")" && pwd -P)"
    ROOTDIR="${ERL_ROOTDIR:-"$(dirname "$(dirname "$BINDIR")")"}"
    export ROOTDIR
    export BINDIR
    exec "$BINDIR/erlexec" ${1+"$@"}
    """

    setup %{tmp_dir: dir} do
      write_tree!(dir, %{
        "icons/icon.icns" => "icns",
        "release/bin/sample_notes" => "#!/bin/sh\n",
        "release/releases/COOKIE" => "secret",
        "release/releases/start_erl.data" => "17.1 1.2.3",
        "release/releases/1.2.3/sample_notes.rel" => "",
        "release/erts-17.1/bin/beam.smp" =>
          universal([thin(:executable, :x86_64), thin(:executable, :arm64)]),
        "release/erts-17.1/bin/erl" => @erl,
        "release/erts-17.1/bin/epmd" => thin(:executable),
        "release/erts-17.1/bin/erl_child_setup" => thin(:executable),
        "release/erts-17.1/bin/heart" => thin(:executable),
        "release/erts-17.1/bin/inet_gethost" => thin(:executable),
        "release/lib/notes-1.0/priv/lib.1.dylib" => thin(:dylib),
        "release/lib/notes-1.0/priv/lib.dylib" => {:link, "lib.1.dylib"},
        "release/erl_crash.dump" => "old",
        "release/tmp/log/erlang.log.1" => "from the developer's machine"
      })

      app =
        sample_app(release_dir: Path.join(dir, "release"), icons_dir: Path.join(dir, "icons"))

      %{app: app, out: Path.join(dir, "out")}
    end

    test "makes a bundle that any user can run", %{app: app, out: out} do
      File.chmod!(Path.join(app.release_dir, "releases/COOKIE"), 0o600)

      assert {:ok, bundle} = MacOS.package(app, out)
      assert bundle == Path.join(out, "Sample Notes.app")

      assert files(bundle) == [
               {"Contents/Info.plist", 0o644},
               {"Contents/MacOS/Sample Notes", 0o755},
               {"Contents/MacOS/beam.smp", 0o644},
               {"Contents/MacOS/epmd", 0o644},
               {"Contents/MacOS/erl_child_setup", 0o644},
               {"Contents/MacOS/inet_gethost", 0o644},
               {"Contents/Resources/THIRD-PARTY-NOTICES.txt", 0o644},
               {"Contents/Resources/icon.icns", 0o644},
               {"Contents/Resources/release/bin/sample_notes", 0o755},
               {"Contents/Resources/release/erts-17.1/bin/erl", 0o755},
               {"Contents/Resources/release/erts-17.1/bin/heart", 0o644},
               {"Contents/Resources/release/lib/notes-1.0/priv/lib.1.dylib", 0o644},
               {"Contents/Resources/release/lib/notes-1.0/priv/lib.dylib", "lib.1.dylib"},
               {"Contents/Resources/release/releases/1.2.3/sample_notes.rel", 0o644},
               {"Contents/Resources/release/releases/COOKIE", 0o644},
               {"Contents/Resources/release/releases/start_erl.data", 0o644}
             ]

      plist = bundle |> Path.join("Contents/Info.plist") |> File.read!() |> read_plist!()
      assert plist["LSArchitecturePriority"] == ["arm64", "x86_64"]
    end

    test "carries the licence notices, and logs what they lack", %{app: app, out: out} do
      {:ok, notices} = Notices.collect(app.release_dir)

      log =
        capture_log(fn ->
          assert {:ok, bundle} = MacOS.package(app, out)
          file = Path.join(bundle, "Contents/Resources/THIRD-PARTY-NOTICES.txt")
          assert File.read!(file) == notices.text
        end)

      assert notices.warnings != []
      for warning <- notices.warnings, do: assert(log =~ warning)
    end

    test "starts Erlang with its emulator in Contents/MacOS and the rest in PATH", context do
      %{app: app, out: out} = context

      # Stands in for erlexec, and says what the real one would go by.
      write_tree!(app.release_dir, %{
        "erts-17.1/bin/erlexec" => """
        #!/bin/sh
        printf '%s\\n' "$BINDIR" "$ROOTDIR" "${PATH%%:*}" "$#" "$2"
        """
      })

      assert {:ok, bundle} = MacOS.package(app, out)
      release = Path.join(bundle, "Contents/Resources/release")
      bin = Path.join(release, "erts-17.1/bin")

      assert {output, 0} = System.cmd(Path.join(bin, "erl"), ["-noshell", "a b"])

      # The folder's real path, which on a Mac differs from its name in /tmp.
      {real, 0} = System.cmd("pwd", ["-P"], cd: bundle)
      real = String.trim_trailing(real, "\n")

      assert String.split(output, "\n", trim: true) == [
               real <> "/Contents/MacOS",
               real <> "/Contents/Resources/release",
               String.replace_prefix(bin, bundle, real),
               "2",
               "a b"
             ]
    end

    test "refuses an app named like a program it moves", %{app: app, out: out} do
      for name <- ["epmd", "Inet_gethost", "Beam.smp"] do
        assert {:error, sentence} = MacOS.package(%{app | name: name}, out)
        assert sentence =~ "A Mac app can't be called #{name}, "
      end

      assert File.ls!(out) == []
      assert {:ok, bundle} = MacOS.package(%{app | name: "Heart"}, out)
      assert File.read!(Path.join(bundle, "Contents/MacOS/Heart")) =~ "#!/bin/sh"
    end

    test "refuses a release without its own Erlang, or with two", %{app: app, out: out} do
      write_tree!(app.release_dir, %{"erts-17.2/bin/erl" => @erl})

      assert {:error, "The release has more than one Erlang in it: erts-17.1, erts-17.2." <> _} =
               MacOS.package(app, out)

      File.rm_rf!(Path.join(app.release_dir, "erts-17.1"))
      File.rm!(Path.join(app.release_dir, "erts-17.2/bin/erl"))
      assert {:error, "The release has no Erlang in it." <> _rest} = MacOS.package(app, out)
      assert File.ls!(out) == []
    end

    property "needs exactly one Erlang with its erl script, whatever lies beside it", context do
      %{app: app, out: out} = context
      File.rm_rf!(Path.join(app.release_dir, "erts-17.1"))

      check all(
              folders <- map_of(integer(1..9), boolean(), max_length: 4),
              max_runs: 40
            ) do
        for {version, erlang?} <- folders do
          file = if erlang?, do: "erl", else: "notes.txt"
          write_tree!(app.release_dir, %{"erts-#{version}/bin/#{file}" => @erl})
        end

        result = MacOS.package(app, out)

        case for({version, true} <- folders, do: version) do
          [_one] -> assert {:ok, _bundle} = result
          _none_or_several -> assert {:error, "The release has " <> _rest} = result
        end

        for {version, _erlang?} <- folders,
            do: File.rm_rf!(Path.join(app.release_dir, "erts-#{version}"))
      end
    end

    test "refuses an erl script it can't point at the emulator", %{app: app, out: out} do
      write_tree!(app.release_dir, %{
        "erts-17.1/bin/erl" => """
        #!/bin/sh
        # exec "$BINDIR/erlexec"
        exec something-else
        """
      })

      assert {:error, "The release's erl script" <> _rest} = MacOS.package(app, out)
      refute File.exists?(Path.join(out, "Sample Notes.app"))
    end

    property "puts back the symlinks of a framework that mix release flattened", context do
      %{app: app, out: out, tmp_dir: dir} = context
      whole = Path.join(dir, "whole")
      priv = "lib/notes-1.0/priv/frameworks"

      check all(
              versions <- map(list_of(member_of(~w(A B C 1.0)), min_length: 1), &Enum.uniq/1),
              current <- member_of(versions),
              names <-
                map(list_of(member_of(~w(Resources/Info.plist Headers/f.h Extra))), &Enum.uniq/1),
              nested? <- boolean(),
              max_runs: 25
            ) do
        framework = framework("F.framework", versions, current, ["F" | names])
        inside = "F.framework/Versions/#{current}/Frameworks/"
        inner = if nested?, do: framework(inside <> "G.framework", ["A"], "A", ["G"]), else: %{}
        write_tree!(whole, Map.merge(framework, inner))

        # As `mix release` copies an app's priv.
        File.mkdir_p!(Path.join(app.release_dir, priv))
        File.cp_r!(whole, Path.join(app.release_dir, priv), dereference_symlinks: true)

        assert {:ok, bundle} = MacOS.package(app, out)
        packaged = Path.join([bundle, "Contents/Resources/release", priv])
        assert contents(packaged) == contents(whole)

        File.rm_rf!(whole)
        File.rm_rf!(Path.join(app.release_dir, priv))
      end
    end

    test "puts back the links beside Versions when the current version still is one", context do
      %{app: app, out: out} = context
      framework = "lib/notes-1.0/priv/F.framework/"

      write_tree!(app.release_dir, %{
        (framework <> "Versions/A/F") => "of A",
        (framework <> "Versions/Current") => {:link, "A"},
        (framework <> "F") => "of A"
      })

      assert {:ok, bundle} = MacOS.package(app, out)

      assert File.read_link!(Path.join([bundle, "Contents/Resources/release", framework, "F"])) ==
               "Versions/Current/F"
    end

    test "leaves alone what isn't a copy in a framework", %{app: app, out: out} do
      framework = "lib/notes-1.0/priv/F.framework/"

      write_tree!(app.release_dir, %{
        (framework <> "Versions/A/F") => "one",
        (framework <> "Versions/Current/F") => "two",
        (framework <> "F") => "three"
      })

      # A link that leads out of the app stays one, for package/3 to refuse, although it leads to
      # the same as is in the framework.
      outside = Path.join(app.release_dir, "../shared")
      File.write!(outside, "of A")
      linked = Path.join(app.release_dir, "lib/notes-1.0/priv/G.framework")

      write_tree!(linked, %{
        "Versions/A/G" => "of A",
        "Versions/Current/G" => "of A",
        "G" => {:link, outside}
      })

      assert {:error, "macOS doesn't accept symlinks" <> _rest} = MacOS.package(app, out)
      File.rm_rf!(linked)

      assert {:ok, bundle} = MacOS.package(app, out)
      packaged = Path.join([bundle, "Contents/Resources/release", framework])
      assert contents(packaged) == contents(Path.join(app.release_dir, framework))
    end

    # The files of a framework as Apple lays them out, for `write_tree!/2`.
    defp framework(path, versions, current, names) do
      files =
        for version <- versions,
            name <- names,
            into: %{},
            do: {"#{path}/Versions/#{version}/#{name}", "#{name} of #{version}"}

      links =
        for name <- names,
            top = name |> Path.split() |> hd(),
            into: %{},
            do: {"#{path}/#{top}", {:link, "Versions/Current/#{top}"}}

      files |> Map.merge(links) |> Map.put("#{path}/Versions/Current", {:link, current})
    end

    # Every file with what is in it, or where a symlink points.
    defp contents(dir) do
      for {name, mode_or_target} <- files(dir) do
        if is_binary(mode_or_target),
          do: {name, {:link, mode_or_target}},
          else: {name, File.read!(Path.join(dir, name))}
      end
    end

    test "replaces an earlier bundle", %{app: app, out: out} do
      write_tree!(out, %{"Sample Notes.app/Contents/Resources/release/lib/old/gone.so" => "old"})
      assert {:ok, bundle} = MacOS.package(app, out)
      refute File.exists?(Path.join(bundle, "Contents/Resources/release/lib/old"))
    end

    test "changes nothing in the release, even through a symlink to it", %{app: app, out: out} do
      before = files(app.release_dir)
      link = app.release_dir <> "-current"
      File.ln_s!(app.release_dir, link)

      for release_dir <- [app.release_dir, link] do
        assert {:ok, bundle} = MacOS.package(%{app | release_dir: release_dir}, out)
        release = Path.join(bundle, "Contents/Resources/release")
        assert File.lstat!(release).type == :directory
        refute File.exists?(Path.join(release, "erl_crash.dump"))
        assert files(app.release_dir) == before
      end
    end

    test "refuses to delete its own input or copy a folder into itself", %{app: app, out: out} do
      {:ok, bundle} = MacOS.package(app, out)
      inner = Path.join(bundle, "Contents/Resources/release")
      File.ln_s!(inner, Path.join(app.icons_dir, "shipped"))
      File.ln_s!(app.release_dir, app.release_dir <> "-current")
      before = {tree(app.release_dir), tree(bundle)}

      for {app, output_dir} <- [
            {%{app | release_dir: inner}, out},
            {%{app | release_dir: Path.join(app.icons_dir, "shipped")}, out},
            {%{app | icons_dir: Path.join(bundle, "Contents/Resources")}, out},
            {app, app.release_dir},
            {app, Path.join(app.release_dir, "dist/deep")},
            {app, Path.join(app.release_dir <> "-current", "dist/deep")},
            {%{app | release_dir: app.release_dir <> "-current"},
             Path.join(app.release_dir, "dist")}
          ] do
        assert {:error, sentence} = MacOS.package(app, output_dir)
        assert sentence =~ "Choose another folder"
      end

      assert {tree(app.release_dir), tree(bundle)} == before
    end

    test "names a missing release, icon and broken link", %{app: app, out: out} do
      assert {:error, sentence} = MacOS.package(%{app | otp_app: "other"}, out)
      assert sentence =~ "bin/other is missing. Run mix release."

      link = Path.join(app.release_dir, "lib/link")
      File.ln_s!("/nowhere", link)
      assert {:error, sentence} = MacOS.package(app, out)
      assert String.ends_with?(sentence, "out of the app: " <> link)

      icon = Path.join(app.icons_dir, "icon.icns")
      File.rm!(icon)
      assert {:error, "There is no icon at " <> rest} = MacOS.package(app, out)
      assert String.starts_with?(rest, icon <> ". mix hob.icon --platforms")
    end

    test "keeps the earlier bundle when it can't make a new one", %{
      app: app,
      out: out,
      tmp_dir: dir
    } do
      # Or a failure here would leave folders that the next run can't clear.
      on_exit(fn -> System.cmd("chmod", ["-R", "u+w", dir]) end)
      {:ok, bundle} = MacOS.package(app, out)
      before = tree(out)

      File.ln_s!("/nowhere", Path.join(app.release_dir, "lib/link"))
      # The copy of a folder nobody may write to has to be cleared away too.
      File.chmod!(Path.join(app.release_dir, "lib/notes-1.0"), 0o555)
      assert {:error, "macOS doesn't accept symlinks" <> _rest} = MacOS.package(app, out)
      assert tree(out) == before

      File.rm!(Path.join(app.release_dir, "lib/link"))
      assert MacOS.package(app, out) == {:ok, bundle}
      File.chmod!(Path.join(app.release_dir, "lib/notes-1.0"), 0o755)
      assert tree(out) == before
    end

    test "replaces a bundle that can't be deleted, and keeps one that can't be moved", %{
      app: app,
      out: out,
      tmp_dir: dir
    } do
      on_exit(fn -> System.cmd("chmod", ["-R", "u+w", dir]) end)
      {:ok, bundle} = MacOS.package(app, out)
      File.write!(Path.join(bundle, "Contents/old"), "")
      File.chmod!(Path.join(bundle, "Contents"), 0o555)

      assert MacOS.package(app, out) == {:ok, bundle}
      refute File.exists?(Path.join(bundle, "Contents/old"))
      assert File.ls!(out) == ["Sample Notes.app"]

      # Moving a folder into another one changes its `..`, so it has to be writable itself.
      before = tree(out)
      File.chmod!(bundle, 0o555)
      assert {:error, "Can't replace " <> _rest} = MacOS.package(app, out)
      File.chmod!(bundle, 0o755)
      assert tree(out) == before
    end

    test "says so when the output folder can't be made", %{app: app, tmp_dir: dir} do
      file = Path.join(dir, "file")
      File.write!(file, "")
      assert {:error, "Can't make the folder " <> _rest} = MacOS.package(app, file)
    end

    test "can take the icon from the bundle it replaces", %{app: app, out: out} do
      {:ok, bundle} = MacOS.package(app, out)
      icon = Path.join(app.icons_dir, "icon.icns")
      File.rm!(icon)
      File.ln_s!(Path.join(bundle, "Contents/Resources/icon.icns"), icon)

      assert {:ok, ^bundle} = MacOS.package(app, out)
      assert File.read!(Path.join(bundle, "Contents/Resources/icon.icns")) == "icns"
    end

    test "replaces a bundle that is a symlink, not what it points to", %{app: app, out: out} do
      File.mkdir_p!(out)
      File.ln_s!(app.release_dir, Path.join(out, "Sample Notes.app"))
      before = tree(app.release_dir)

      assert {:ok, bundle} = MacOS.package(app, out)
      assert File.lstat!(bundle).type == :directory
      assert tree(app.release_dir) == before
    end

    test "refuses a bad option before touching anything", %{app: app, out: out} do
      assert {:error, "build_version must be" <> _rest} =
               MacOS.package(app, out, build_version: "rc1")

      refute File.exists?(out)
    end
  end

  describe "signing_order/3" do
    defp bundle_contents do
      folder =
        member_of(["Contents", "MacOS", "lib", "bin", "Help.app", "F.framework", "x.bundle"])

      entry = {list_of(folder, max_length: 5), member_of(["beam.smp", "a", "b.so", "c.dylib"])}

      gen all(
            entries <- list_of({entry, member_of([:executable, :dylib, :bundle])}, max_length: 12)
          ) do
        code =
          entries
          |> Map.new(fn {{folders, name}, type} ->
            {Path.join(["/out/N.app" | folders] ++ [name]), type}
          end)
          |> Enum.to_list()

        nested =
          for {path, _type} <- code,
              parent <- parents(path),
              Path.extname(parent) != "" and parent =~ ~r/\.(app|framework|bundle)\z/,
              uniq: true,
              do: parent

        {code, nested}
      end
    end

    defp parents("/out/N.app"), do: []

    defp parents(path) do
      case Path.dirname(path) do
        "/out/N.app" -> []
        parent -> [parent | parents(parent)]
      end
    end

    property "signs everything once, contents before what holds them, in one order" do
      check all({code, nested} <- bundle_contents(), seed <- integer()) do
        steps = MacOS.signing_order("/out/N.app", code, nested)
        paths = Enum.map(steps, & &1.path)

        assert Enum.sort(paths) ==
                 Enum.sort(["/out/N.app" | nested] ++ Enum.map(code, &elem(&1, 0)))

        Enum.reduce(paths, [], fn path, signed ->
          refute Enum.any?(signed, &String.starts_with?(path, &1 <> "/"))
          [path | signed]
        end)

        :rand.seed(:exsss, seed)

        assert steps ==
                 MacOS.signing_order("/out/N.app", Enum.shuffle(code), Enum.shuffle(nested))
      end
    end

    property "only emulators and the app get entitlements, and never a library" do
      check all({code, nested} <- bundle_contents()) do
        for step <- MacOS.signing_order("/out/N.app", code, nested) do
          emulator? =
            step.kind == :executable and step.path == "/out/N.app/Contents/MacOS/beam.smp"

          assert step.entitlements? == (emulator? or step.path == "/out/N.app")
        end
      end
    end

    test "signs libraries before the programs beside them" do
      code = [{"/out/N.app/a", :executable}, {"/out/N.app/b.so", :bundle}]

      assert ["b.so", "a", "N.app"] =
               for(step <- MacOS.signing_order("/out/N.app", code), do: Path.basename(step.path))
    end

    test "gives an emulator of another flavour the entitlements, but not a program like it" do
      emulator = "/out/N.app/Contents/MacOS/beam.emu"
      other = "/out/N.app/Contents/MacOS/beam_helper"

      assert [%{entitlements?: false}, _app] =
               MacOS.signing_order("/out/N.app", [{other, :executable}])

      assert [%{entitlements?: true}, _app] =
               MacOS.signing_order("/out/N.app", [{emulator, :executable}])
    end
  end

  defp info_plist(app, options \\ [], architectures \\ []) do
    {:ok, plist} = MacOS.info_plist(app, options, architectures)
    read_plist!(plist)
  end

  defp launcher(app) do
    {:ok, script} = MacOS.launcher_script(app)
    script
  end

  # Folders too, also empty ones.
  defp tree(dir), do: {files(dir), dir |> Path.join("**") |> Path.wildcard(match_dot: true)}

  # Every file with its permissions, or where a symlink points.
  defp files(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.flat_map(fn path ->
      name = Path.relative_to(path, dir)

      case File.lstat!(path) do
        %{type: :regular, mode: mode} -> [{name, Bitwise.band(mode, 0o777)}]
        %{type: :symlink} -> [{name, File.read_link!(path)}]
        %{type: :directory} -> []
      end
    end)
    |> Enum.sort()
  end
end

defmodule HobDev.Release.MacOSToolsTest do
  # These replace PATH, so that Apple's tools are scripts that write down how they were called.
  use ExUnit.Case, async: false

  import HobDev.Release.TestSupport

  alias HobDev.Release.MacOS

  @moduletag :tmp_dir

  setup_all do
    Mix.ensure_application!(:xmerl)
    :ok
  end

  setup %{tmp_dir: dir} do
    tools = %{
      "codesign" => ~S"""
      for last; do :; done
      case "$*" in *"$REFUSE"*) echo "refused: $REFUSE"; exit 1;; esac
      while [ $# -gt 0 ]; do
        if [ "$1" = --entitlements ]; then cp "$2" "$LOG.$(basename "$last").plist"; fi
        shift
      done
      """,
      "ditto" => ~S"""
      if [ "$1" = -c ]; then for last; do :; done; echo zip > "$last"; else cp -RP "$1" "$2"; fi
      """,
      "hdiutil" => ~S"""
      for last; do :; done
      while [ "$1" != -srcfolder ]; do shift; done
      ls "$2" > "$last"
      """,
      "plutil" => ~S"""
      for last; do :; done
      grep -q "<key>CFBundleExecutable" "$last" || { echo "no value"; exit 1; }
      sed -n 's|.*<key>CFBundleExecutable</key><string>\(.*\)</string>.*|\1|p' "$last"
      """,
      "xcrun" => ~S"""
      [ -z "$PROGRESS" ] || echo "$PROGRESS" >&2
      printf '%s' "$ANSWER"
      """
    }

    scripts =
      for {name, body} <- tools, into: %{} do
        {name, "#!/bin/sh\n(printf '%s\\037' #{name} \"$@\"; echo) >> \"$LOG\"\n" <> body}
      end

    path = System.fetch_env!("PATH")
    log = Path.join(dir, "log")
    env = %{"PATH" => write_tree!(Path.join(dir, "tools"), scripts) <> ":" <> path, "LOG" => log}
    System.put_env(Map.merge(env, %{"REFUSE" => "nothing at all", "ANSWER" => ""}))

    on_exit(fn ->
      System.put_env("PATH", path)
      for name <- ["LOG", "REFUSE", "ANSWER", "PROGRESS"], do: System.delete_env(name)
    end)

    release = "N.app/Contents/Resources/release/"

    bundle =
      dir
      |> write_tree!(%{
        "N.app/Contents/MacOS/N" => "#!/bin/sh\n",
        "N.app/Contents/MacOS/beam.smp" => thin(:executable),
        (release <> "erts-17.1/bin/erlexec") => thin(:executable),
        (release <> "lib/a-1/priv/a.node") => thin(:bundle),
        (release <> "lib/a-1/priv/link.so") => {:link, "a.node"},
        (release <> "lib/a-1/ebin/a.app") => "{application, a, []}.",
        (release <> "lib/a-1/priv/plain.bundle/index.js") => "",
        (release <> "lib/a-1/priv/H.app/Contents/Info.plist") =>
          "<key>CFBundleExecutable</key><string>Main</string>",
        (release <> "lib/a-1/priv/H.app/Contents/MacOS/Main") => thin(:executable),
        (release <> "lib/a-1/priv/H.app/Contents/MacOS/Other") => thin(:executable)
      })
      |> Path.join("N.app")

    %{app: sample_app(), bundle: bundle, log: log, release: Path.join(dir, release) <> "/"}
  end

  defp calls(log) do
    for line <- log |> File.read!() |> String.split("\n", trim: true),
        do: String.split(line, "\x1F", trim: true)
  end

  test "sign/4 signs what it finds from the inside out and has the result verified", context do
    %{app: app, bundle: bundle, release: release} = context
    identity = "Developer ID Application: Example (TEAM)"
    assert {:ok, signed} = MacOS.sign(app, bundle, identity)

    assert signed == [
             # H.app's own program is signed with H.app.
             release <> "lib/a-1/priv/H.app/Contents/MacOS/Other",
             release <> "lib/a-1/priv/a.node",
             release <> "lib/a-1/priv/H.app",
             release <> "erts-17.1/bin/erlexec",
             bundle <> "/Contents/MacOS/beam.smp",
             bundle
           ]

    calls = Enum.filter(calls(context.log), &(hd(&1) == "codesign"))
    {signing, verifying} = Enum.split(calls, length(signed))

    common = ["codesign", "--force", "--sign", identity, "--timestamp"]
    runtime = common ++ ["--options", "runtime"]
    id = "com.example.sample-notes."
    [other, node, helper, erlexec, beam, ^bundle] = signed

    file = signing |> Enum.at(4) |> Enum.at(8)
    refute File.exists?(file)
    entitled = runtime ++ ["--entitlements", file]

    assert signing == [
             runtime ++ ["--identifier", id <> "Other", other],
             common ++ ["--identifier", id <> "a.node", node],
             runtime ++ [helper],
             runtime ++ ["--identifier", id <> "erlexec", erlexec],
             entitled ++ ["--identifier", id <> "beam.smp", beam],
             entitled ++ [bundle]
           ]

    # The app's check leaves out the signatures of the programs in it.
    assert verifying ==
             Enum.map(signed, &["codesign", "--verify", "--strict", &1]) ++
               [["codesign", "--verify", "--deep", "--strict", bundle]]
  end

  test "sign/4 gives the emulator and the app the caller's entitlements", context do
    microphone = "com.apple.security.device.audio-input"
    unsigned = "com.apple.security.cs.allow-unsigned-executable-memory"
    changes = %{microphone => true, unsigned => false}
    assert {:ok, _signed} = MacOS.sign(context.app, context.bundle, "-", changes)

    for name <- ["beam.smp", "N.app"] do
      assert read_plist!(File.read!("#{context.log}.#{name}.plist")) == %{
               "com.apple.security.cs.allow-jit" => true,
               "com.apple.security.cs.disable-library-validation" => true,
               microphone => true,
               unsigned => false
             }
    end
  end

  test "sign/4 leaves a framework's own library to the framework", context do
    # As Apple lays them out. What is beside the library has to be signed before both.
    framework = context.release <> "lib/a-1/priv/F.framework"

    write_tree!(framework, %{
      "Versions/A/F" => thin(:dylib),
      "Versions/A/helper" => thin(:executable),
      "Versions/A/Resources/Info.plist" => "<key>CFBundleExecutable</key><string>F</string>",
      "Versions/Current" => {:link, "A"},
      "Resources" => {:link, "Versions/Current/Resources"},
      "F" => {:link, "Versions/Current/F"}
    })

    assert {:ok, signed} = MacOS.sign(context.app, context.bundle, "-")

    assert Enum.filter(signed, &String.starts_with?(&1, framework)) ==
             [framework <> "/Versions/A/helper", framework]
  end

  test "sign/4 signs every kind of nested bundle as one", context do
    priv = context.release <> "lib/a-1/priv/"

    for type <- ~w(.app .appex .bundle .xpc) do
      write_tree!(priv <> "B" <> type, %{
        "Contents/Info.plist" => "<key>CFBundleExecutable</key><string>B</string>",
        "Contents/MacOS/B" => thin(:executable)
      })
    end

    assert {:ok, signed} = MacOS.sign(context.app, context.bundle, "-")
    of_b = Enum.filter(signed, &String.starts_with?(&1, priv <> "B."))
    assert of_b == for(type <- ~w(.app .appex .bundle .xpc), do: priv <> "B" <> type)
  end

  test "sign/4 stops when it can't tell a nested bundle's main program", context do
    File.write!(context.release <> "lib/a-1/priv/H.app/Contents/Info.plist", "<dict/>")

    assert MacOS.sign(context.app, context.bundle, "-") ==
             {:error, "plutil failed (exit 1):\nno value"}

    refute Enum.any?(calls(context.log), &(hd(&1) == "codesign"))
  end

  test "sign/4 asks for no timestamp with an ad-hoc signature", context do
    assert {:ok, _signed} = MacOS.sign(context.app, context.bundle, "-")
    refute Enum.any?(calls(context.log), &("--timestamp" in &1))
  end

  test "sign/4 stops at the first refusal, also of the finished app", context do
    System.put_env("REFUSE", "a.node")

    assert MacOS.sign(context.app, context.bundle, "-") ==
             {:error, "codesign failed (exit 1):\nrefused: a.node"}

    assert ["codesign" | _args] = last = List.last(calls(context.log))
    assert List.last(last) =~ "a.node"

    emulator = context.bundle <> "/Contents/MacOS/beam.smp"

    for refused <- ["--verify --strict " <> emulator, "--verify --deep"] do
      System.put_env("REFUSE", refused)

      assert MacOS.sign(context.app, context.bundle, "-") ==
               {:error, "codesign failed (exit 1):\nrefused: #{refused}"}
    end
  end

  test "sign/4 says when there is no app to sign", context do
    missing = context.bundle <> ".old"
    assert MacOS.sign(context.app, missing, "-") == {:error, "There is no app at #{missing}."}
  end

  test "sign/4 refuses a release built for another system", context do
    File.write!(context.bundle <> "/Contents/MacOS/beam.smp", "\x7FELF" <> <<0::256>>)

    assert {:error, sentence} = MacOS.sign(context.app, context.bundle, "-")
    assert sentence =~ "#{context.bundle} holds no Erlang for macOS. Run mix release on a Mac"
  end

  test "create_dmg/4 puts the app beside a link to Applications and signs the image", context do
    dmg = Path.join(Path.dirname(context.bundle), "Notes.dmg")
    assert MacOS.create_dmg(context.app, context.bundle, dmg, "Me") == {:ok, dmg}
    assert File.read!(dmg) == "Applications\nN.app\n"

    assert [_ditto, hdiutil, signing, verifying] = calls(context.log)
    staging = Enum.at(hdiutil, 5)
    refute File.exists?(staging)

    assert hdiutil ==
             ["hdiutil", "create", "-volname", "Sample Notes", "-srcfolder", staging] ++
               ["-format", "UDZO", "-ov", dmg]

    assert signing ==
             ["codesign", "--force", "--sign", "Me", "--timestamp"] ++
               ["--identifier", "com.example.sample-notes.dmg", dmg]

    assert verifying == ["codesign", "--verify", "--strict", dmg]
  end

  test "create_zip/2 uses ditto, which keeps the bundle's folder and symlinks", context do
    zip = Path.join(Path.dirname(context.bundle), "Notes.zip")
    assert MacOS.create_zip(context.bundle, zip) == {:ok, zip}
    assert calls(context.log) == [["ditto", "-c", "-k", "--keepParent", context.bundle, zip]]
  end

  describe "notarize/2" do
    test "succeeds only when Apple accepts, although notarytool always exits with 0" do
      login = {:keychain_profile, "notary"}

      System.put_env("ANSWER", ~s({"id":"1-2","status":"Accepted","message":"done"}))
      System.put_env("PROGRESS", "(what notarytool says on its error output)")
      assert MacOS.notarize("N.dmg", login) == {:ok, "1-2"}

      System.delete_env("PROGRESS")
      System.put_env("ANSWER", ~s({"id":"1-2","status":"Invalid","message":"done"}))

      assert MacOS.notarize("N.dmg", login) ==
               {:error,
                "Apple didn't accept N.dmg: Invalid. To see why, run " <>
                  "xcrun notarytool log 1-2 with the same login."}

      System.put_env("ANSWER", "Processing complete")
      assert {:error, sentence} = MacOS.notarize("N.dmg", login)
      assert sentence =~ "can't be read:\nProcessing complete"
    end

    test "logs in with a stored profile or an API key", %{log: log} do
      key = %{key_path: "k.p8", key_id: "ID"}

      for login <- [
            {:keychain_profile, "p"},
            {:api_key, Map.put(key, :issuer, "I")},
            {:api_key, key}
          ],
          do: MacOS.notarize("N.dmg", login)

      submit = &(~w(xcrun notarytool submit N.dmg) ++ &1 ++ ~w(--wait --output-format json))

      assert calls(log) == [
               submit.(~w(--keychain-profile p)),
               submit.(~w(--key k.p8 --key-id ID --issuer I)),
               submit.(~w(--key k.p8 --key-id ID))
             ]
    end

    test "an error says nothing about the login, even if notarytool does", %{tmp_dir: dir} do
      login = {:api_key, %{key_path: "/secret/key.p8", key_id: "KEYID", issuer: "ISSUER"}}
      System.put_env("ANSWER", "no KEYID of ISSUER in /secret/key.p8")
      assert {:error, unreadable} = MacOS.notarize("N.dmg", login)

      write_tree!(dir, %{"failing/xcrun" => "#!/bin/sh\necho \"$@\"\nexit 69\n"})
      System.put_env("PATH", Path.join(dir, "failing"))

      assert {:error, "xcrun failed (exit 69):" <> _rest = failed} =
               MacOS.notarize("N.dmg", login)

      for sentence <- [unreadable, failed],
          secret <- ["KEYID", "ISSUER", "/secret"],
          do: refute(sentence =~ secret)
    end
  end

  test "staple/1 checks that the ticket is there", %{log: log} do
    assert MacOS.staple("N.app") == :ok
    assert calls(log) == [~w(xcrun stapler staple N.app), ~w(xcrun stapler validate N.app)]
  end

  test "every step names the tool it lacks and how to get it", context do
    System.put_env("PATH", Path.dirname(context.bundle))
    %{app: app, bundle: bundle} = context

    for {tool, result} <- [
          {"codesign", MacOS.sign(app, bundle, "-")},
          {"ditto", MacOS.create_zip(bundle, "N.zip")},
          {"ditto", MacOS.create_dmg(app, bundle, "N.dmg", "-")}
        ] do
      assert result ==
               {:error, "#{tool} not found. It comes with macOS, and this step needs a Mac."}
    end

    for result <- [MacOS.staple(bundle), MacOS.notarize("N.zip", {:keychain_profile, "p"})] do
      assert {:error, "xcrun not found. " <> hint} = result
      assert hint =~ "xcode-select --install"
    end
  end
end
