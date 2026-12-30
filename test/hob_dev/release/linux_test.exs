defmodule HobDev.Release.LinuxTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Release.Linux
  alias HobDev.ReleaseGenerators

  describe "validation and naming" do
    test "accepts a valid App struct" do
      assert :ok = Linux.validate_app(ReleaseGenerators.sample_app())
    end

    test "rejects path traversal and non-reverse-DNS identifiers" do
      assert {:error, {:invalid_app, :identifier, _msg}} =
               Linux.validate_app(ReleaseGenerators.sample_app(identifier: "../evil"))

      assert {:error, {:invalid_app, :identifier, _msg}} =
               Linux.validate_app(ReleaseGenerators.sample_app(identifier: "singlelabel"))
    end

    test "rejects invalid otp_app, version, and homepage" do
      assert {:error, {:invalid_app, :otp_app, _msg}} =
               Linux.validate_app(ReleaseGenerators.sample_app(otp_app: "My-App"))

      assert {:error, {:invalid_app, :version, _msg}} =
               Linux.validate_app(ReleaseGenerators.sample_app(version: "1.2.3 bad"))

      assert {:error, {:invalid_app, :homepage, _msg}} =
               Linux.validate_app(ReleaseGenerators.sample_app(homepage: "javascript:alert(1)"))
    end

    property "valid generated otp_app names produce valid Debian package names without underscores" do
      check all(otp_app <- ReleaseGenerators.otp_app_name()) do
        assert {:ok, pkg} = Linux.deb_package_name(otp_app)
        refute String.contains?(pkg, "_")
        assert pkg =~ ~r/^[a-z0-9][a-z0-9+.-]+$/
      end
    end

    property "deb_filename and tarball_stem never contain path separators" do
      check all(
              otp_app <- ReleaseGenerators.otp_app_name(),
              version <- ReleaseGenerators.version(),
              arch <- StreamData.member_of(["amd64", "arm64", "x86_64", "aarch64"])
            ) do
        app = ReleaseGenerators.sample_app(otp_app: otp_app, version: version)
        assert {:ok, deb} = Linux.deb_filename(app, arch)
        refute String.contains?(deb, "/")
        assert String.ends_with?(deb, ".deb")

        stem = Linux.tarball_stem(app, arch)
        refute String.contains?(stem, "/")
        assert String.contains?(stem, "-linux-")
      end
    end

    test "maps common architectures for tarballs" do
      assert Linux.tar_arch("amd64") == "x64"
      assert Linux.tar_arch("x86_64") == "x64"
      assert Linux.tar_arch("aarch64") == "arm64"
      assert Linux.tar_arch("riscv64") == "riscv64"
    end
  end

  describe "escaping and quoting" do
    test "escapes desktop entry strings including leading spaces and control chars" do
      assert Linux.escape_desktop_string(" leading\\line\nnext\tend\r") ==
               "\\sleading\\\\line\\nnext\\tend\\r"
    end

    test "quotes Exec args with spaces, reserved chars, and percent signs" do
      assert Linux.quote_exec_arg("my_notes") == "my_notes"
      assert Linux.quote_exec_arg("/opt/100%/bin/app") == "/opt/100%%/bin/app"

      assert Linux.quote_exec_arg("/home/a b/$c\"d`e\\f/app") ==
               ~S("/home/a b/\\$c\\"d\\`e\\\\f/app")
    end

    property "escape_desktop_string never leaves raw newlines, carriage returns or tabs" do
      check all(input <- ReleaseGenerators.desktop_text()) do
        escaped = Linux.escape_desktop_string(input)
        refute String.contains?(escaped, "\n")
        refute String.contains?(escaped, "\r")
        refute String.contains?(escaped, "\t")
        refute String.starts_with?(escaped, " ")
      end
    end

    property "quote_exec_arg escapes every lone percent and wraps reserved chars" do
      check all(input <- ReleaseGenerators.desktop_text()) do
        quoted = Linux.quote_exec_arg(input)
        refute quoted =~ ~r/(?<!%)(?:%%)*%(?!%)/

        if String.contains?(input, " ") or input == "" do
          assert String.starts_with?(quoted, "\"") and String.ends_with?(quoted, "\"")
        end
      end
    end

    property "escape_xml leaves no unescaped angle brackets, quotes, or bare ampersands" do
      check all(input <- ReleaseGenerators.desktop_text()) do
        escaped = Linux.escape_xml(input)
        refute String.contains?(escaped, "<")
        refute String.contains?(escaped, ">")
        refute String.contains?(escaped, "\"")
        refute String.contains?(escaped, "'")
        refute escaped =~ ~r/&(?!amp;|lt;|gt;|quot;|apos;)/
      end
    end

    property "shell_quote wraps in single quotes and round-trips through POSIX sh" do
      check all(
              input <-
                StreamData.string(
                  [?a..?z, ?0..?9, ?\s, ?', ?", ?$, ?`, ?|, ?&, ?\\, ?%, ?/],
                  max_length: 25
                )
            ) do
        quoted = Linux.shell_quote(input)
        assert String.starts_with?(quoted, "'") and String.ends_with?(quoted, "'")
        {out, 0} = System.cmd("sh", ["-c", "printf '%s' #{quoted}"])
        assert out == input
      end
    end
  end

  describe "generated files" do
    test "desktop_entry sets StartupWMClass to app.identifier and ends lists with semicolons" do
      app = ReleaseGenerators.sample_app()
      entry = Linux.desktop_entry(app, generic_name: "Notes", keywords: ["notes", "sqlite"])

      assert entry =~ "Type=Application\n"
      assert entry =~ "Name=My Notes\n"
      assert entry =~ "GenericName=Notes\n"
      assert entry =~ "Comment=Quick local notes.\n"
      assert entry =~ "Exec=my_notes\n"
      assert entry =~ "Icon=com.example.my-notes\n"
      assert entry =~ "Categories=Office;Utility;\n"
      assert entry =~ "Keywords=notes;sqlite;\n"
      assert entry =~ "StartupWMClass=com.example.my-notes\n"
    end

    test "desktop_entry defaults empty categories to Utility;" do
      app = ReleaseGenerators.sample_app(categories: [], description: "")
      entry = Linux.desktop_entry(app)

      assert entry =~ "Categories=Utility;\n"
      refute entry =~ "Comment="
    end

    test "metainfo_xml escapes content and links to the desktop entry id" do
      app =
        ReleaseGenerators.sample_app(
          name: "Tom & Jerry's <Notes>",
          description: "First & best.\n\nSecond paragraph.",
          homepage: "https://example.com/?a=1&b=2"
        )

      xml = Linux.metainfo_xml(app, date: "2026-12-30")

      assert xml =~ "<id>com.example.my-notes</id>"
      assert xml =~ "<name>Tom &amp; Jerry&apos;s &lt;Notes&gt;</name>"
      assert xml =~ "<summary>First &amp; best.</summary>"
      assert xml =~ "<p>Second paragraph.</p>"
      assert xml =~ ~s(<url type="homepage">https://example.com/?a=1&amp;b=2</url>)
      assert xml =~ ~s(<launchable type="desktop-id">com.example.my-notes.desktop</launchable>)
      assert xml =~ ~s(<release version="1.2.3" date="2026-12-30"/>)
    end

    test "control_file folds multi-line descriptions and replaces _ with - in Package" do
      app = ReleaseGenerators.sample_app(description: "Line one\n\nLine two")

      assert {:ok, control} =
               Linux.control_file(app,
                 arch: "amd64",
                 installed_size_kb: 4096,
                 depends: "libc6 (>= 2.34)"
               )

      assert control =~ "Package: my-notes\n"
      assert control =~ "Version: 1.2.3\n"
      assert control =~ "Architecture: amd64\n"
      assert control =~ "Installed-Size: 4096\n"
      assert control =~ "Depends: libc6 (>= 2.34)\n"
      assert control =~ "Recommends: mesa-vulkan-drivers\n"
      assert control =~ "Description: Line one\n Line two\n"
    end

    test "launcher_script sets private RELEASE_TMP and uses exec" do
      app = ReleaseGenerators.sample_app()
      system_launcher = Linux.launcher_script(app, :system)
      rel_launcher = Linux.launcher_script(app, :relative)

      assert system_launcher =~ ~s[RELEASE_TMP="${XDG_RUNTIME_DIR:-/tmp}/my_notes-$(id -u)"]
      assert system_launcher =~ "mkdir -p -m 700"
      assert system_launcher =~ ~s[exec "/opt/my_notes/bin/my_notes" start "$@"]

      assert rel_launcher =~ ~s[here="$(dirname "$(readlink -f "$0")")"]
      assert rel_launcher =~ ~s[exec "$here/../lib/my_notes/bin/my_notes" start "$@"]
    end

    test "install_script avoids sed and uninstall_script removes only app files" do
      app = ReleaseGenerators.sample_app()
      icons = ["share/icons/hicolor/64x64/apps/com.example.my-notes.png"]

      install = Linux.install_script(app, icons)
      uninstall = Linux.uninstall_script(app, icons)

      refute install =~ "sed -i"
      assert install =~ "uninstall.sh"
      assert install =~ ~s(rm -rf "$prefix/lib/my_notes")
      assert uninstall =~ ~s(rm -f "$prefix/bin/my_notes")
      assert uninstall =~ ~s(rm -f "$prefix/share/applications/com.example.my-notes.desktop")
      assert uninstall =~ ~s(rm -f "$prefix/share/metainfo/com.example.my-notes.metainfo.xml")

      assert uninstall =~
               ~s(rm -f "$prefix/share/icons/hicolor/64x64/apps/com.example.my-notes.png")

      refute uninstall =~ ~s(rm -rf "$prefix/share)
    end
  end

  describe "release cleaning predicates" do
    test "identifies debug emulators and redundant or inspect NIF files" do
      assert Linux.debug_emulator?("erts-15.2/bin/beam.debug.smp")
      assert Linux.debug_emulator?("erts-15.2/bin/beam.asan.smp")
      refute Linux.debug_emulator?("erts-15.2/bin/beam.smp")
      refute Linux.debug_emulator?("lib/my_app-1.0/priv/beam.debug.smp")

      entries = ["gpui_nif.so", "gpui_nif_gpui_component_host.so", "gpui_nif_inspect.so"]

      assert Linux.native_drop_reason(
               "lib/gpui_native-0.1.0/priv/native/gpui_nif_inspect.so",
               entries
             ) == :inspect

      assert Linux.native_drop_reason("lib/gpui_native-0.1.0/priv/native/gpui_nif.so", entries) ==
               :duplicate_nif

      assert Linux.native_drop_reason(
               "lib/gpui_native-0.1.0/priv/native/gpui_nif_gpui_component_host.so",
               entries
             ) == nil

      assert Linux.native_drop_reason(
               "lib/gpui_native-0.1.0/priv/native/gpui_nif.so",
               ["gpui_nif.so"]
             ) == nil
    end
  end

  describe "shlibdeps and glibc parsing" do
    test "parses shlibs:Depends from dpkg-shlibdeps output" do
      assert {:ok, "libc6 (>= 2.34), libstdc++6 (>= 11)"} =
               Linux.parse_shlibdeps(
                 "dpkg-shlibdeps: warning: blah\nshlibs:Depends=libc6 (>= 2.34), libstdc++6 (>= 11)\n"
               )

      assert {:error, :no_shlibdeps} = Linux.parse_shlibdeps("shlibs:Depends=\n")
      assert {:error, :no_shlibdeps} = Linux.parse_shlibdeps("nothing here")
    end

    test "parses only Version needs section and sorts glibc versions numerically" do
      output = """
      Version definition section '.gnu.version_d' contains 1 entry:
        Name: GLIBC_9.99

      Version needs section '.gnu.version_r' contains 1 entry:
       Addr: 0x00000b00  Offset: 0x000b00  Link: 7 (.dynstr)
        0x0010:   Name: GLIBC_2.3  Flags: none  Version: 6
        0x0020:   Name: GLIBC_2.35  Flags: none  Version: 5
        0x0030:   Name: GLIBC_2.4  Flags: none  Version: 4
        0x0040:   Name: GLIBC_2.2.5  Flags: none  Version: 2
      """

      versions = Linux.parse_glibc_versions(output)
      assert versions == ["2.2.5", "2.3", "2.4", "2.35"]
      assert Linux.max_glibc_version(versions) == "2.35"
    end

    property "compare_glibc_versions is antisymmetric and max_glibc_version dominates all entries" do
      check all(
              versions <-
                StreamData.list_of(ReleaseGenerators.glibc_version(),
                  min_length: 1,
                  max_length: 10
                )
            ) do
        highest = Linux.max_glibc_version(versions)

        assert Enum.all?(versions, fn version ->
                 Linux.compare_glibc_versions(highest, version) in [:eq, :gt]
               end)

        first = hd(versions)
        assert Linux.compare_glibc_versions(first, first) == :eq
      end
    end

    test "check_glibc_limit returns offending files sorted highest first" do
      files = [
        {"erts-15/bin/beam.smp", "2.35"},
        {"lib/app/priv/helper.so", "2.39"},
        {"lib/app/priv/old.so", "2.17"}
      ]

      assert :ok = Linux.check_glibc_limit(files, "2.39")
      assert :ok = Linux.check_glibc_limit(files, nil)

      assert {:error, {:glibc_too_new, "2.39", "2.35", [{"lib/app/priv/helper.so", "2.39"}]}} =
               Linux.check_glibc_limit(files, "2.35")
    end
  end

  describe "commands and missing tools" do
    test "builds expected command lines for external tools" do
      assert Linux.dpkg_deb_command("/s/deb", "/o/a.deb") ==
               {"dpkg-deb", ["--root-owner-group", "--build", "/s/deb", "/o/a.deb"]}

      assert Linux.dpkg_shlibdeps_command(["/l1", "/l2"], ["/e1"]) ==
               {"dpkg-shlibdeps", ["-O", "--ignore-missing-info", "-l/l1", "-l/l2", "/e1"]}

      assert Linux.readelf_command("/e1") == {"readelf", ["--version-info", "/e1"]}
      assert Linux.strip_command("/e1") == {"strip", ["--strip-unneeded", "/e1"]}

      assert Linux.desktop_validate_command("/a.desktop") ==
               {"desktop-file-validate", ["/a.desktop"]}

      assert Linux.metainfo_validate_command("/a.xml") ==
               {"appstreamcli", ["validate", "--no-net", "/a.xml"]}

      assert Linux.lintian_command("/a.deb") == {"lintian", ["--no-tag-display-limit", "/a.deb"]}

      assert Linux.tar_command("/p", "stem", "/o/stem.tar.gz") ==
               {"tar", ["--owner=0", "--group=0", "-C", "/p", "-czf", "/o/stem.tar.gz", "stem"]}
    end

    test "package/2 reports missing required tools with apt install instructions" do
      app = ReleaseGenerators.sample_app()

      assert {:error, {:missing_tool, "dpkg-deb", msg}} =
               Linux.package(app, formats: [:deb], find_tool: fn _ -> nil end)

      assert msg =~ "dpkg-deb"
      assert msg =~ "sudo apt install dpkg"

      assert {:error, {:missing_tool, "tar", tar_msg}} =
               Linux.package(app, formats: [:tarball], find_tool: fn _ -> nil end)

      assert tar_msg =~ "tar"
      assert tar_msg =~ "sudo apt install tar"
    end
  end
end
