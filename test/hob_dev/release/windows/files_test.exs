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
            {"My Notes (Beta)", "My Notes _Beta_"},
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
        refute name =~ ~r/[<>:"\/\\|?*%!^&(){}[:cntrl:]]/u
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

  describe "launcher_config_of?/2" do
    property "knows this app's file of any version, and nobody else's" do
      check all(app <- app(), other <- app(), app.identifier != other.identifier) do
        config = Files.launcher_config(%{app | version: "9.9.9", name: other.name})
        assert Files.launcher_config_of?(app, config)
        refute Files.launcher_config_of?(other, config)
      end
    end

    test "isn't misled by a longer identifier or a name" do
      longer = sample_app(identifier: "com.example.sample-notes.pro")
      refute Files.launcher_config_of?(sample_app(), Files.launcher_config(longer))
      named = sample_app(name: "identifier=com.example.sample-notes", identifier: "a.b")
      refute Files.launcher_config_of?(sample_app(), Files.launcher_config(named))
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

      added = ~s(set "arg1=%~1"\nset "arg2=%~2"\n)
      assert patched =~ "\nshift\n" <> added

      # Nothing else is different: the quotes of a value are part of %1 and not of %~1.
      assert patched
             |> String.replace(added, "")
             |> String.replace("sample_notes.exe", "erl.exe")
             |> String.replace(~r/!arg([12])!/, "%~\\1") ==
               String.replace(elixir_bat, ~r/(handle_\w+_reports )%1/, "\\1%~1")
    end

    # cmd.exe writes an argument into a line before reading it, whether or not the line is about
    # that option, and a `)` in the argument would end the line's block.
    test "no line with a block has an argument written into it" do
      elixir_bat = File.read!(Application.app_dir(:elixir, "../../bin/elixir.bat"))
      assert {:ok, patched} = Files.elixir_bat(sample_app(), elixir_bat)

      with_argument = fn bat ->
        [_before, loop] = String.split(bat, "\n:startloop\n")
        [loop, _run] = String.split(loop, "\n:run\n")
        for line <- String.split(loop, "\n"), line =~ "(", line =~ ~r/%~?\d/, do: line
      end

      assert [_boot, _boot_var | _others] = with_argument.(elixir_bat)
      assert with_argument.(patched) == []
    end

    test "one written in another way is refused" do
      elixir_bat = File.read!(Application.app_dir(:elixir, "../../bin/elixir.bat"))

      for odd <- [
            "",
            ~s("%ERTS_BIN%erl.exe" -x\r\n%ERTS_BIN%erl.exe -y\r\n),
            "erl.exe",
            String.replace(elixir_bat, "\nshift\n", "\n shift\n"),
            String.replace(elixir_bat, "\n:run\n", "\n:start\n")
          ] do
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
        "lib/hob_native-0.1.0/priv/native/hob_nif.dll"
      ]

      wanted = [
        "erts-17.0/bin/beam.smp.dll",
        "lib/phoenix-1.8.0/ebin/Elixir.Phoenix.Debug.beam",
        "lib/notes-1.0.0/priv/tmp/default.txt",
        "lib/notes-1.0.0/priv/inspector.dll",
        "lib/notes-1.0.0/priv/erl_crash.dump",
        "lib/hob_native-0.1.0/priv/native/hob_nif_vanilla.dll",
        "lib/hob_native-0.1.0/priv/native/hob_nif_vanilla-inspect.dll"
      ]

      assert Enum.sort(Files.unwanted(Enum.shuffle(unwanted ++ wanted))) == Enum.sort(unwanted)
    end

    test "a plain library that is the only one stays" do
      assert Files.unwanted(["lib/hob_native-0.1.0/priv/native/hob_nif.dll"]) == []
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
            ~r/\A *(?:Result := |SuppressibleMsgBox\()+'((?:[^']|'')*)'[,;]/,
            preprocess(line)
          )
        ],
        value != "",
        do: String.replace(value, "''", "'")
  end

  # The entries of a section, without comments.
  defp section(script, name) do
    [_before, rest] = String.split(script, "\n[#{name}]\n")
    [entries | _others] = String.split(rest, ~r/\n\[\w+\]\n/, parts: 2)
    entries |> String.split("\n", trim: true) |> Enum.reject(&String.starts_with?(&1, ";"))
  end

  # A function's body, without indentation.
  defp code(script, head) do
    [_before, rest] = String.split(script, "\n" <> head)
    [body | _others] = String.split(rest, "\nend;\n", parts: 2)
    body = String.slice(body, elem(:binary.match(body, "\nbegin\n"), 0)..-1//1) <> "\nend;\n"
    body |> String.split("\n", trim: true) |> Enum.map_join(&(String.trim_leading(&1) <> "\n"))
  end

  describe "signing in Inno Setup" do
    test "the script names the command only when there is one" do
      signed = Files.inno_script(sample_app(), "/out/Sample Notes", :user, true)
      assert directive(signed, "SignTool") == Files.inno_sign_tool()
      assert directive(signed, "SignedUninstaller") == "yes"
      refute Files.inno_script(sample_app(), "/out/Sample Notes", :user) =~ "SignTool"
    end

    test "the command is one line, with each argument in quotes" do
      command = ["C:/a b/signtool.exe", "/d", "", "/f:{file}", "{files}"]

      assert Files.inno_command(command) ==
               "$qC:/a b/signtool.exe$q $q/d$q $q$q $q/f:$q$f $f"
    end

    test "quotes, dollar signs and backslashes arrive as they are" do
      assert Files.inno_command(["a$b \"c\\"]) == ~S($qa$$b \$qc\\$q)
      assert Files.inno_command([~S(a\"b), ~S(\\server\x)]) == ~S($qa\\\$qb$q $q\\server\x$q)
    end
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

    test "deletes only parts of a release, and before an update only where this app is" do
      script = Files.inno_script(sample_app(), "/out/Sample Notes", :user)
      delete = &~s(Type: filesandordirs; Name: "{app}\\#{&1}")
      parts = ~w(bin lib releases erts-*)

      assert section(script, "InstallDelete") ==
               Enum.map(parts, &(delete.(&1) <> "; Check: InstalledHere"))

      assert section(script, "UninstallDelete") == Enum.map(parts, delete)
    end

    # By launcher.cfg the next Setup knows a folder whose installation was cut short.
    test "installs launcher.cfg before anything else" do
      script = Files.inno_script(sample_app(), "/out/Sample Notes", :user)

      assert section(script, "Files") == [
               ~S(Source: "\out\Sample Notes\launcher.cfg"; DestDir: "{app}"; Flags: ignoreversion),
               ~S(Source: "\out\Sample Notes\*"; Excludes: "\launcher.cfg"; DestDir: "{app}"; ) <>
                 "Flags: ignoreversion recursesubdirs createallsubdirs"
             ]
    end

    # With AppMutex, Setup would give up on a running app before its own code can close it.
    test "leaves closing the app to its own code, with Restart Manager behind it" do
      script = Files.inno_script(sample_app(), "/out/Sample Notes", :user)
      assert script =~ "\nCloseApplications=yes\n"
      refute script =~ "AppMutex="
    end

    # Nothing here can run the installer's code, so it is written down a second time: whoever
    # changes it has to look at what it does on Windows, or in Wine.
    test "the installer's code is what was tried" do
      script = Files.inno_script(sample_app(), "/out/Sample Notes", :user)

      assert code(script, "function InstalledHere") == ~S"""
             begin
             Result := RegQueryStringValue(HKEY_AUTO, 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{32373AC1-AAE8-5FE2-B006-FEBC18CE498F}_is1',
             'Inno Setup: App Path', Folder) and
             (CompareText(RemoveBackslashUnlessRoot(Folder), ExpandConstant('{app}')) = 0);
             if LoadStringsFromFile(ExpandConstant('{app}\launcher.cfg'), Lines) then
             for I := 0 to GetArrayLength(Lines) - 1 do
             if Lines[I] = 'identifier=com.example.sample-notes' then
             Result := True;
             end;
             """

      assert code(script, "function ReleaseLeft") == ~S"""
             begin
             Result := DirExists(ExpandConstant('{app}\bin')) or DirExists(ExpandConstant('{app}\lib')) or
             DirExists(ExpandConstant('{app}\releases'));
             if FindFirst(ExpandConstant('{app}\erts-*'), Found) then begin
             FindClose(Found);
             Result := True;
             end;
             end;
             """

      assert code(script, "function AppClosed") == ~S"""
             begin
             case StopApp of
             3: Result := False;
             4: Result := True;
             else
             Result := SuppressibleMsgBox('Can''t tell whether Sample Notes is running. Close it, then choose OK.',
             mbConfirmation, MB_OKCANCEL, Unattended) = IDOK;
             end;
             end;
             """

      assert code(script, "function PrepareToInstall") == ~S"""
             begin
             Result := '';
             if InstalledHere then begin
             { Unattended, CloseApplications above still closes what uses the files. }
             if not AppClosed(IDOK) then
             Result := 'Close Sample Notes, then run Setup again.';
             end else if ReleaseLeft then
             Result := ExpandConstant('{app}') + ' holds another program. Remove it, then run Setup again.';
             end;
             """

      assert code(script, "procedure CurUninstallStepChanged") == ~S"""
             begin
             if (CurUninstallStep = usUninstall) and not AppClosed(IDCANCEL) then begin
             SuppressibleMsgBox('Close Sample Notes, then uninstall it again.', mbError, MB_OK, IDOK);
             Abort;
             end;
             { So that installing again isn't refused because of what couldn't be deleted. }
             if (CurUninstallStep = usPostUninstall) and ReleaseLeft then
             SaveStringToFile(ExpandConstant('{app}\launcher.cfg'), 'identifier=com.example.sample-notes' + #13#10, False);
             end;
             """
    end

    test "the script for PowerShell is what was tried" do
      script = Files.inno_script(sample_app(), "/out/Sample Notes", :user)
      stop = code(script, "function StopApp")

      assert stop =~
               "SetEnvironmentVariable('HOB_APP_FOLDER', AddBackslash(ExpandConstant('{app}')));"

      assert stop =~ "SetEnvironmentVariable('HOB_APP_LAUNCHER', 'Sample Notes.exe');"

      assert stop =~ ~S"""
             if not Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
             '-NoProfile -NonInteractive -Command "' +
             """

      assert stop =~ "'\"', '', SW_HIDE, ewWaitUntilTerminated, Result) then\nResult := -1;\nend;"

      [_before, command] = String.split(stop, "-Command \"' +\n")
      [command, _after] = String.split(command, "'\"', ''")

      assert for(
               line <- String.split(command, " ' +\n", trim: true),
               do: line |> String.trim_leading("'") |> String.replace("''", "'")
             ) == [
               "$ErrorActionPreference = 'Stop';",
               "$folder = $env:HOB_APP_FOLDER; $launcher = $folder + $env:HOB_APP_LAUNCHER;",
               "function Programs { Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath } };",
               "function App { Programs | Where-Object { $_.ExecutablePath.StartsWith($folder + 'erts-', 'OrdinalIgnoreCase')",
               "-or $_.ExecutablePath.StartsWith($folder + 'lib\\', 'OrdinalIgnoreCase') } };",
               "function Stop { $input | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } };",
               "Programs | Where-Object { $_.ExecutablePath -eq $launcher } | Stop;",
               "$asked = @();",
               "for ($i = 0; $i -lt 20 -and (App); $i++) {",
               "App | ForEach-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue }",
               "| Where-Object { $_.MainWindowHandle -ne 0 -and $asked -notcontains $_.MainWindowHandle }",
               "| ForEach-Object { $asked += $_.MainWindowHandle; try { [void]$_.CloseMainWindow() } catch { } };",
               "Start-Sleep -Milliseconds 500 };",
               "App | Stop; Start-Sleep -Milliseconds 500;",
               "if (App) { exit 3 }; exit 4"
             ]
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
                 "Can't tell whether #{name} is running. Close it, then choose OK.",
                 "Close #{name}, then run Setup again.",
                 "Close #{name}, then uninstall it again."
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
