defmodule HobDev.Release.Windows.Files do
  @moduledoc """
  What goes into the files of a Windows package, worked out from the app alone. Nothing here
  touches the disk; `HobDev.Release.Windows` does.
  """

  alias HobDev.Release.{App, XML}

  # A file with one of these names, whatever its extension, is a device to Windows.
  @devices ~w(CON PRN AUX NUL) ++
             for(port <- ~w(COM LPT), n <- ~w(1 2 3 4 5 6 7 8 9 ¹ ² ³), do: port <> n)

  @uninstall_keys "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\"

  @doc "Whether a Windows package can be made of `app`, with what is wrong if not."
  @spec check(App.t()) :: :ok | {:error, String.t()}
  def check(%App{} = app) do
    case problems(app) do
      [] -> :ok
      [{_field, message} | _rest] -> {:error, message}
    end
  end

  @doc "Every field of `app` that a Windows package can't have, with what is wrong."
  @spec problems(App.t()) :: [{atom(), String.t()}]
  def problems(%App{} = app) do
    checks = [
      {:name, text?(app.name),
       "The app's name must be one line of text, not #{inspect(app.name)}."},
      {:publisher, text?(app.publisher),
       "The app's publisher must be one line of text, not #{inspect(app.publisher)}."},
      {:otp_app, String.match?(app.otp_app, ~r/\A[a-z][a-z0-9_]*\z/) and not device?(app.otp_app),
       "#{inspect(app.otp_app)} can't name the program files on Windows."},
      # 128 is the limit of an AppUserModelID.
      {:identifier, String.match?(app.identifier, ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/),
       "The app's identifier must be letters, digits, dots, dashes and underscores, " <>
         "128 at most, not #{inspect(app.identifier)}."},
      {:homepage, is_nil(app.homepage) or String.match?(app.homepage, ~r/\Ahttps?:\/\/[!-~]+\z/),
       "The app's homepage must be an http or https URL, not #{inspect(app.homepage)}."}
    ]

    version =
      case version(app.version) do
        {:ok, _version} -> []
        {:error, message} -> [{:version, message}]
      end

    for({field, good?, message} <- checks, not good?, do: {field, message}) ++ version
  end

  defp text?(value),
    do: String.valid?(value) and String.trim(value) != "" and not (value =~ unprintable())

  # What an XML document can't hold, or what would start a new line in a script.
  defp unprintable, do: ~r/[\p{Cc}\p{Zl}\p{Zp}\x{FFFE}\x{FFFF}]/u

  @doc """
  The four numbers Windows wants for a version: `1.2.3-rc.1` is `1.2.3.0`. A release candidate
  and its release get the same ones, so an MSIX package of one doesn't update the other.
  """
  @spec version(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def version(version) do
    with {:ok, %{major: major, minor: minor, patch: patch}} <- Version.parse(version),
         true <- Enum.all?([major, minor, patch], &(&1 <= 65_535)) do
      {:ok, "#{major}.#{minor}.#{patch}.0"}
    else
      _invalid ->
        {:error,
         "The app's version must be like 1.2.3, no number over 65535, not #{inspect(version)}."}
    end
  end

  @doc """
  The app's name as a file name: the launcher, its icon, the install folder and the shortcuts
  are called this.

  Besides what Windows forbids, `% ! ^ & ( )` go, because the batch files of a release read the
  install folder's name back unquoted, and `{ }`, which mean something to Inno Setup.
  """
  @spec file_name(App.t()) :: String.t()
  def file_name(%App{name: name, otp_app: otp_app}) do
    cleaned =
      name
      |> String.replace(~r/[<>:"\/\\|?*%!^&(){}]/, "_")
      |> String.replace(~r/\A\s+|[\s.]+\z/u, "")

    cond do
      cleaned == "" -> otp_app
      device?(cleaned) -> "_" <> cleaned
      true -> cleaned
    end
  end

  defp device?(name) do
    [stem | _extensions] = String.split(name, ".")
    (stem |> String.trim() |> String.upcase()) in @devices
  end

  @doc """
  The id by which Windows knows an installed app from one version to the next, made from the
  identifier alone. Changing how it is made would leave every installed app beside its update.
  """
  @spec app_id(String.t()) :: String.t()
  def app_id(identifier) do
    <<a::binary-4, b::binary-2, _::4, c::bitstring-12, _::2, d::bitstring-14, e::binary-6,
      _rest::binary>> = :crypto.hash(:sha256, "hob-windows-installer:" <> identifier)

    # Version 5 and the RFC 4122 variant, so that it is a well-formed GUID.
    Enum.map_join(
      [a, b, <<5::4, c::bitstring>>, <<2::2, d::bitstring>>, e],
      "-",
      &Base.encode16/1
    )
  end

  @doc "`launcher.cfg`, which the launcher reads beside itself."
  @spec launcher_config(App.t()) :: String.t()
  def launcher_config(%App{} = app) do
    "name=#{app.name}\r\notp_app=#{app.otp_app}\r\n#{owner(app)}\r\n"
  end

  @doc "Whether `launcher_config` is this app's, of whatever version."
  @spec launcher_config_of?(App.t(), String.t()) :: boolean()
  def launcher_config_of?(%App{} = app, launcher_config),
    do: owner(app) in String.split(launcher_config, "\r\n")

  # The line by which a folder is known to be this app's, here and by its installer.
  defp owner(app), do: "identifier=#{app.identifier}"

  @doc """
  The release's `env.bat` with what a windowed app needs in front, so that the app's own
  `rel/env.bat.eex` has the last word.
  """
  @spec env_bat(App.t(), String.t()) :: String.t()
  def env_bat(%App{otp_app: otp_app}, env_bat) do
    # In this file cmd.exe would read anything but ASCII in the system's code page.
    data = "%LOCALAPPDATA%\\#{otp_app}"

    lines = [
      "@echo off",
      "rem A desktop app needs no Erlang distribution: no epmd, no node name, and no cookie",
      "rem that would let another program control it.",
      "set RELEASE_DISTRIBUTION=none",
      "rem Windows may not let the app write beside itself, where both of these would go. With",
      "rem reboot_system_after_config the release doesn't start if it can't write to RELEASE_TMP.",
      ~s(set "RELEASE_TMP=#{data}\\tmp"),
      ~s(set "ERL_CRASH_DUMP=#{data}\\Logs\\erl_crash.dump"),
      ""
    ]

    Enum.join(lines, "\r\n") <> env_bat
  end

  @doc """
  The release's `elixir.bat`, changed in two ways.

  It starts `<otp_app>.exe` instead of `erl.exe`, so that Task Manager and the firewall don't call
  the app "Erlang". Not the app's name: cmd.exe reads a batch file in the system's code page,
  which may not have its letters.

  And it can be in a folder with a `)` in its name, such as the `Notes (1)` a second download is
  extracted to. elixir.bat compares each option with all it knows, one line each, and cmd.exe
  writes the option's value, often a path, into every such line before reading it. Most have a
  block in parentheses, which a `)` in the path would end. A variable is read only when the block
  runs, so the lines get the value from one.
  """
  @spec elixir_bat(App.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def elixir_bat(%App{otp_app: otp_app}, elixir_bat) do
    patched =
      String.replace(elixir_bat, ~s("%ERTS_BIN%erl.exe"), ~s("%ERTS_BIN%#{otp_app}.exe"))

    # The one `shift` on a line of its own leaves an option's values as the first arguments, and
    # the options are compared from there to `:run`.
    options = ~r/\A(.*\nshift(\r?\n))(.*%~1.*)(\n:run\r?\n.*)\z/sU

    cond do
      patched == elixir_bat or String.contains?(patched, "%erl.exe") ->
        {:error, ~s(The release's elixir.bat doesn't start "%ERTS_BIN%erl.exe" as expected.)}

      match = Regex.run(options, patched, capture: :all_but_first) ->
        [before, line_end, comparisons, rest] = match
        values = for n <- 1..2, do: [~s(set "arg#{n}=%~#{n}"), line_end]

        {:ok,
         IO.iodata_to_binary([
           [before, values],
           [String.replace(comparisons, ~r/%~?([12])/, "!arg\\1!"), rest]
         ])}

      true ->
        {:error, "The release's elixir.bat doesn't read its options as expected."}
    end
  end

  @doc """
  The files of a release that a package leaves out, of `paths` relative to it: debug symbols and
  emulators, what running it here left behind, and the plain `hob_nif.dll` that Rustler leaves
  beside the `hob_nif_<variant>.dll` that is loaded.

  Of several variants all stay, the inspector's too: the names don't show which one a release loads.
  `HobDev.Release.NativeLibrary` asks the release, and leaves only that one.
  """
  @spec unwanted([Path.t()]) :: [Path.t()]
  def unwanted(paths) do
    spare =
      for path <- paths,
          path =~ ~r"\Alib/hob_native-[^/]+/priv/native/hob_nif_[^/]+\.dll\z",
          uniq: true,
          do: Path.join(Path.dirname(path), "hob_nif.dll")

    Enum.filter(paths, fn path ->
      # Only beside the emulator: elsewhere this would match modules such as
      # Elixir.Phoenix.Debug.beam.
      Path.extname(String.downcase(path)) in ~w(.pdb .ilk .exp .lib) or
        path in ["erl_crash.dump", "bin/erl_crash.dump" | spare] or
        String.starts_with?(path, "tmp/") or
        path =~ ~r"\Aerts-[^/]+/bin/[^/]+\.(asan|debug|lcnt|valgrind)\.[^/]+\z"
    end)
  end

  # --- Inno Setup ---

  @doc """
  The Inno Setup 6.3 script that makes `<name>-Setup.exe` in the script's own folder from
  `staged`, a folder `HobDev.Release.Windows.stage/4` filled.

  `scope` is `:user`, which asks for no administrator, or `:machine`. With `signed?`, Inno Setup
  signs the installer and the uninstaller, with the command it was given as `inno_sign_tool/0`.
  """
  @spec inno_script(App.t(), Path.t(), :user | :machine, boolean()) :: String.t()
  def inno_script(%App{} = app, staged, scope, signed? \\ false) do
    name = file_name(app)
    {:ok, version} = version(app.version)
    text = &inno_text/1

    {privileges, programs, menu, desktop} =
      case scope do
        :user -> {"lowest", "{localappdata}\\Programs", "{userprograms}", "{userdesktop}"}
        :machine -> {"admin", "{autopf}", "{commonprograms}", "{commondesktop}"}
      end

    shortcut =
      ~s(Filename: "{app}\\#{name}.exe"; IconFilename: "{app}\\#{name}.ico"; ) <>
        ~s(AppUserModelID: "#{app.identifier}")

    # The mark tells Inno Setup that this is UTF-8. Every value is in quotes, which Inno Setup
    # takes off: without them a value ending in a backslash would swallow the next line.
    """
    \uFEFF; Written by HobDev.Release.Windows.
    [Setup]
    AppId="{{#{app_id(app.identifier)}}"
    AppName="#{text.(app.name)}"
    AppVersion="#{app.version}"
    VersionInfoVersion=#{version}
    UninstallDisplayName="#{text.(app.name)}"
    AppPublisher="#{text.(app.publisher)}"
    #{if app.homepage, do: ~s(AppPublisherURL="#{text.(app.homepage)}")}
    #{if signed?, do: "SignTool=#{inno_sign_tool()}\nSignedUninstaller=yes"}
    DefaultDirName="#{programs}\\#{name}"
    ; A fixed place: with no folder to choose, nobody installs into one with other things in it.
    DisableDirPage=yes
    DisableProgramGroupPage=yes
    PrivilegesRequired=#{privileges}
    OutputDir=.
    OutputBaseFilename="#{name}-Setup"
    SetupIconFile="#{inno_path(staged)}\\#{name}.ico"
    UninstallDisplayIcon="{app}\\#{name}.ico"
    Compression=lzma2
    SolidCompression=yes
    ArchitecturesAllowed=x64compatible
    ArchitecturesInstallIn64BitMode=x64compatible
    WizardStyle=modern
    ; For what StopApp below misses. No AppMutex: with it Setup would refuse to go on while the
    ; app runs, before StopApp gets its turn.
    CloseApplications=yes

    [Tasks]
    Name: "desktopicon"; Description: "#{inno_quoted("Put #{app.name} on the desktop")}"; GroupDescription: "Shortcuts:"

    ; An update replaces the release instead of laying it over the old one, so that no module,
    ; runtime or library of an earlier version stays. Only where this same app is installed.
    [InstallDelete]
    Type: filesandordirs; Name: "{app}\\bin"; Check: InstalledHere
    Type: filesandordirs; Name: "{app}\\lib"; Check: InstalledHere
    Type: filesandordirs; Name: "{app}\\releases"; Check: InstalledHere
    Type: filesandordirs; Name: "{app}\\erts-*"; Check: InstalledHere

    ; launcher.cfg first: by it the next Setup knows an install that was cut short.
    [Files]
    Source: "#{inno_path(staged)}\\launcher.cfg"; DestDir: "{app}"; Flags: ignoreversion
    Source: "#{inno_path(staged)}\\*"; Excludes: "\\launcher.cfg"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

    ; What the uninstaller's own list misses, such as files of an update that was cut short.
    [UninstallDelete]
    Type: filesandordirs; Name: "{app}\\bin"
    Type: filesandordirs; Name: "{app}\\lib"
    Type: filesandordirs; Name: "{app}\\releases"
    Type: filesandordirs; Name: "{app}\\erts-*"

    [Icons]
    Name: "#{menu}\\#{name}"; #{shortcut}
    Name: "#{desktop}\\#{name}"; #{shortcut}; Tasks: desktopicon

    [Run]
    Filename: "{app}\\#{name}.exe"; Description: "#{inno_quoted("Open #{app.name} now")}"; Flags: nowait postinstall skipifsilent

    [Code]
    """ <> inno_code(app, name)
  end

  @doc "The name under which Inno Setup knows the command that signs."
  @spec inno_sign_tool() :: String.t()
  def inno_sign_tool, do: "hob"

  @doc """
  A command for signing, as the option `:sign` of `HobDev.Release.Windows.package/3`, in the form
  that Inno Setup takes: one line, in which `$f` is the file in quotes, `$q` a quote and `$$` a
  dollar sign.
  """
  @spec inno_command([String.t()]) :: String.t()
  def inno_command(command), do: Enum.map_join(command, " ", &inno_argument/1)

  defp inno_argument("{files}"), do: "$f"
  defp inno_argument(""), do: "$q$q"

  # Quotes may begin and end within an argument, so those around the file are no harm.
  defp inno_argument(argument) do
    argument
    |> String.split("{file}")
    |> Enum.map_join("$f", fn
      "" -> ""
      text -> "$q" <> inno_literal(text) <> "$q"
    end)
  end

  # Programs take backslashes before a quote for escapes, and only those.
  defp inno_literal(text) do
    text
    |> String.replace(~r/(\\*)"/, ~S(\1\1\"))
    |> String.replace(~r/(\\+)\z/, ~S(\1\1))
    |> String.replace("$", "$$")
    |> String.replace("\"", "$q")
  end

  defp inno_code(app, name) do
    """
    function SetEnvironmentVariable(Name, Value: String): BOOL;
    external 'SetEnvironmentVariableW@kernel32.dll stdcall';

    { Whether the folder being installed to is this app's. Its installer wrote the folder down, but
      only once it had finished; until then, and after an uninstall that had to leave something,
      launcher.cfg tells. Another app with the same name has another identifier. }
    function InstalledHere: Boolean;
    var
      Folder: String;
      Lines: TArrayOfString;
      I: Integer;
    begin
      Result := RegQueryStringValue(HKEY_AUTO, '#{@uninstall_keys}{#{app_id(app.identifier)}}_is1',
        'Inno Setup: App Path', Folder) and
        (CompareText(RemoveBackslashUnlessRoot(Folder), ExpandConstant('{app}')) = 0);
      if LoadStringsFromFile(ExpandConstant('{app}\\launcher.cfg'), Lines) then
        for I := 0 to GetArrayLength(Lines) - 1 do
          if Lines[I] = '#{owner(app)}' then
            Result := True;
    end;

    { Whether there is any of what an update or an uninstall deletes. }
    function ReleaseLeft: Boolean;
    var
      Found: TFindRec;
    begin
      Result := DirExists(ExpandConstant('{app}\\bin')) or DirExists(ExpandConstant('{app}\\lib')) or
        DirExists(ExpandConstant('{app}\\releases'));
      if FindFirst(ExpandConstant('{app}\\erts-*'), Found) then begin
        FindClose(Found);
        Result := True;
      end;
    end;

    { 4 once the app is seen not to run, 3 if it won't stop. Anything else means that nobody
      looked: PowerShell is missing or not allowed, or Windows didn't answer it. The folder goes to
      PowerShell as an environment variable, so that nothing in a user's name can be read as part
      of the script. }
    function StopApp: Integer;
    begin
      SetEnvironmentVariable('HOB_APP_FOLDER', AddBackslash(ExpandConstant('{app}')));
      SetEnvironmentVariable('HOB_APP_LAUNCHER', #{pascal(name <> ".exe")});
      if not Exec(ExpandConstant('{sys}\\WindowsPowerShell\\v1.0\\powershell.exe'),
        '-NoProfile -NonInteractive -Command "' +
    #{stop_app()}
        '"', '', SW_HIDE, ewWaitUntilTerminated, Result) then
        Result := -1;
    end;

    { Unattended is the answer when there is nobody to ask. }
    function AppClosed(Unattended: Integer): Boolean;
    begin
      case StopApp of
        3: Result := False;
        4: Result := True;
      else
        Result := SuppressibleMsgBox(#{pascal("Can't tell whether #{app.name} is running. Close it, then choose OK.")},
          mbConfirmation, MB_OKCANCEL, Unattended) = IDOK;
      end;
    end;

    function PrepareToInstall(var NeedsRestart: Boolean): String;
    begin
      Result := '';
      if InstalledHere then begin
        { Unattended, CloseApplications above still closes what uses the files. }
        if not AppClosed(IDOK) then
          Result := #{pascal("Close #{app.name}, then run Setup again.")};
      end else if ReleaseLeft then
        Result := ExpandConstant('{app}') + ' holds another program. Remove it, then run Setup again.';
    end;

    { Not InitializeUninstall, which runs before the user has said yes. }
    procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
    begin
      if (CurUninstallStep = usUninstall) and not AppClosed(IDCANCEL) then begin
        SuppressibleMsgBox(#{pascal("Close #{app.name}, then uninstall it again.")}, mbError, MB_OK, IDOK);
        Abort;
      end;
      { So that installing again isn't refused because of what couldn't be deleted. }
      if (CurUninstallStep = usPostUninstall) and ReleaseLeft then
        SaveStringToFile(ExpandConstant('{app}\\launcher.cfg'), '#{owner(app)}' + #13#10, False);
    end;
    """
  end

  # Only programs from the app's own folder, and there only the launcher and what the release
  # runs: `{app}\\unins000.exe` waits for the uninstaller this runs in. The launcher goes first,
  # or it would report that the app it waits for had failed. The app is asked to close, once per
  # window, and has ten seconds before it is stopped. A window may go before it is asked.
  @stop_app ~S"""
  $ErrorActionPreference = 'Stop';
  $folder = $env:HOB_APP_FOLDER; $launcher = $folder + $env:HOB_APP_LAUNCHER;
  function Programs { Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath } };
  function App { Programs | Where-Object { $_.ExecutablePath.StartsWith($folder + 'erts-', 'OrdinalIgnoreCase')
  -or $_.ExecutablePath.StartsWith($folder + 'lib\', 'OrdinalIgnoreCase') } };
  function Stop { $input | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } };
  Programs | Where-Object { $_.ExecutablePath -eq $launcher } | Stop;
  $asked = @();
  for ($i = 0; $i -lt 20 -and (App); $i++) {
  App | ForEach-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue }
  | Where-Object { $_.MainWindowHandle -ne 0 -and $asked -notcontains $_.MainWindowHandle }
  | ForEach-Object { $asked += $_.MainWindowHandle; try { [void]$_.CloseMainWindow() } catch { } };
  Start-Sleep -Milliseconds 500 };
  App | Stop; Start-Sleep -Milliseconds 500;
  if (App) { exit 3 }; exit 4
  """

  defp stop_app do
    @stop_app
    |> String.split("\n", trim: true)
    |> Enum.map_join("\n", &"    #{pascal(&1 <> " ")} +")
  end

  # Three readers see a value. The preprocessor looks for `{#` everywhere and replaces what is
  # there, once; it gets a string holding what it should leave. Then two quotes in a quoted value
  # are one, and `{{` is a brace where `{` alone starts a constant.
  defp inno_text(text), do: text |> String.replace("{", "{{") |> preprocessed()

  defp inno_quoted(text), do: text |> String.replace("\"", "\"\"") |> inno_text()

  # Paths on the building machine know no constants, so there a brace is a brace.
  defp inno_path(path), do: path |> String.replace("/", "\\") |> preprocessed()

  defp pascal(text), do: "'" <> (text |> String.replace("'", "''") |> preprocessed()) <> "'"

  defp preprocessed(text), do: String.replace(text, ~r/\{+#/, ~S({#"\0"}))

  # --- MSIX ---

  @doc """
  `AppxManifest.xml` for an MSIX package of a staged app.

  Options:

    * `:publisher` - required. The subject of the certificate that signs the package, such as
      `"CN=Example Co"`, or for the Store what Partner Center calls `Package/Identity/Publisher`.
    * `:identity_name` - Partner Center's `Package/Identity/Name`. The identifier by default.
    * `:publisher_name` - Partner Center's `PublisherDisplayName`. The app's publisher by default.
    * `:capabilities` and `:device_capabilities` - what the app declares, such as
      `["privateNetworkClientServer"]` and `["webcam"]`. None by default.
  """
  @spec msix_manifest(App.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def msix_manifest(%App{} = app, opts) do
    opts =
      Keyword.validate!(opts, [
        :publisher,
        identity_name: app.identifier,
        publisher_name: app.publisher,
        capabilities: [],
        device_capabilities: []
      ])

    publisher = Keyword.fetch!(opts, :publisher)

    with :ok <- check(app),
         {:ok, version} <- version(app.version),
         :ok <- check_identity_name(opts[:identity_name]) do
      if text?(publisher) and String.match?(publisher, ~r/\A[A-Za-z0-9.]+=./) do
        {:ok, manifest(app, version, publisher, opts)}
      else
        {:error,
         "An MSIX publisher is a certificate's subject like CN=Example Co, not " <>
           "#{inspect(publisher)}."}
      end
    end
  end

  defp check_identity_name(name) do
    if String.match?(name, ~r/\A(?!xn--)(?!.*\.xn--)[A-Za-z0-9.-]{3,50}(?<!\.)\z/) and
         not device?(name) do
      :ok
    else
      {:error,
       "An MSIX identity name is 3 to 50 letters, digits, dots and dashes, not " <>
         "#{inspect(name)}. Pass :identity_name."}
    end
  end

  defp manifest(app, version, publisher, opts) do
    exe = XML.escape(file_name(app))
    name = XML.escape(app.name)

    # Device capabilities have to come last.
    capabilities =
      Enum.map(opts[:capabilities], &~s(<Capability Name="#{XML.escape(&1)}" />)) ++
        [~s(<rescap:Capability Name="runFullTrust" />)] ++
        Enum.map(opts[:device_capabilities], &~s(<DeviceCapability Name="#{XML.escape(&1)}" />))

    """
    <?xml version="1.0" encoding="utf-8"?>
    <Package
      xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
      xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
      xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"
      IgnorableNamespaces="uap rescap">
      <Identity
        Name="#{opts[:identity_name]}"
        Publisher="#{XML.escape(publisher)}"
        Version="#{version}"
        ProcessorArchitecture="x64" />
      <Properties>
        <DisplayName>#{name}</DisplayName>
        <PublisherDisplayName>#{XML.escape(opts[:publisher_name])}</PublisherDisplayName>
        <Logo>Assets\\StoreLogo.png</Logo>
      </Properties>
      <Dependencies>
        <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0" MaxVersionTested="10.0.26100.0" />
      </Dependencies>
      <Resources>
        <Resource Language="en-us" />
      </Resources>
      <Applications>
        <Application Id="App" Executable="#{exe}.exe" EntryPoint="Windows.FullTrustApplication">
          <uap:VisualElements
            DisplayName="#{name}"
            Description="#{XML.escape(description(app))}"
            BackgroundColor="transparent"
            Square150x150Logo="Assets\\Square150x150Logo.png"
            Square44x44Logo="Assets\\Square44x44Logo.png">
            <uap:DefaultTile Wide310x150Logo="Assets\\Wide310x150Logo.png" />
          </uap:VisualElements>
        </Application>
      </Applications>
      <Capabilities>
        #{Enum.join(capabilities, "\n    ")}
      </Capabilities>
    </Package>
    """
  end

  # Required, and one line.
  defp description(%App{description: description, name: name}) do
    case description |> String.replace(unprintable(), " ") |> String.split() do
      [] -> name
      words -> Enum.join(words, " ")
    end
  end
end
