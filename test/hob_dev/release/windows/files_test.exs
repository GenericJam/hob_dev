defmodule HobDev.Release.Windows.FilesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import HobDev.Release.TestSupport

  alias HobDev.Release.Windows.Files

  # For reading generated XML with a real parser.
  setup_all do
    Mix.ensure_application!(:xmerl)
    :ok
  end

  describe "check/1" do
    test "an ordinary app is fine" do
      assert Files.check(sample_app(homepage: "https://example.com/notes?a=1&b=2")) == :ok
    end

    test "names the field that can't be used" do
      for {field, value, said} <- [
            {:name, " ", "name"},
            {:name, "My\nNotes", "name"},
            {:name, "\e", "name"},
            {:name, "My\u2028Notes", "name"},
            {:name, "My\u0085Notes", "name"},
            {:name, <<"My", 0xFF>>, "name"},
            {:publisher, "", "publisher"},
            {:otp_app, "../evil", "../evil"},
            {:otp_app, "notes\n", "notes"},
            {:otp_app, "aux", "aux"},
            {:otp_app, "com1", "com1"},
            {:identifier, "com.example\\notes", "identifier"},
            {:identifier, "com.example.notes\n", "identifier"},
            {:identifier, String.duplicate("a", 129), "identifier"},
            {:homepage, "javascript:alert(1)", "homepage"},
            {:homepage, "https://example.com/\nRunAsAdmin=yes", "homepage"},
            {:version, "1.2", "version"},
            {:version, "1.2.65536", "version"}
          ] do
        assert {:error, message} = Files.check(sample_app([{field, value}]))
        assert message =~ said
      end
    end
  end

  describe "version/1" do
    test "has four numbers, the last one 0" do
      assert Files.version("1.2.3") == {:ok, "1.2.3.0"}
      assert Files.version("1.2.3-rc.1+abc") == {:ok, "1.2.3.0"}
      assert Files.version("0.0.65535") == {:ok, "0.0.65535.0"}
    end

    property "keeps the order of releases" do
      release = {integer(0..65_535), integer(0..65_535), integer(0..65_535)}

      check all(one <- release, other <- release) do
        [windows_one, windows_other] =
          for {major, minor, patch} <- [one, other] do
            {:ok, version} = Files.version("#{major}.#{minor}.#{patch}")
            version |> String.split(".") |> Enum.map(&String.to_integer/1)
          end

        assert windows_one < windows_other == one < other
      end
    end
  end

  describe "file_name/1" do
    test "is the app's name when that can be one" do
      for name <- ["Sample Notes", "Café 日本", "Bob's [beta]", ".notes", "Console"] do
        assert Files.file_name(sample_app(name: name)) == name
      end
    end

    test "replaces what Windows, a batch file or Inno Setup would read differently" do
      for {name, file_name} <- [
            {"My:App/Notes?.", "My_App_Notes_"},
            {"R&D 100%^! {x}", "R_D 100___ _x_"},
            {" . .", "sample_notes"},
            {"CON", "_CON"},
            {"nul.txt", "_nul.txt"},
            {"Aux .txt", "_Aux .txt"},
            {"com¹", "_com¹"}
          ] do
        assert Files.file_name(sample_app(name: name)) == file_name
      end
    end

    property "is a name Windows takes, and no batch file or installer script misreads" do
      check all(app <- app()) do
        name = Files.file_name(app)

        assert name != ""
        refute name =~ ~r/[<>:"\/\\|?*%!^&{}[:cntrl:]]/u
        refute name =~ ~r/\A\s|[\s.]\z/u
        refute name =~ ~r/\A(con|prn|aux|nul|(com|lpt)[1-9¹²³])\s*(\.|\z)/iu
      end
    end
  end

  describe "app_id/1" do
    # An installed app is found again by this alone. If this test fails, every app already
    # installed would be left beside its next version.
    test "never changes" do
      assert Files.app_id("com.example.sample-notes") == "32373AC1-AAE8-5FE2-B006-FEBC18CE498F"
    end

    property "is a GUID of its own for every identifier" do
      check all(one <- identifier(), other <- identifier()) do
        assert Files.app_id(one) =~
                 ~r/\A[0-9A-F]{8}-[0-9A-F]{4}-5[0-9A-F]{3}-[89AB][0-9A-F]{3}-[0-9A-F]{12}\z/

        assert Files.app_id(one) == Files.app_id(other) == (one == other)
      end
    end
  end

  describe "launcher_config/1" do
    property "gives each setting back as it was" do
      check all(app <- app()) do
        settings =
          for line <- app |> Files.launcher_config() |> String.split("\r\n", trim: true),
              [key, value] = String.split(line, "=", parts: 2),
              do: {key, value}

        assert settings == [
                 {"name", app.name},
                 {"otp_app", app.otp_app},
                 {"identifier", app.identifier}
               ]
      end
    end
  end

  describe "env_bat/2" do
    test "turns distribution off and writes only where the user may" do
      env_bat = Files.env_bat(sample_app(), "")

      assert env_bat =~ "\r\nset RELEASE_DISTRIBUTION=none\r\n"
      assert env_bat =~ ~S(set "RELEASE_TMP=%LOCALAPPDATA%\sample_notes\tmp")
      assert env_bat =~ ~S(set "ERL_CRASH_DUMP=%LOCALAPPDATA%\sample_notes\Logs\erl_crash.dump")
    end

    test "the app's own env.bat comes last, and so wins" do
      own = "@echo off\nset RELEASE_DISTRIBUTION=sname\n"
      env_bat = Files.env_bat(sample_app(), own)

      assert String.ends_with?(env_bat, "\r\n" <> own)
      assert env_bat =~ "set RELEASE_DISTRIBUTION=none"
    end

    property "is ASCII, whatever the app is called" do
      check all(app <- app()) do
        assert app |> Files.env_bat("") |> String.to_charlist() |> Enum.all?(&(&1 < 128))
      end
    end
  end

  describe "elixir_bat/2" do
    test "the elixir.bat of the Elixir running this starts the app's program" do
      elixir_bat = File.read!(Application.app_dir(:elixir, "../../bin/elixir.bat"))
      assert {:ok, patched} = Files.elixir_bat(sample_app(), elixir_bat)

      refute patched =~ "erl.exe"
      assert String.replace(patched, "sample_notes.exe", "erl.exe") == elixir_bat
    end

    test "one that starts Erlang in another way is refused" do
      for odd <- ["", ~s("%ERTS_BIN%erl.exe" -x\r\n%ERTS_BIN%erl.exe -y\r\n), "erl.exe"] do
        assert {:error, message} = Files.elixir_bat(sample_app(), odd)
        assert message =~ "elixir.bat"
      end
    end
  end

  describe "unwanted/1" do
    test "debug files, leftovers of a run and libraries that aren't loaded" do
      unwanted = [
        "erts-17.0/bin/beam.smp.pdb",
        "erts-17.0/bin/beam.debug.smp.dll",
        "lib/notes-1.0.0/priv/helper.LIB",
        "erl_crash.dump",
        "bin/erl_crash.dump",
        "tmp/sample_notes-1.0.0.runtime.config",
        "lib/gpui_native-0.1.0/priv/native/gpui_nif_vanilla-inspect.dll",
        "lib/gpui_native-0.1.0/priv/native/gpui_nif.dll"
      ]

      wanted = [
        "erts-17.0/bin/beam.smp.dll",
        "lib/phoenix-1.8.0/ebin/Elixir.Phoenix.Debug.beam",
        "lib/notes-1.0.0/priv/tmp/default.txt",
        "lib/notes-1.0.0/priv/inspector.dll",
        "lib/gpui_native-0.1.0/priv/native/gpui_nif_vanilla.dll"
      ]

      assert Enum.sort(Files.unwanted(Enum.shuffle(unwanted ++ wanted))) == Enum.sort(unwanted)
    end

    test "the only library stays, also beside an inspector's build" do
      native = "lib/gpui_native-0.1.0/priv/native/"
      inspector = native <> "gpui_nif_vanilla-inspect.dll"

      assert Files.unwanted([native <> "gpui_nif.dll"]) == []
      assert Files.unwanted([native <> "gpui_nif.dll", inspector]) == [inspector]
    end
  end

  # Reads a line as Inno Setup's preprocessor does: `{#"text"}` is replaced by the text, any other
  # `{#` would be an instruction.
  defp preprocess(line) do
    refute String.replace(line, ~r/\{#"[^"}]*"\}/, "") =~ "{#"
    String.replace(line, ~r/\{#"([^"}]*)"\}/, "\\1")
  end

  defp expand(text) do
    refute String.replace(text, "{{", "") =~ "{"
    String.replace(text, "{{", "{")
  end

  defp directive(script, name) do
    assert [line] =
             script |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, name <> "="))

    [_name, value] = line |> preprocess() |> String.split("=", parts: 2)
    value |> String.replace_prefix("\"", "") |> String.replace_suffix("\"", "")
  end

  defp descriptions(script) do
    for line <- String.split(script, "\n"), line =~ "; Description: " do
      assert [_line, value] =
               Regex.run(
                 ~r/; Description: "((?:[^"]|"")*)"; (?:GroupDescription|Flags): /,
                 preprocess(line)
               )

      value |> String.replace("\"\"", "\"") |> expand()
    end
  end

  # The Pascal strings that name the app, as Pascal reads them.
  defp messages(script) do
    for line <- String.split(script, "\n"),
        [_line, value] <- [
          Regex.run(
            ~r/\A *(?:Result := |SuppressibleMsgBox\()'((?:[^']|'')*)'[,;]/,
            preprocess(line)
          )
        ],
        value != "",
        do: String.replace(value, "''", "'")
  end

  describe "inno_script/3" do
    test "installs for one user and finds the same app again" do
      script =
        Files.inno_script(
          sample_app(homepage: "https://example.com/a"),
          "/out/Sample Notes",
          :user
        )

      assert String.starts_with?(script, "\uFEFF")
      assert script =~ ~s(\nAppId="{{32373AC1-AAE8-5FE2-B006-FEBC18CE498F}"\n)

      assert script =~
               "'Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{32373AC1-AAE8-5FE2-B006-FEBC18CE498F}_is1'"

      assert script =~ "\nPrivilegesRequired=lowest\n"
      assert script =~ ~S(DefaultDirName="{localappdata}\Programs\Sample Notes")
      assert script =~ "\nVersionInfoVersion=1.2.3.0\n"
      assert script =~ ~S(Source: "\out\Sample Notes\*"; DestDir: "{app}")
      assert script =~ ~S(Name: "{userprograms}\Sample Notes"; Filename: "{app}\Sample Notes.exe")
      assert directive(script, "AppPublisherURL") == "https://example.com/a"

      assert script |> String.split("AppUserModelID: \"com.example.sample-notes\"") |> length() ==
               3
    end

    test "installs for everyone when asked" do
      script = Files.inno_script(sample_app(), "/out/Sample Notes", :machine)

      assert script =~ "\nPrivilegesRequired=admin\n"
      assert script =~ ~S(DefaultDirName="{autopf}\Sample Notes")
      assert script =~ ~S(Name: "{commonprograms}\Sample Notes")
      refute script =~ "{localappdata}"
      refute script =~ "AppPublisherURL"
    end

    test "deletes only parts of a release, and only where this app is installed" do
      script = Files.inno_script(sample_app(), "/out/Sample Notes", :user)
      [_before, rest] = String.split(script, "\n[InstallDelete]\n")
      [deleted, _after] = String.split(rest, "\n\n", parts: 2)

      assert String.split(deleted, "\n") ==
               for(
                 part <- ~w(bin lib releases erts-*),
                 do: ~s(Type: filesandordirs; Name: "{app}\\#{part}"; Check: InstalledHere)
               )
    end

    test "the script given to PowerShell is one argument that names no path" do
      script = Files.inno_script(sample_app(name: "Bob’s 'Notes'"), "/out/Bob’s 'Notes'", :user)
      [_before, rest] = String.split(script, "-Command \"' +\n")
      [command, _after] = String.split(rest, "'\"', ''", parts: 2)

      refute command =~ "\""
      refute command =~ "Bob"
      assert command =~ "$env:HOB_APP_FOLDER"
      assert script =~ "SetEnvironmentVariable('HOB_APP_LAUNCHER', 'Bob’s ''Notes''.exe')"
    end

    test "a name that looks like an instruction to the preprocessor is only a name" do
      script = Files.inno_script(sample_app(name: ~S({{#include "x"} \ )), "/out/x", :user)
      assert script |> directive("AppName") |> expand() == ~S({{#include "x"} \ )
    end

    property "every name arrives as it was, and adds no line" do
      lines = sample_app() |> Files.inno_script("/out/x", :user) |> String.split("\n") |> length()

      check all(app <- app(), max_runs: 300) do
        script = Files.inno_script(app, "/out/x", :user)
        name = app.name

        assert script |> String.split("\n") |> length() == lines
        assert script |> directive("AppName") |> expand() == name
        assert script |> directive("UninstallDisplayName") |> expand() == name
        assert script |> directive("AppPublisher") |> expand() == app.publisher
        assert descriptions(script) == ["Put #{name} on the desktop", "Open #{name} now"]

        assert messages(script) == [
                 "#{name} is still running. Close it, then run Setup again.",
                 "#{name} is still running. Close it, then uninstall it again."
               ]
      end
    end

    property "the staged folder arrives as it was, braces included" do
      folder = map(one_line_text(), &String.replace(&1, ["\"", "/", "\\"], "_"))

      check all(folder <- folder) do
        script = Files.inno_script(sample_app(), "/out/" <> folder, :user)
        assert directive(script, "SetupIconFile") == "\\out\\#{folder}\\Sample Notes.ico"
      end
    end
  end

  describe "msix_manifest/2" do
    test "declares the app as Partner Center or a certificate names it" do
      assert {:ok, xml} =
               Files.msix_manifest(sample_app(description: "Plain notes\n& lists <fast>."),
                 publisher: ~s(CN="Example, Inc.", C=CA),
                 identity_name: "1234Example.Notes",
                 publisher_name: "Example",
                 device_capabilities: ["webcam"],
                 capabilities: ["privateNetworkClientServer"]
               )

      root = read_xml!(xml)
      assert xml_values(root, "/Package/Identity/@Name") == ["1234Example.Notes"]
      assert xml_values(root, "/Package/Identity/@Publisher") == [~s(CN="Example, Inc.", C=CA)]
      assert xml_values(root, "/Package/Identity/@Version") == ["1.2.3.0"]
      assert xml_values(root, "/Package/Properties/PublisherDisplayName/text()") == ["Example"]
      assert xml_values(root, "//Application/@Executable") == ["Sample Notes.exe"]

      assert xml_values(root, "//uap:VisualElements/@Description") == [
               "Plain notes & lists <fast>."
             ]

      # Windows refuses a manifest whose device capabilities aren't last.
      assert xml_values(root, "/Package/Capabilities/*/@Name") ==
               ["privateNetworkClientServer", "runFullTrust", "webcam"]
    end

    test "describes an app that has no description by its name" do
      assert {:ok, xml} = Files.msix_manifest(sample_app(), publisher: "CN=Example")
      assert xml_values(read_xml!(xml), "//uap:VisualElements/@Description") == ["Sample Notes"]
    end

    test "an identity Windows refuses is an error, not silently another one" do
      for name <- [
            "ab",
            "sample_notes",
            "notes.",
            "xn--notes",
            "a.xn--b",
            "nul.notes",
            "a\n",
            String.duplicate("a", 51)
          ] do
        assert {:error, message} =
                 Files.msix_manifest(sample_app(), publisher: "CN=Example", identity_name: name)

        assert message =~ ":identity_name"
      end

      for publisher <- ["Example Co", "", "CN=\n"] do
        assert {:error, message} = Files.msix_manifest(sample_app(), publisher: publisher)
        assert message =~ "publisher"
      end
    end

    property "is XML that gives every name back" do
      check all(app <- app()) do
        assert {:ok, xml} =
                 Files.msix_manifest(app, publisher: "CN=Example", identity_name: "Example")

        root = read_xml!(xml)

        assert xml_values(root, "/Package/Properties/DisplayName/text()") |> Enum.join() ==
                 app.name

        assert xml_values(root, "//uap:VisualElements/@DisplayName") == [app.name]
        assert xml_values(root, "//Application/@Executable") == [Files.file_name(app) <> ".exe"]

        assert xml_values(root, "/Package/Properties/PublisherDisplayName/text()") |> Enum.join() ==
                 app.publisher
      end
    end
  end
end
