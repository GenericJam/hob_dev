defmodule HobDev.ReleaseTest do
  # The macOS and Windows packagers run here with stand-ins for those systems' tools, which are
  # looked for in PATH: not async. Neither has run on its own system in these tests.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import HobDev.Release.StandIns
  import HobDev.Release.TestSupport, only: [sample_app: 1, write_tree!: 2]

  alias HobDev.Release
  alias HobDev.Release.Notices

  @moduletag :tmp_dir
  @certificate "Developer ID Application: Example (TEAM)"

  test "system/1 knows the three systems, and names any other" do
    assert Release.system({:unix, :linux}) == {:ok, :linux}
    assert Release.system({:unix, :darwin}) == {:ok, :macos}
    assert Release.system({:win32, :nt}) == {:ok, :windows}
    assert {:error, sentence} = Release.system({:unix, :freebsd})
    assert sentence =~ "not for freebsd"
  end

  # Stands in for mix release, with a release that the packager takes.
  defp copy(app) do
    fn release_dir ->
      File.cp_r!(app.release_dir, release_dir)
      :ok
    end
  end

  # What the licence notices of `app` lack.
  defp lacking(app) do
    {:ok, %{warnings: [_ | _] = warnings}} = Notices.collect(app.release_dir)
    warnings
  end

  defp assert_described(file, name, dist) do
    assert file.path == Path.join(dist, name)
    bytes = File.read!(file.path)
    assert file.size == byte_size(bytes)
    assert file.sha256 == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  end

  describe "for Linux" do
    test "all tools that are missing are named at once, and what won't be checked" do
      path = System.fetch_env!("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)
      System.put_env("PATH", "/nowhere")

      assert [sentence] = Release.machine_problems(:linux, [])
      for tool <- ~w(dpkg-deb dpkg-shlibdeps readelf strip), do: assert(sentence =~ tool)
      assert sentence =~ "sudo apt install"

      app = sample_app(publisher: "Example Co")
      assert [address, appstream, entry] = Release.warnings(:linux, app, [])
      assert address =~ "has no address"
      assert appstream =~ "won't be checked: appstreamcli not found"
      assert entry =~ "sudo apt install desktop-file-utils"

      assert [_appstream, _entry] =
               Release.warnings(:linux, app, maintainer: "Me <me@example.com>")
    end
  end

  describe "for macOS" do
    @describetag skip: if(match?({:win32, _name}, :os.type()), do: "needs a Unix shell")

    setup :mac_release

    setup %{tmp_dir: tmp} do
      %{log: mac_tools!(tmp), dist: Path.join(tmp, "dist")}
    end

    defp calls(log) do
      for line <- log |> File.read!() |> String.split("\n", trim: true),
          do: String.split(line, "\x1F", trim: true)
    end

    test "signs, makes the disk image, notarizes and staples, as configured", context do
      %{app: app, dist: dist} = context
      options = [signing_identity: @certificate, notary_profile: "notary"]
      System.put_env("ANSWER", ~s({"id":"1-2","status":"Accepted"}))

      assert Release.machine_problems(:macos, options) == []
      File.rm!(context.log)
      assert {:ok, result} = Release.run(:macos, app, dist, options, copy(app))

      assert [file] = result.files
      assert_described(file, "Sample Notes.dmg", dist)
      assert File.ls!(dist) == ["Sample Notes.dmg"]
      assert result.warnings == lacking(app)
      assert [note] = result.notes
      assert note =~ "submission 1-2"

      calls = calls(context.log)
      signing = Enum.filter(calls, &(Enum.take(&1, 3) == ["codesign", "--force", "--sign"]))
      assert signing != [] and Enum.all?(signing, &(Enum.at(&1, 3) == @certificate))

      assert [["hdiutil" | _], ["codesign" | _], ["codesign" | _], submit, staple, validate] =
               Enum.take(calls, -6)

      assert ["xcrun", "notarytool", "submit", dmg, "--keychain-profile", "notary" | _] = submit
      assert staple == ["xcrun", "stapler", "staple", dmg]
      assert validate == ["xcrun", "stapler", "validate", dmg]
    end

    test "passes on the options for the app and its entitlements", context do
      options = [
        usage_descriptions: %{"NSCameraUsageDescription" => "Scans pages."},
        entitlements: %{"com.apple.security.device.camera" => true}
      ]

      File.write!(
        Path.join(context.tmp_dir, "tools/ditto"),
        ~s(#!/bin/sh\ncp "$1/Contents/Info.plist" "$LOG.plist"; cp -RP "$1" "$2"\n)
      )

      assert {:ok, _result} =
               Release.run(:macos, context.app, context.dist, options, copy(context.app))

      assert File.read!(context.log <> ".plist") =~ "Scans pages."

      assert File.read!(context.log <> ".beam.smp.plist") =~
               "<key>com.apple.security.device.camera</key>"
    end

    test "says what people see when it isn't signed, or not notarized", context do
      %{app: app, dist: dist} = context

      for {options, identity, said} <- [
            {[], "-", "isn't signed with a Developer ID"},
            {[signing_identity: "-"], "-", "isn't signed with a Developer ID"},
            {[signing_identity: @certificate], @certificate, "not notarized"}
          ] do
        assert {:ok, result} = Release.run(:macos, app, dist, options, copy(app))
        assert [warning | lacking] = result.warnings
        assert lacking == lacking(app)
        assert warning =~ said and warning =~ "Open Anyway"
        # The same sentence as before the build.
        assert Release.warnings(:macos, app, options) == [warning]
        calls = calls(context.log)
        refute Enum.any?(calls, &(hd(&1) == "xcrun"))

        assert Enum.any?(
                 calls,
                 &(Enum.take(&1, 4) == ["codesign", "--force", "--sign", identity])
               )

        File.rm!(context.log)
      end
    end

    test "what the licence notices lack is in the result, and not in the log too", context do
      %{app: app, dist: dist} = context

      log =
        capture_log(fn ->
          assert {:ok, result} = Release.run(:macos, app, dist, [], copy(app))
          assert result.warnings -- lacking(app) == Release.warnings(:macos, app, [])
        end)

      assert log == ""
    end

    test "a disk image that Apple refuses isn't presented", context do
      System.put_env("ANSWER", ~s({"id":"1-2","status":"Invalid"}))
      options = [signing_identity: @certificate, notary_profile: "notary"]

      assert {:error, sentence} =
               Release.run(:macos, context.app, context.dist, options, copy(context.app))

      assert sentence =~ "Apple didn't accept"
      assert File.ls!(context.dist) == []
    end

    test "the certificate and the login are tried before the build", context do
      options = [signing_identity: @certificate, notary_profile: "notary"]

      System.put_env("REFUSE", "notarytool history")
      assert [login] = Release.machine_problems(:macos, options)
      assert login =~ "Can't log in" and login =~ "xcrun notarytool store-credentials"

      System.put_env("REFUSE", @certificate)
      assert [certificate] = Release.machine_problems(:macos, options)
      assert certificate =~ ~s(This Mac can't sign with "#{@certificate}")
      assert certificate =~ "refused: " <> @certificate

      # On a program of its own, not Erlang's.
      tried = context.log |> calls() |> Enum.find(&(hd(&1) == "codesign")) |> List.last()
      assert String.starts_with?(tried, System.tmp_dir!())
      refute File.exists?(tried)
    end

    test "Apple notarizes nothing without a certificate, which - isn't" do
      for options <- [[], [signing_identity: "-"]] do
        assert [sentence] =
                 Release.machine_problems(:macos, [notary_profile: "notary"] ++ options)

        assert sentence =~ "needs a signing_identity"
      end
    end
  end

  describe "for Windows" do
    @describetag skip: if(match?({:win32, _name}, :os.type()), do: "needs a Unix shell")

    setup [:windows_release, :windows_tools]

    # Only rcedit's place can be given in hob.exs. The others are found.
    setup %{tmp_dir: tmp, tools: tools, sign: sign} do
      path = System.fetch_env!("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)
      System.put_env("PATH", tmp <> ":" <> path)
      {:ok, dist: Path.join(tmp, "dist"), options: [rcedit: tools.rcedit, sign: sign]}
    end

    test "gives the installer and the zip, signed, and nothing else", context do
      %{app: app, dist: dist, options: options} = context
      assert Release.machine_problems(:windows, options) == []
      assert {:ok, result} = Release.run(:windows, app, dist, options, copy(app))

      assert [installer, zip] = result.files
      assert_described(installer, "Café Notes-Setup.exe", dist)
      assert_described(zip, "Café Notes-windows-x64.zip", dist)
      assert Enum.sort(File.ls!(dist)) == ["Café Notes-Setup.exe", "Café Notes-windows-x64.zip"]
      assert File.read!(context.log) =~ "sign Café Notes-Setup.exe"
      assert [reputation | lacking] = result.warnings
      assert reputation =~ "may still warn people of the signed installer"
      assert lacking == lacking(app)
    end

    test "what the licence notices lack is in the result, and not in the log too", context do
      %{app: app, dist: dist, options: options} = context

      log =
        capture_log(fn ->
          assert {:ok, result} = Release.run(:windows, app, dist, options, copy(app))
          assert result.warnings -- lacking(app) == Release.warnings(:windows, app, options)
        end)

      assert log == ""
    end

    test "says what people see when nothing is signed", context do
      %{app: app, options: options} = context
      options = Keyword.delete(options, :sign)

      assert {:ok, %{warnings: [warning | _lacking]}} =
               Release.run(:windows, app, context.dist, options, copy(app))

      assert warning =~ "aren't signed" and warning =~ "Windows protected your PC"
      refute File.read!(context.log) =~ "sign "
    end

    test "names every tool that is missing, not only the first", context do
      System.put_env("PATH", "/nowhere")

      problems =
        Release.machine_problems(:windows,
          rcedit: "/nowhere/rcedit.exe",
          sign: ["signer", "{file}"]
        )

      for tool <-
            ["cargo not found", "no rcedit at /nowhere/rcedit.exe", "iscc not found"] ++
              ["vswhere not found", "signing command signer was not found"],
          do: assert(Enum.any?(problems, &(&1 =~ tool)), tool)

      System.put_env("PATH", context.tmp_dir)
      assert Release.machine_problems(:windows, context.options) == []
    end

    test "a tool that goes while the app is being built is named, and nothing is left", context do
      %{app: app, dist: dist, options: options} = context

      build = fn release_dir ->
        File.rm!(options[:rcedit])
        copy(app).(release_dir)
      end

      assert {:error, sentence} = Release.run(:windows, app, dist, options, build)
      assert sentence =~ "There is no rcedit at"
      assert File.ls!(dist) == []
    end

    test "both packages are put in place, or neither", context do
      %{app: app, dist: dist, options: options} = context
      File.mkdir_p!(Path.join(dist, "Café Notes-windows-x64.zip/in the way"))

      assert {:error, sentence} = Release.run(:windows, app, dist, options, copy(app))
      assert sentence =~ "Can't write" and sentence =~ "windows-x64.zip"
      assert File.ls!(dist) == ["Café Notes-windows-x64.zip"]
    end

    test "a link where a package goes stays if the packages do not get there", context do
      %{app: app, dist: dist, options: options} = context
      File.mkdir_p!(Path.join(dist, "Café Notes-windows-x64.zip/in the way"))
      File.mkdir_p!(Path.join(dist, "elsewhere"))
      File.write!(Path.join(dist, "elsewhere/kept"), "")
      link = Path.join(dist, "Café Notes-Setup.exe")

      for target <- ["/nowhere/at/all", "elsewhere", "elsewhere/kept"] do
        File.ln_s!(target, link)

        assert {:error, "Can't write " <> _file} =
                 Release.run(:windows, app, dist, options, copy(app))

        assert File.read_link(link) == {:ok, target}
        File.rm!(link)
      end

      # And when they can, the link goes, not what it leads to.
      File.rm_rf!(Path.join(dist, "Café Notes-windows-x64.zip"))
      File.ln_s!("elsewhere/kept", link)
      assert {:ok, _result} = Release.run(:windows, app, dist, options, copy(app))
      assert File.lstat!(link).type == :regular
      assert File.read!(Path.join(dist, "elsewhere/kept")) == ""
    end

    test "packages from before are replaced together, or stay", context do
      %{app: app, dist: dist, options: options} = context
      earlier = %{"Café Notes-Setup.exe" => "earlier", "Café Notes-windows-x64.zip/kept" => ""}
      write_tree!(dist, earlier)

      assert {:error, "Can't write " <> _file} =
               Release.run(:windows, app, dist, options, copy(app))

      assert contents(dist) == earlier

      File.rm_rf!(Path.join(dist, "Café Notes-windows-x64.zip"))
      assert {:ok, _result} = Release.run(:windows, app, dist, options, copy(app))
      assert %{"Café Notes-Setup.exe" => installer} = contents(dist)
      assert installer != "earlier"
      assert [_installer, _zip] = File.ls!(dist)
    end
  end

  describe "run/5" do
    setup :windows_release

    test "a release that doesn't build ends there, with nothing in the folder", context do
      dist = Path.join(context.tmp_dir, "dist")

      build = fn release_dir ->
        write_tree!(release_dir, %{"lib/half" => "a release"})
        {:error, "It doesn't build."}
      end

      for system <- [:linux, :macos, :windows] do
        assert Release.run(system, context.app, dist, [], build) == {:error, "It doesn't build."}
        assert File.ls!(dist) == []
      end
    end

    test "a release with hob_dev in it isn't packaged", context do
      dist = Path.join(context.tmp_dir, "dist")

      build = fn release_dir ->
        copy(context.app).(release_dir)
        write_tree!(release_dir, %{"lib/hob_dev-0.1.0/ebin/hob_dev.app" => ""})
        :ok
      end

      for system <- [:linux, :macos, :windows] do
        assert {:error, sentence} = Release.run(system, context.app, dist, [], build)
        assert sentence =~ "The release has hob_dev in it"
        assert File.ls!(dist) == []
      end
    end

    test "the release is built where nothing is, whatever a run before left", context do
      dist = Path.join(context.tmp_dir, "dist")
      write_tree!(dist, %{".build-1-1/release/lib/old-1.0/ebin/old.app" => ""})
      test = self()

      Release.run(:linux, context.app, dist, [], fn release_dir ->
        send(test, {:there, File.exists?(release_dir)})
        {:error, "enough"}
      end)

      assert_received {:there, false}
    end

    test "a folder that can't be written to is a sentence", context do
      dist = Path.join(context.tmp_dir, "file")
      File.write!(dist, "")
      assert {:error, sentence} = Release.run(:linux, context.app, dist, [], fn _dir -> :ok end)
      assert sentence =~ dist
    end
  end
end
