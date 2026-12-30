defmodule HobDev.Release.MacOSTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import HobDev.Release.TestSupport

  alias HobDev.Release.MacOS

  @moduletag :tmp_dir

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
        |> MacOS.info_plist(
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
        |> read_plist!()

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
      plist = read_plist!(MacOS.info_plist(sample_app()))
      assert plist["LSMinimumSystemVersion"] == "13.0"

      for key <- ["LSArchitecturePriority", "CFBundleDocumentTypes"],
          do: refute(is_map_key(plist, key))
    end

    property "any text comes back as it was, less what XML can't hold" do
      check all(
              name <- string(:printable, max_length: 40),
              reason <- awkward_text(),
              extension <- string([?a..?z, ?&, ?<], min_length: 1)
            ) do
        plist =
          [name: name]
          |> sample_app()
          |> MacOS.info_plist(
            usage_descriptions: %{"NSCameraUsageDescription" => reason},
            document_types: [%{name: name, extensions: [extension]}]
          )
          |> read_plist!()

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
        plist = read_plist!(MacOS.info_plist(app))

        assert plist["CFBundleShortVersionString"] == numbers
        assert plist["CFBundleVersion"] == numbers
      end
    end

    test "refuses what macOS would misread" do
      app = sample_app()

      for options <- [
            [build_version: "1.0.0-rc.1"],
            [build_version: "1.2.3.4"],
            [build_version: "1\n"],
            [minimum_system_version: "Ventura"],
            [usage_descriptions: %{"NSCameraUsage" => "typo"}],
            [document_types: [%{name: "Nothing"}]],
            [document_types: [%{name: "Note", extentions: ["note"], extensions: ["note"]}]],
            [minimum_sytem_version: "14.0"]
          ],
          do: assert_raise(ArgumentError, fn -> MacOS.info_plist(app, options) end)

      for identifier <- ["", "notes", "com.example.my_notes", "com..notes", "com.example.x\n"] do
        assert_raise ArgumentError, ~r/bundle identifier/, fn ->
          MacOS.info_plist(sample_app(identifier: identifier))
        end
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
          paths.launcher => MacOS.launcher_script(app),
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
        paths.launcher => MacOS.launcher_script(app),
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

    test "refuses an identifier the shell would run" do
      assert_raise ArgumentError, fn ->
        MacOS.launcher_script(sample_app(identifier: "com.example.$(touch owned)"))
      end
    end
  end

  property "sh_quote/1 makes one word of any text" do
    check all(value <- awkward_text(), not String.contains?(value, "\0")) do
      assert {^value, 0} = System.cmd("/bin/sh", ["-c", "printf %s " <> MacOS.sh_quote(value)])
    end
  end

  describe "unshipped/1" do
    @native "lib/gpui_native-0.2.0/priv/native/"

    test "drops crash dumps, instrumented emulators and unused native libraries" do
      dropped = [
        "bin/erl_crash.dump",
        "erl_crash.dump",
        "erts-17.1/bin/beam.debug.smp",
        "erts-17.1/bin/beam.lcnt.emu",
        @native <> "gpui_nif.so",
        @native <> "gpui_nif_vanilla-inspect.so",
        @native <> "libgpui_nif-v0.2.0-nif-2.15-aarch64-apple-darwin--vanilla-inspect.so"
      ]

      kept = [
        "erts-17.1/bin/beam.smp",
        "erts-17.1/bin/beam.emu",
        "lib/notes-1.0/ebin/Elixir.Notes.Debug.beam",
        "lib/notes-1.0/priv/beam.debug.smp",
        "lib/notes-1.0/priv/erl_crash.dump",
        "lib/notes-1.0/priv/native/gpui_nif.so",
        "lib/notes-1.0/priv/native/x-inspect.so",
        @native <> "gpui_nif_vanilla.so"
      ]

      assert Enum.sort(MacOS.unshipped(dropped ++ kept)) == Enum.sort(dropped)
    end

    test "leaves a development build the only library it can load" do
      files = [@native <> "gpui_nif.so", @native <> "gpui_nif_vanilla-inspect.so"]
      assert MacOS.unshipped(files) == []
    end

    property "a release always keeps a native library, an emulator and every module" do
      name =
        one_of([
          constant("gpui_nif.so"),
          map(member_of(~w(vanilla gpui-component)), &"gpui_nif_#{&1}.so"),
          map(member_of(~w(vanilla desktop)), &"gpui_nif_#{&1}-inspect.so"),
          map(member_of(~w(vanilla vanilla-inspect)), &"libgpui_nif-v1-darwin--#{&1}.so")
        ])

      check all(names <- map(list_of(name, min_length: 1, max_length: 8), &Enum.uniq/1)) do
        libraries = Enum.map(names, &(@native <> &1))
        others = ["erts-17.1/bin/beam.smp", "lib/a-1/ebin/Elixir.A.Debug.beam"]
        left = (libraries ++ others) -- MacOS.unshipped(libraries ++ others)

        assert others -- left == []
        assert Enum.any?(libraries, &(&1 in left))
      end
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
    setup %{tmp_dir: dir} do
      write_tree!(dir, %{
        "icons/icon.icns" => "icns",
        "release/bin/sample_notes" => "#!/bin/sh\n",
        "release/releases/COOKIE" => "secret",
        "release/erts-17.1/bin/beam.smp" =>
          universal([thin(:executable, :x86_64), thin(:executable, :arm64)]),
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
               {"Contents/Resources/icon.icns", 0o644},
               {"Contents/Resources/release/bin/sample_notes", 0o755},
               {"Contents/Resources/release/erts-17.1/bin/beam.smp", 0o644},
               {"Contents/Resources/release/lib/notes-1.0/priv/lib.1.dylib", 0o644},
               {"Contents/Resources/release/lib/notes-1.0/priv/lib.dylib", "lib.1.dylib"},
               {"Contents/Resources/release/releases/COOKIE", 0o644}
             ]

      plist = bundle |> Path.join("Contents/Info.plist") |> File.read!() |> read_plist!()
      assert plist["LSArchitecturePriority"] == ["arm64", "x86_64"]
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

      for {app, output_dir} <- [
            {%{app | release_dir: inner}, out},
            {%{app | release_dir: Path.join(app.icons_dir, "shipped")}, out},
            {%{app | icons_dir: Path.join(bundle, "Contents/Resources")}, out},
            {app, Path.join(app.release_dir, "dist")}
          ] do
        assert {:error, {:overlapping_folders, _inner, _outer}} = MacOS.package(app, output_dir)
      end

      assert File.exists?(Path.join(inner, "bin/sample_notes"))
    end

    test "names a missing release, icon and broken link", %{app: app, out: out} do
      assert MacOS.package(%{app | otp_app: "other"}, out) ==
               {:error, {:missing_file, Path.join(app.release_dir, "bin/other")}}

      File.ln_s!("/nowhere", Path.join(app.release_dir, "lib/link"))
      assert {:error, {:broken_links, [link]}} = MacOS.package(app, out)
      assert Path.basename(link) == "link"

      icon = Path.join(app.icons_dir, "icon.icns")
      File.rm!(icon)
      assert MacOS.package(app, out) == {:error, {:missing_file, icon}}
    end

    test "raises for a bad option before touching anything", %{app: app, out: out} do
      assert_raise ArgumentError, fn -> MacOS.package(app, out, build_version: "rc1") end
      refute File.exists?(out)
    end
  end

  describe "signing_order/3" do
    defp bundle_contents do
      folder =
        member_of(["Contents", "lib", "erts-17.1", "bin", "Help.app", "F.framework", "x.bundle"])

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
            step.kind == :executable and String.ends_with?(step.path, "/erts-17.1/bin/beam.smp")

          assert step.entitlements? == (emulator? or step.path == "/out/N.app")
        end
      end
    end

    test "signs libraries before the programs beside them" do
      code = [{"/out/N.app/a", :executable}, {"/out/N.app/b.so", :bundle}]

      assert ["b.so", "a", "N.app"] =
               for(step <- MacOS.signing_order("/out/N.app", code), do: Path.basename(step.path))
    end

    test "gives an emulator of another flavour the entitlements too" do
      emulator = "/out/N.app/Contents/Resources/release/erts-17.1/bin/beam.emu"

      assert [%{entitlements?: true}, _app] =
               MacOS.signing_order("/out/N.app", [{emulator, :executable}])
    end
  end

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

  # An XML parser reads every line ending as a line feed.
  defp representable(text) do
    text = text |> String.replace_invalid("") |> String.replace(["\r\n", "\r"], "\n")

    for <<char::utf8 <- text>>,
        char in [?\t, ?\n] or
          (char >= 0x20 and char not in 0xD800..0xDFFF and char not in [0xFFFE, 0xFFFF]),
        into: "",
        do: <<char::utf8>>
  end
end

defmodule HobDev.Release.MacOSToolsTest do
  # These replace PATH, so that Apple's tools are scripts that write down how they were called.
  use ExUnit.Case, async: false

  import HobDev.Release.TestSupport

  alias HobDev.Release.MacOS

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    tools = %{
      "codesign" => ~S"""
      case "$*" in *"$REFUSE"*) echo "refused: $REFUSE"; exit 1;; esac
      case "$*" in *--entitlements*) grep -c "<true/>" "$(echo "$*" | sed 's/.*--entitlements \([^ ]*\).*/\1/')" >> "$LOG.entitlements";; esac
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
        (release <> "erts-17.1/bin/beam.smp") => thin(:executable),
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
             release <> "erts-17.1/bin/beam.smp",
             release <> "erts-17.1/bin/erlexec",
             bundle
           ]

    calls = Enum.filter(calls(context.log), &(hd(&1) == "codesign"))
    {signing, [verifying]} = Enum.split(calls, -1)
    assert Enum.map(signing, &List.last/1) == signed
    assert verifying == ["codesign", "--verify", "--deep", "--strict", bundle]

    common = ["codesign", "--force", "--sign", identity, "--timestamp"]

    assert Enum.at(signing, 1) ==
             common ++ ["--identifier", "com.example.sample-notes.a.node", Enum.at(signed, 1)]

    assert Enum.at(signing, 2) == common ++ ["--options", "runtime", Enum.at(signed, 2)]

    with_entitlements = for call <- signing, "--entitlements" in call, do: List.last(call)
    assert with_entitlements == [release <> "erts-17.1/bin/beam.smp", bundle]
    assert File.read!(context.log <> ".entitlements") == "3\n3\n"
  end

  test "sign/4 asks for no timestamp with an ad-hoc signature", context do
    assert {:ok, _signed} = MacOS.sign(context.app, context.bundle, "-")
    refute Enum.any?(calls(context.log), &("--timestamp" in &1))
  end

  test "sign/4 stops at the first refusal, also of the finished app", context do
    System.put_env("REFUSE", "a.node")

    assert MacOS.sign(context.app, context.bundle, "-") ==
             {:error, {:command_failed, "codesign", 1, "refused: a.node\n"}}

    assert ["codesign" | _args] = last = List.last(calls(context.log))
    assert List.last(last) =~ "a.node"

    System.put_env("REFUSE", "--verify")

    assert {:error, {:command_failed, "codesign", 1, _output}} =
             MacOS.sign(context.app, context.bundle, "-")
  end

  test "sign/4 refuses a release built for another system", context do
    File.write!(context.release <> "erts-17.1/bin/beam.smp", "\x7FELF" <> <<0::256>>)

    assert MacOS.sign(context.app, context.bundle, "-") ==
             {:error, {:no_emulator, context.bundle}}
  end

  test "create_dmg/4 puts the app beside a link to Applications and signs the image", context do
    dmg = Path.join(Path.dirname(context.bundle), "Notes.dmg")
    assert MacOS.create_dmg(context.app, context.bundle, dmg, "Me") == {:ok, dmg}
    assert File.read!(dmg) == "Applications\nN.app\n"

    assert [_ditto, ["hdiutil" | hdiutil], signing, verifying] = calls(context.log)
    assert ["create", "-volname", "Sample Notes", "-srcfolder", staging | _rest] = hdiutil
    refute File.exists?(staging)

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

      assert {:error, {:not_accepted, %{"id" => "1-2", "status" => "Invalid"}}} =
               MacOS.notarize("N.dmg", login)

      System.put_env("ANSWER", "Processing complete")

      assert MacOS.notarize("N.dmg", login) ==
               {:error, {:unreadable_answer, "Processing complete"}}
    end

    test "logs in with a stored profile or an API key" do
      assert MacOS.notary_command("N.dmg", {:keychain_profile, "p"}) ==
               {"xcrun",
                ~w(notarytool submit N.dmg --keychain-profile p --wait --output-format json)}

      key = %{key_path: "k.p8", key_id: "ID"}
      {"xcrun", team} = MacOS.notary_command("N.dmg", {:api_key, Map.put(key, :issuer, "I")})
      {"xcrun", individual} = MacOS.notary_command("N.dmg", {:api_key, key})

      assert Enum.slice(team, 3, 6) == ~w(--key k.p8 --key-id ID --issuer I)
      assert Enum.slice(individual, 3, 5) == ~w(--key k.p8 --key-id ID --wait)
    end

    test "an error says nothing about the login", %{tmp_dir: dir} do
      write_tree!(dir, %{"failing/xcrun" => "#!/bin/sh\nexit 69\n"})
      System.put_env("PATH", Path.join(dir, "failing"))
      login = {:api_key, %{key_path: "/secret/key.p8", key_id: "KEYID", issuer: "ISSUER"}}

      assert MacOS.notarize("N.dmg", login) == {:error, {:command_failed, "xcrun", 69, ""}}
    end
  end

  test "staple/1 checks that the ticket is there", %{log: log} do
    assert MacOS.staple("N.app") == :ok
    assert calls(log) == [~w(xcrun stapler staple N.app), ~w(xcrun stapler validate N.app)]
  end

  test "every step names the tool it lacks and how to get it", context do
    System.put_env("PATH", Path.dirname(context.bundle))
    %{app: app, bundle: bundle} = context

    assert MacOS.sign(app, bundle, "-") ==
             {:error, {:missing_tool, "codesign", "It comes with macOS."}}

    assert {:error, {:missing_tool, "ditto", _hint}} = MacOS.create_zip(bundle, "N.zip")
    assert {:error, {:missing_tool, "ditto", _hint}} = MacOS.create_dmg(app, bundle, "N.dmg", "-")

    for result <- [MacOS.staple(bundle), MacOS.notarize("N.zip", {:keychain_profile, "p"})] do
      assert {:error, {:missing_tool, "xcrun", hint}} = result
      assert hint =~ "xcode-select --install"
    end
  end
end
