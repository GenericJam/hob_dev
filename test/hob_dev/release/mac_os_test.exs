defmodule HobDev.Release.MacOSTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Release.MacOS
  alias HobDev.Release.TestSupport

  describe "safe_bundle_stem/1" do
    test "replaces path separators and falls back when empty" do
      assert MacOS.safe_bundle_stem("My/App: v1") == "My-App- v1"
      assert MacOS.safe_bundle_stem("../..") == "App"
      assert MacOS.safe_bundle_stem(". - .") == "App"
      assert MacOS.safe_bundle_stem("   ") == "App"
    end

    property "never contains separators or control bytes and stays inside output_dir" do
      check all(name <- StreamData.string(:printable, max_length: 80)) do
        stem = MacOS.safe_bundle_stem(name)
        refute stem == ""
        refute stem in [".", ".."]
        refute String.contains?(stem, ["/", ":", "\0"])
        assert Path.dirname(Path.join("/out", stem <> ".app")) == "/out"
      end
    end
  end

  describe "xml_escape/1 and info_plist/2" do
    test "renders required keys, icon, minimum OS, usage descriptions and document types" do
      app = TestSupport.sample_app(name: "Notes & Docs <1>")

      plist =
        MacOS.info_plist(app,
          minimum_system_version: "14.0",
          build_version: "42",
          category: "public.app-category.productivity",
          copyright: "Copyright 2026 Example Co",
          usage_descriptions: [
            {:camera, "Scan pages with the camera."},
            {"NSLocalNetworkUsageDescription", "Find devices nearby."}
          ],
          document_types: [
            %{
              name: "Plain Text",
              role: "Editor",
              content_types: ["public.plain-text"],
              extensions: ["txt"],
              handler_rank: "Alternate"
            }
          ]
        )

      assert TestSupport.valid_xml?(plist)
      assert plist =~ "<key>CFBundleName</key>\n  <string>Notes &amp; Docs &lt;1&gt;</string>"
      assert plist =~ "<key>CFBundleIconFile</key>\n  <string>icon</string>"
      assert plist =~ "<key>CFBundleVersion</key>\n  <string>42</string>"
      assert plist =~ "<key>LSMinimumSystemVersion</key>\n  <string>14.0</string>"
      assert plist =~ "<key>NSCameraUsageDescription</key>"
      assert plist =~ "<key>NSLocalNetworkUsageDescription</key>"
      assert plist =~ "<key>CFBundleDocumentTypes</key>"
    end

    property "info_plist produces valid XML for any printable app metadata" do
      check all(
              name <- StreamData.string(:printable, min_length: 1, max_length: 40),
              version <- StreamData.string(:printable, min_length: 1, max_length: 16),
              identifier <- StreamData.string(:printable, min_length: 1, max_length: 40),
              usage_text <- StreamData.string(:printable, max_length: 40)
            ) do
        app = TestSupport.sample_app(name: name, version: version, identifier: identifier)
        plist = MacOS.info_plist(app, usage_descriptions: [camera: usage_text])
        assert TestSupport.valid_xml?(plist)
      end
    end

    property "xml_escape handles arbitrary binaries including invalid UTF-8 and control bytes" do
      check all(bytes <- StreamData.binary(max_length: 64)) do
        escaped = MacOS.xml_escape(bytes)
        assert TestSupport.valid_xml?("<root>#{escaped}</root>")
      end
    end
  end

  describe "sh_quote/1 and launcher_script/1" do
    test "launcher sets writable temp and crash dump paths and disables distribution" do
      app = TestSupport.sample_app(otp_app: "my_app", identifier: "com.example.my-app")
      script = MacOS.launcher_script(app)

      assert script =~ "export RELEASE_DISTRIBUTION=none"
      assert script =~ ~s(export RELEASE_TMP="${TMPDIR:-/tmp}/com.example.my-app")
      assert script =~ ~s(export ERL_CRASH_DUMP="$RELEASE_TMP/erl_crash.dump")
      assert script =~ ~s(exec "$here/../Resources/release/bin/"'my_app' start "$@")
    end

    property "sh_quote round-trips arbitrary printable strings through /bin/sh" do
      check all(
              value <-
                StreamData.string(:printable, max_length: 60)
                |> StreamData.filter(&(not String.contains?(&1, "\0")))
            ) do
        quoted = MacOS.sh_quote(value)
        {output, 0} = System.cmd("/bin/sh", ["-c", "printf '%s' " <> quoted])
        assert output == value
      end
    end
  end

  describe "entitlements" do
    test "includes the three BEAM Hardened Runtime entitlements with explanations" do
      keys = Enum.map(MacOS.beam_entitlements(), &elem(&1, 0))
      assert "com.apple.security.cs.allow-jit" in keys
      assert "com.apple.security.cs.allow-unsigned-executable-memory" in keys
      assert "com.apple.security.cs.disable-library-validation" in keys

      plist =
        MacOS.entitlements_plist(allow_dyld_environment_variables: true, extra: %{foo: true})

      assert TestSupport.valid_xml?(plist)
      assert plist =~ "<key>com.apple.security.cs.allow-dyld-environment-variables</key>"
      assert plist =~ "<key>foo</key>"
    end
  end

  describe "signing_order/3" do
    test "signs libraries before executables, beam.smp with entitlements, and .app last" do
      bundle = "/tmp/App.app"
      nif = "/tmp/App.app/Contents/Resources/release/lib/gpui_native-1.0/priv/native/nif.so"
      dylib = "/tmp/App.app/Contents/Resources/release/lib/crypto/priv/lib/libssl.dylib"
      beam = "/tmp/App.app/Contents/Resources/release/erts-17.1.1/bin/beam.smp"
      erlexec = "/tmp/App.app/Contents/Resources/release/erts-17.1.1/bin/erlexec"
      nested = "/tmp/App.app/Contents/Frameworks/Helper.framework"
      nested_dylib = "/tmp/App.app/Contents/Frameworks/Helper.framework/Versions/A/Helper"

      entries = [
        {beam,
         %{format: :mach_o, bits: 64, endian: :little, file_type: :executable, arches: [:arm64]}},
        {erlexec,
         %{format: :mach_o, bits: 64, endian: :little, file_type: :executable, arches: [:arm64]}},
        {dylib,
         %{format: :mach_o, bits: 64, endian: :little, file_type: :dylib, arches: [:arm64]}},
        {nested_dylib,
         %{format: :mach_o, bits: 64, endian: :little, file_type: :dylib, arches: [:arm64]}},
        {nif, %{format: :mach_o, bits: 64, endian: :little, file_type: :bundle, arches: [:arm64]}}
      ]

      steps = MacOS.signing_order(bundle, entries, [nested])
      paths = Enum.map(steps, & &1.path)

      assert List.last(paths) == bundle
      assert Enum.find_index(paths, &(&1 == nif)) < Enum.find_index(paths, &(&1 == beam))
      assert Enum.find_index(paths, &(&1 == dylib)) < Enum.find_index(paths, &(&1 == beam))

      assert Enum.find_index(paths, &(&1 == nested_dylib)) <
               Enum.find_index(paths, &(&1 == nested))

      assert Enum.find_index(paths, &(&1 == nested)) < Enum.find_index(paths, &(&1 == bundle))

      by_path = Map.new(steps, &{&1.path, &1.entitlements})
      assert by_path[beam]
      assert by_path[bundle]
      refute by_path[nif]
      refute by_path[erlexec]
    end

    test "deduplicates conflicting duplicate paths deterministically" do
      bundle = "/tmp/App.app"
      path = "/tmp/App.app/lib/nif.so"

      dylib_entry =
        {path, %{format: :mach_o, bits: 64, endian: :little, file_type: :dylib, arches: [:arm64]}}

      exec_entry =
        {path,
         %{format: :mach_o, bits: 64, endian: :little, file_type: :executable, arches: [:arm64]}}

      assert MacOS.signing_order(bundle, [dylib_entry, exec_entry]) ==
               MacOS.signing_order(bundle, [exec_entry, dylib_entry])
    end

    property "signing_order is independent of input order and keeps outer .app last" do
      check all(entries <- StreamData.list_of(TestSupport.mach_o_entry_gen(), max_length: 12)) do
        bundle = "/tmp/App.app"
        forward = MacOS.signing_order(bundle, entries)
        reversed = MacOS.signing_order(bundle, Enum.reverse(entries))

        assert forward == reversed
        assert List.last(forward).path == bundle
      end
    end
  end

  describe "command builders" do
    test "codesign omits --timestamp for ad-hoc signing and never defaults to --deep" do
      {"codesign", adhoc_args} = MacOS.codesign_command("/tmp/App.app", "-")

      {"codesign", dev_args} =
        MacOS.codesign_command("/tmp/App.app", "Developer ID Application: Test",
          entitlements: "/tmp/ent.plist"
        )

      refute "--timestamp" in adhoc_args
      refute "--deep" in adhoc_args
      assert "--timestamp" in dev_args
      assert "--entitlements" in dev_args
    end

    test "notarytool, stapler, hdiutil and ditto commands" do
      assert {"xcrun",
              [
                "notarytool",
                "submit",
                "/tmp/App.dmg",
                "--keychain-profile",
                "ac-profile",
                "--wait"
              ]} =
               MacOS.notary_submit_command("/tmp/App.dmg", {:keychain_profile, "ac-profile"})

      assert {:ok, {"xcrun", ["stapler", "staple", "/tmp/App.dmg"]}} =
               MacOS.stapler_command("/tmp/App.dmg")

      assert {:error, {:cannot_staple, :zip, _message}} = MacOS.stapler_command("/tmp/App.zip")

      assert {"hdiutil",
              [
                "create",
                "-volname",
                "Sample Notes",
                "-srcfolder",
                "/tmp/stage",
                "-ov",
                "-format",
                "UDZO",
                "/tmp/App.dmg"
              ]} =
               MacOS.dmg_command("/tmp/stage", "/tmp/App.dmg", volume_name: "Sample Notes")

      assert {"ditto",
              ["-c", "-k", "--sequesterRsrc", "--keepParent", "/tmp/App.app", "/tmp/App.zip"]} =
               MacOS.zip_command("/tmp/App.app", "/tmp/App.zip")
    end
  end

  describe "package/3 and thin runners" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "hob_macos_pkg_#{System.unique_integer([:positive])}")

      release_dir = Path.join(dir, "release")
      icons_dir = Path.join(dir, "icons")
      out_dir = Path.join(dir, "dist")

      File.mkdir_p!(Path.join(release_dir, "bin"))
      File.mkdir_p!(Path.join(release_dir, "releases/1.2.3"))
      File.mkdir_p!(Path.join(release_dir, "erts-17.1.1/bin"))
      File.mkdir_p!(Path.join(release_dir, "lib/gpui_native-0.1.0/priv/native"))
      File.mkdir_p!(icons_dir)

      File.write!(Path.join(release_dir, "bin/sample_notes"), "#!/bin/sh\necho ok\n")
      File.chmod!(Path.join(release_dir, "bin/sample_notes"), 0o755)

      File.write!(
        Path.join(release_dir, "releases/1.2.3/env.sh"),
        "export RELEASE_DISTRIBUTION=none\n"
      )

      File.write!(Path.join(release_dir, "erl_crash.dump"), "old crash")

      File.write!(
        Path.join(release_dir, "erts-17.1.1/bin/beam.smp"),
        TestSupport.thin_header(64, :little, :arm64, :executable)
      )

      File.write!(Path.join(release_dir, "erts-17.1.1/bin/beam.debug.smp"), "debug")
      File.write!(Path.join(release_dir, "erts-17.1.1/bin/Elixir.Demo.Debug.beam"), "keep")

      native = Path.join(release_dir, "lib/gpui_native-0.1.0/priv/native")
      File.write!(Path.join(native, "gpui_nif.so"), "duplicate")
      File.write!(Path.join(native, "gpui_nif_vanilla-inspect.so"), "inspect")

      File.write!(
        Path.join(native, "gpui_nif_vanilla.so"),
        TestSupport.thin_header(64, :little, :arm64, :bundle)
      )

      File.ln_s!("gpui_nif_vanilla.so", Path.join(native, "current_nif.so"))

      File.write!(Path.join(icons_dir, "icon.icns"), "icns")

      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir, release_dir: release_dir, icons_dir: icons_dir, out_dir: out_dir}
    end

    test "assembles .app bundle, strips non-shippable files and preserves symlinks", ctx do
      app = TestSupport.sample_app(release_dir: ctx.release_dir, icons_dir: ctx.icons_dir)
      assert {:ok, bundle} = MacOS.package(app, ctx.out_dir)

      paths = MacOS.layout(app, ctx.out_dir)
      assert bundle == paths.bundle
      assert File.regular?(paths.info_plist)
      assert File.regular?(paths.icon)
      assert {:ok, %{mode: mode}} = File.stat(paths.launcher)
      assert Bitwise.band(mode, 0o111) != 0

      rel = paths.release
      refute File.exists?(Path.join(rel, "erl_crash.dump"))
      refute File.exists?(Path.join(rel, "erts-17.1.1/bin/beam.debug.smp"))
      assert File.exists?(Path.join(rel, "erts-17.1.1/bin/Elixir.Demo.Debug.beam"))

      native = Path.join(rel, "lib/gpui_native-0.1.0/priv/native")
      refute File.exists?(Path.join(native, "gpui_nif.so"))
      refute File.exists?(Path.join(native, "gpui_nif_vanilla-inspect.so"))
      assert File.exists?(Path.join(native, "gpui_nif_vanilla.so"))
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(Path.join(native, "current_nif.so"))
    end

    test "refuses to package when RELEASE_DISTRIBUTION=none is missing", ctx do
      File.write!(Path.join(ctx.release_dir, "releases/1.2.3/env.sh"), "# empty\n")
      app = TestSupport.sample_app(release_dir: ctx.release_dir, icons_dir: ctx.icons_dir)

      assert {:error, {:distribution_enabled, _message}} = MacOS.package(app, ctx.out_dir)
    end

    test "sign/3 reports missing codesign clearly and signs discovered Mach-O files in order",
         ctx do
      app = TestSupport.sample_app(release_dir: ctx.release_dir, icons_dir: ctx.icons_dir)
      {:ok, bundle} = MacOS.package(app, ctx.out_dir)

      assert {:error, {:missing_tool, "codesign", hint}} =
               MacOS.sign(bundle, "-", finder: fn _ -> nil end)

      assert hint =~ "xcode-select"

      parent = self()

      runner = fn program, args ->
        send(parent, {:cmd, program, args})
        {"", 0}
      end

      assert {:ok, signed} =
               MacOS.sign(bundle, "-", finder: fn _ -> "/usr/bin/codesign" end, runner: runner)

      assert List.last(signed) == Path.expand(bundle)
      refute Enum.any?(signed, &String.ends_with?(&1, "current_nif.so"))

      assert_received {:cmd, "codesign", nif_args}
      assert Enum.any?(nif_args, &String.ends_with?(&1, "gpui_nif_vanilla.so"))
      refute "--entitlements" in nif_args

      assert_received {:cmd, "codesign", beam_args}
      assert Enum.any?(beam_args, &String.ends_with?(&1, "beam.smp"))
      assert "--entitlements" in beam_args
    end

    test "notarize, staple, create_dmg and create_zip report missing macOS tools", ctx do
      missing = fn _ -> nil end

      assert {:error, {:missing_tool, "xcrun", xcrun_hint}} =
               MacOS.notarize("/tmp/App.dmg", {:keychain_profile, "p"}, finder: missing)

      assert xcrun_hint =~ "xcode-select"

      assert {:error, {:missing_tool, "xcrun", _}} =
               MacOS.staple("/tmp/App.dmg", finder: missing)

      assert {:error, {:missing_tool, "hdiutil", hdiutil_hint}} =
               MacOS.create_dmg(ctx.dir, "/tmp/App.dmg", finder: missing)

      assert hdiutil_hint =~ "macOS"

      assert {:error, {:missing_tool, "ditto", ditto_hint}} =
               MacOS.create_zip(ctx.dir, "/tmp/App.zip", finder: missing)

      assert ditto_hint =~ "zip -r"
    end
  end
end
