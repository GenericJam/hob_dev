defmodule HobDev.Release.Windows do
  @moduledoc """
  Packages a finished `mix release` for Windows: a folder that runs as it is, the same as a zip,
  and an installer. `docs/release-windows.md` says what is in them and what they need.

  `package/3` does all of it, on Windows. The steps are functions of their own for whoever wants
  to do something in between, or an MSIX package, which starts from `stage/4` and
  `HobDev.Release.Windows.Files.msix_manifest/2`.
  """

  require Logger

  alias HobDev.Release.{App, NativeLibrary, Notices}
  alias HobDev.Release.Windows.Files

  @crt ~w(msvcp140.dll vcruntime140.dll vcruntime140_1.dll)

  # Only cargo puts itself on the PATH. The others are looked for where their installers put them,
  # and first there: something else on the PATH may be called signtool too.
  @tools %{
    cargo: {"cargo", [], "Install Rust with its MSVC toolchain from https://rustup.rs"},
    rcedit:
      {"rcedit", [],
       "Download rcedit-x64.exe from https://github.com/electron/rcedit/releases and give its " <>
         "path: rcedit under windows in hob.exs, or tools: %{rcedit: path} for package/3"},
    signtool:
      {"signtool", [{"ProgramFiles(x86)", "Windows Kits/10/bin/10.*/x64/signtool.exe"}],
       "Install the Windows SDK: https://developer.microsoft.com/windows/downloads/windows-sdk"},
    vswhere:
      {"vswhere", [{"ProgramFiles(x86)", "Microsoft Visual Studio/Installer/vswhere.exe"}],
       "Install the Visual Studio Build Tools with \"Desktop development with C++\""},
    iscc:
      {"iscc",
       [
         {"ProgramFiles(x86)", "Inno Setup 6/ISCC.exe"},
         {"LOCALAPPDATA", "Programs/Inno Setup 6/ISCC.exe"}
       ], "Install Inno Setup 6.3 or later from https://jrsoftware.org/isinfo.php"}
  }

  @type tools :: %{optional(:cargo | :rcedit | :signtool | :vswhere | :iscc) => Path.t()}

  @doc """
  Writes `<name>/`, `<name>-windows-x64.zip` and `<name>-Setup.exe` into `output_dir`. The
  release itself isn't changed.

  Options:

    * `:scope` - `:user` (the default) installs for one person without an administrator,
      `:machine` for everyone.
    * `:sign` - a command that signs, as a list with `"{file}"` where the path goes, or `"{files}"`
      as an argument of its own if it takes several. It is run on each program and library that isn't
      signed yet, on the uninstaller and on the installer.
    * `:tools` - where a tool is, when it isn't found: `%{rcedit: "C:/tools/rcedit-x64.exe"}`.
    * `:warn` - a function that is called with each sentence about what the licence notices lack.
      They are logged as warnings unless given.
  """
  @spec package(App.t(), Path.t(), keyword()) ::
          {:ok, %{folder: Path.t(), zip: Path.t(), installer: Path.t()}} | {:error, String.t()}
  def package(%App{} = app, output_dir, opts \\ []) do
    opts = Keyword.validate!(opts, scope: :user, sign: nil, tools: %{}, warn: &Logger.warning/1)
    tools = opts[:tools]
    # Not in output_dir, where it could meet an app of the same name, or the release.
    build = temporary("hob-launcher")

    try do
      with :ok <- Files.check(app),
           folder = output_dir |> Path.expand() |> Path.join(Files.file_name(app)),
           {:ok, _erts} <- check(app, folder),
           {:ok, _rcedit} <- find_tool(:rcedit, tools),
           {:ok, _iscc} <- find_tool(:iscc, tools),
           {:ok, crt} <- vc_runtime(tools),
           {:ok, launcher} <- build_launcher(app, build, tools),
           :ok <- stage(app, folder, launcher, crt, opts[:warn]),
           :ok <- brand(app, folder, tools),
           :ok <- if(opts[:sign], do: sign(unsigned(folder), opts[:sign]), else: :ok),
           {:ok, zip} <- zip(folder, folder <> "-windows-x64.zip"),
           {:ok, installer} <- build_installer(app, folder, opts[:scope], tools, opts[:sign]) do
        {:ok, %{folder: folder, zip: zip, installer: installer}}
      end
    after
      File.rm_rf(build)
    end
  end

  defp temporary(name) do
    name = "#{name}-#{System.pid()}-#{System.unique_integer([:positive])}"
    Path.join(System.tmp_dir!(), name)
  end

  @doc "What is wrong with the options of `package/3`, as sentences."
  @spec option_problems(keyword()) :: [String.t()]
  def option_problems(opts) do
    for {:error, sentence} <- [if(opts[:sign], do: check_command(opts[:sign]), else: :ok)],
        do: sentence
  end

  @doc """
  The programs that `package/3` needs with these options and doesn't find, as sentences that say
  how to get them.
  """
  @spec tool_problems(keyword()) :: [String.t()]
  def tool_problems(opts) do
    tools = Keyword.get(opts, :tools, %{})
    # `mix release` copies this one.
    erl =
      Path.join([:code.root_dir(), "erts-#{:erlang.system_info(:version)}", "bin/erl.exe"])

    unsigning = if File.regular?(erl) and signature(erl) != :none, do: [:signtool], else: []

    # An empty command is a problem of the options.
    signer = opts |> Keyword.get(:sign) |> List.wrap() |> Enum.take(1) |> Enum.map(&find_signer/1)

    found =
      Enum.map([:cargo, :rcedit, :iscc] ++ unsigning, &find_tool(&1, tools)) ++
        [vc_runtime(tools) | signer]

    for {:error, sentence} <- found, do: sentence
  end

  defp running_program(app, folder, erts),
    do: Path.join([folder, "erts-" <> erts, "bin", app.otp_app <> ".exe"])

  @doc """
  Fills `folder` with what a Windows user gets: the release without its debug files, set up for
  an app with a window, the launcher named after the app, its icon, the licence notices, and the
  VC++ runtime. `warn` is as for `package/3`.

  `launcher` is what `build_launcher/3` returned and `crt` what `vc_runtime/1` did. An earlier
  stage of this app in `folder` is replaced; a folder with anything else in it is refused.
  """
  @spec stage(App.t(), Path.t(), Path.t(), Path.t(), (String.t() -> any())) ::
          :ok | {:error, String.t()}
  def stage(%App{} = app, folder, launcher, crt, warn \\ &Logger.warning/1) do
    runtime = Enum.map(@crt, &Path.join(crt, &1))

    with {:ok, erts} <- check(app, folder),
         :ok <- check_files([launcher | runtime]),
         version_dir = Path.join("releases", app.version),
         elixir_bat = Path.join(version_dir, "elixir.bat"),
         {:ok, patched} <-
           Files.elixir_bat(app, File.read!(Path.join(app.release_dir, elixir_bat))),
         :ok <- copy_release(app, folder) do
      NativeLibrary.drop_spare(folder)
      folder |> files() |> Files.unwanted() |> Enum.each(&File.rm!(Path.join(folder, &1)))

      erts_bin = Path.join([folder, "erts-" <> erts, "bin"])
      File.cp!(Path.join(erts_bin, "erl.exe"), running_program(app, folder, erts))
      # Beside the emulator, where it and the libraries it loads find them on a machine that
      # never had the redistributable installed. Microsoft's licence allows it.
      Enum.each(runtime, &File.cp!(&1, Path.join(erts_bin, Path.basename(&1))))

      env_bat = Path.join([folder, version_dir, "env.bat"])
      File.write!(env_bat, Files.env_bat(app, File.read!(env_bat)))
      File.write!(Path.join(folder, elixir_bat), patched)
      File.cp!(launcher, Path.join(folder, Files.file_name(app) <> ".exe"))
      File.cp!(icon(app), Path.join(folder, Files.file_name(app) <> ".ico"))

      with :ok <- Notices.write(app.release_dir, Path.join(folder, Notices.file_name()), warn),
           do: check_path_lengths(app, folder)
    end
  end

  defp icon(app), do: Path.join(app.icons_dir, "icon.ico")

  # Everything that can be known before anything is written.
  defp check(app, folder) do
    with :ok <- Files.check(app),
         {:ok, erts} <- check_release(app),
         :ok <- check_files([icon(app)]),
         :ok <- check_folder(app, folder),
         :ok <- check_links(app.release_dir, [real_path(app.release_dir)], real_path(folder)) do
      {:ok, erts}
    end
  end

  defp copy_release(app, folder) do
    File.rm_rf!(folder)
    File.mkdir_p!(folder)
    # First, so that a copy that is cut short is known for ours and can be replaced.
    File.write!(Path.join(folder, "launcher.cfg"), Files.launcher_config(app))

    # Links are followed, so that nothing done to the copy reaches back into the release.
    case File.cp_r(app.release_dir, folder, dereference_symlinks: true) do
      {:ok, _copied} -> :ok
      {:error, reason, path} -> {:error, "Can't copy #{path}: #{:file.format_error(reason)}."}
    end
  end

  defp check_release(%App{release_dir: release, otp_app: otp_app, version: version}) do
    with {:ok, erts, release_version} <- start_erl(release),
         :ok <- check_version(release_version, version),
         erts_bin = Path.join([release, "erts-" <> erts, "bin"]),
         :ok <- check_windows(Path.join(erts_bin, "erl.exe")),
         :ok <-
           check_files([
             Path.join([release, "bin", otp_app <> ".bat"]),
             Path.join([release, "releases", version, "env.bat"]),
             Path.join([release, "releases", version, "elixir.bat"])
           ]) do
      if File.exists?(Path.join(erts_bin, otp_app <> ".exe")) do
        {:error,
         "Erlang has a program called #{otp_app}.exe already. Give the release another name."}
      else
        {:ok, erts}
      end
    end
  end

  defp start_erl(release) do
    path = Path.join(release, "releases/start_erl.data")

    with {:ok, data} <- File.read(path),
         [erts, version] <- String.split(data) do
      {:ok, erts, version}
    else
      _missing_or_odd -> {:error, "There is no release in #{release}: #{path} doesn't name one."}
    end
  end

  defp check_version(version, version), do: :ok

  defp check_version(release_version, version),
    do: {:error, "The release is version #{release_version}, not #{version}. Build it again."}

  defp check_windows(erl) do
    if File.regular?(erl),
      do: :ok,
      else:
        {:error, "This isn't a Windows release: it has no #{erl}. Run mix release on Windows."}
  end

  defp check_files(paths) do
    case Enum.reject(paths, &File.regular?/1) do
      [] -> :ok
      missing -> {:error, "Missing: #{Enum.join(missing, ", ")}."}
    end
  end

  # Copying follows links, and a link to a folder it is in, or to the copy, would be copied until
  # the disk is full. `above` is the folder and all it is in, as they are really called.
  defp check_links(folder, above, copy) do
    with {:ok, names} <- File.ls(folder) do
      Enum.find_value(names, :ok, fn name ->
        path = Path.join(folder, name)
        real = if File.dir?(path), do: real_path(path)

        cond do
          not File.exists?(path) ->
            {:error, "#{path} is a link that leads nowhere."}

          is_nil(real) ->
            nil

          real in above ->
            {:error, "#{path} is a link back to a folder it is in."}

          List.starts_with?(Path.split(copy), Path.split(real)) ->
            {:error, "#{path} is a link to where the package is made."}

          true ->
            with :ok <- check_links(path, [real | above], copy), do: nil
        end
      end)
    else
      {:error, reason} -> {:error, "Can't read #{folder}: #{:file.format_error(reason)}."}
    end
  end

  # What is there gets deleted, so it has to be this app's, and neither hold the release nor be in
  # it.
  defp check_folder(app, folder) do
    [folder_parts, release_parts] =
      for path <- [folder, app.release_dir],
          do: path |> real_path() |> String.downcase() |> Path.split()

    cond do
      List.starts_with?(folder_parts, release_parts) or
          List.starts_with?(release_parts, folder_parts) ->
        {:error,
         "#{folder} and the release in #{app.release_dir} overlap. Choose another folder."}

      File.ls(folder) in [{:error, :enoent}, {:ok, []}] or earlier_stage?(app, folder) ->
        :ok

      true ->
        {:error,
         "#{folder} holds something other than this app. Remove it, or choose another folder."}
    end
  end

  defp earlier_stage?(app, folder) do
    case File.read(Path.join(folder, "launcher.cfg")) do
      {:ok, config} -> Files.launcher_config_of?(app, config)
      {:error, _reason} -> false
    end
  end

  # `path` with its links followed as far as it exists. A link that leads nowhere, or round in a
  # circle, is left as it is.
  defp real_path(path) do
    [root | names] = path |> Path.expand() |> Path.split()

    Enum.reduce(names, root, fn name, above ->
      path = Path.join(above, name)

      case File.exists?(path) and File.read_link(path) do
        {:ok, target} -> target |> Path.expand(above) |> real_path()
        _not_a_link -> path
      end
    end)
  end

  # Neither Explorer nor Inno Setup can be relied on past 259 characters. Measured where the
  # installer puts the app for one user, with the longest user name Windows allows.
  defp check_path_lengths(app, folder) do
    base =
      "C:\\Users\\" <>
        String.duplicate("x", 20) <>
        "\\AppData\\Local\\Programs\\" <> Files.file_name(app) <> "\\"

    case Enum.filter(files(folder), &(utf16_length(base <> &1) > 259)) do
      [] -> :ok
      long -> {:error, "Too long a path for Windows once installed: #{Enum.join(long, ", ")}."}
    end
  end

  defp utf16_length(text), do: text |> utf16() |> byte_size() |> div(2)

  defp utf16(text), do: :unicode.characters_to_binary(text, :utf8, {:utf16, :little})

  defp files(folder, below \\ "") do
    folder
    |> Path.join(below)
    |> File.ls!()
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      path = Path.join(below, name)
      if File.dir?(Path.join(folder, path)), do: files(folder, path), else: [path]
    end)
  end

  @doc "Writes the files in `folder` to `zip`, without the folder itself, as Windows' own zips are."
  @spec zip(Path.t(), Path.t()) :: {:ok, Path.t()} | {:error, String.t()}
  def zip(folder, zip) do
    names = folder |> files() |> Enum.map(&String.to_charlist/1)

    case :zip.create(String.to_charlist(zip), names, cwd: String.to_charlist(folder)) do
      {:ok, _zip} -> {:ok, zip}
      {:error, reason} -> {:error, "Can't write #{zip}: #{inspect(reason)}."}
    end
  end

  # --- Tools ---

  @doc """
  Builds the launcher, with the app's icon and version in it, in `target_dir`. On Windows only:
  other systems have no compiler for its resources.
  """
  @spec build_launcher(App.t(), Path.t(), tools()) :: {:ok, Path.t()} | {:error, String.t()}
  def build_launcher(%App{} = app, target_dir, tools \\ %{}) do
    target_dir = Path.expand(target_dir)
    launcher = Path.join(target_dir, "release/hob_launcher.exe")

    with {:ok, version} <- Files.version(app.version),
         {:ok, cargo} <- find_tool(:cargo, tools),
         env = [
           {"HOB_LAUNCHER_ICON", Path.expand(icon(app))},
           {"HOB_LAUNCHER_NAME", app.name},
           {"HOB_LAUNCHER_PUBLISHER", app.publisher},
           {"HOB_LAUNCHER_VERSION", version},
           # The C runtime is linked in: the package has its DLLs beside the emulator, where the
           # launcher doesn't look. Here and not in a .cargo/config.toml, which cargo ignores as
           # soon as the environment has either of these.
           {"RUSTFLAGS", "-C target-feature=+crt-static"},
           {"CARGO_ENCODED_RUSTFLAGS", nil}
         ],
         source = Application.app_dir(:hob_dev, "priv/windows_launcher"),
         args = ["build", "--release", "--locked", "--target-dir", target_dir],
         :ok <- produce(launcher, cargo, args, cd: source, env: env) do
      {:ok, launcher}
    end
  end

  @doc "The folder with the VC++ runtime DLLs that Visual Studio's Build Tools come with."
  @spec vc_runtime(tools()) :: {:ok, Path.t()} | {:error, String.t()}
  def vc_runtime(tools \\ %{}) do
    pattern = "VC\\Redist\\MSVC\\*\\x64\\Microsoft.VC14*.CRT"

    with {:ok, vswhere} <- find_tool(:vswhere, tools),
         {:ok, output} <- run(vswhere, ["-latest", "-products", "*", "-find", pattern]) do
      case String.split(output, ~r/\R/, trim: true) do
        [] -> {:error, "Visual Studio has no VC++ runtime. #{hint(:vswhere)}."}
        folders -> {:ok, List.last(folders)}
      end
    end
  end

  @doc """
  Gives the staged copy of `erl.exe` the app's icon, name and version. The app's window and
  taskbar button take their icon from it, and Task Manager and the firewall the name.
  """
  @spec brand(App.t(), Path.t(), tools()) :: :ok | {:error, String.t()}
  def brand(%App{} = app, folder, tools \\ %{}) do
    with {:ok, version} <- Files.version(app.version),
         {:ok, erts, _version} <- start_erl(folder),
         program = running_program(app, folder, erts),
         {:ok, rcedit} <- find_tool(:rcedit, tools),
         :ok <- unsign(program, tools),
         icon = Path.join(folder, Files.file_name(app) <> ".ico"),
         strings = [
           {"FileDescription", app.name},
           {"ProductName", app.name},
           {"CompanyName", app.publisher},
           {"InternalName", app.otp_app},
           {"OriginalFilename", app.otp_app <> ".exe"}
         ],
         args =
           [program, "--set-icon", icon] ++
             ["--set-file-version", version, "--set-product-version", version] ++
             Enum.flat_map(strings, fn {name, value} -> ["--set-version-string", name, value] end),
         {:ok, _output} <- run(rcedit, args) do
      if String.contains?(File.read!(program), utf16(app.name)),
        do: :ok,
        else: {:error, "rcedit reported success, but #{program} doesn't carry the app's name."}
    end
  end

  # erl.exe may come signed by who built Erlang. rcedit would leave the signature's entry
  # pointing past the end of the file: a damaged program, which signtool refuses to sign, and
  # which the Store refuses inside a package.
  defp unsign(program, tools) do
    if signature(program) == :none do
      :ok
    else
      with {:ok, signtool} <- find_tool(:signtool, tools),
           {:ok, _output} <- run(signtool, ["remove", "/s", program]) do
        if signature(program) == :none,
          do: :ok,
          else: {:error, "signtool reported success, but #{program} is still signed."}
      end
    end
  end

  @doc """
  Makes `<name>-Setup.exe` beside `folder`, which `stage/4` filled. With `sign`, a command as for
  `package/3`, the installer is signed, and the uninstaller it brings.
  """
  @spec build_installer(App.t(), Path.t(), :user | :machine, tools(), [String.t()] | nil) ::
          {:ok, Path.t()} | {:error, String.t()}
  def build_installer(%App{} = app, folder, scope, tools \\ %{}, sign \\ nil) do
    folder = Path.expand(folder)
    output_dir = Path.dirname(folder)
    script = Path.join(output_dir, "installer.iss")
    installer = Path.join(output_dir, Files.file_name(app) <> "-Setup.exe")
    # Of its own, as somebody may keep signed uninstallers beside the script.
    uninstaller_dir = if sign, do: temporary("hob-uninstaller")

    try do
      with :ok <- Files.check(app),
           {:ok, iscc} <- find_tool(:iscc, tools),
           :ok <- File.write!(script, Files.inno_script(app, folder, scope, uninstaller_dir)),
           :ok <- if(sign, do: sign_uninstaller(iscc, script, uninstaller_dir, sign), else: :ok),
           :ok <- produce(installer, iscc, ["/Q", script]),
           :ok <- if(sign, do: sign(installer, sign), else: :ok) do
        {:ok, installer}
      end
    after
      if uninstaller_dir, do: File.rm_rf(uninstaller_dir)
    end
  end

  # Inno Setup stops at the uninstaller, leaves it in `dir`, and takes it from there the next time, if it
  # is signed. It could also run the command itself, but in a folder of its own and with other
  # rules for quotes.
  defp sign_uninstaller(iscc, script, dir, command) do
    File.mkdir_p!(dir)
    stopped = run(iscc, ["/Q", script])

    case File.ls!(dir) do
      [uninstaller] ->
        sign(Path.join(dir, uninstaller), command)

      [] ->
        with {:ok, output} <- stopped,
             do: {:error, "#{iscc} left no uninstaller to sign:\n#{output}"}
    end
  end

  @doc """
  Runs `command` to sign a file or several, as the option of `package/3` describes it. No shell is
  involved. Programs and libraries have to be signed afterwards.
  """
  @spec sign(Path.t() | [Path.t()], [String.t()]) :: :ok | {:error, String.t()}
  def sign(files, command) do
    files = List.wrap(files)

    with :ok <- check_command(command),
         [program | args] = command,
         {:ok, program} <- find_signer(program),
         # Before the command, which could leave something else in their place.
         programs = Enum.filter(files, &program?/1),
         :ok <- run_each(program, signing_calls(program, args, files)) do
      case Enum.reject(programs, &signed?/1) do
        [] -> :ok
        left -> {:error, "#{program} reported success, but not signed: #{Enum.join(left, ", ")}."}
      end
    end
  end

  defp run_each(program, calls) do
    Enum.find_value(calls, :ok, fn args ->
      with {:ok, _output} <- run(program, args), do: nil
    end)
  end

  # Windows takes 32,767 characters in a command.
  @longest_command 32_000

  defp signing_calls(program, args, files) do
    case Enum.split_with(args, &(&1 == "{files}")) do
      {[], _args} ->
        for file <- files, do: Enum.map(args, &String.replace(&1, "{file}", file))

      {places, others} ->
        left = @longest_command - Enum.sum_by([program | others], &argument_length/1)

        for some <- batches(files, div(left, length(places))),
            do: Enum.flat_map(args, &if(&1 == "{files}", do: some, else: [&1]))
    end
  end

  # One at least in each, however long.
  defp batches(files, longest) do
    Enum.chunk_while(
      files,
      {[], 0},
      fn file, {some, length} ->
        own = argument_length(file)

        if some != [] and length + own > longest,
          do: {:cont, Enum.reverse(some), {[file], own}},
          else: {:cont, {[file | some], length + own}}
      end,
      fn
        {[], _length} -> {:cont, nil}
        {some, _length} -> {:cont, Enum.reverse(some), nil}
      end
    )
  end

  # With a space, quotes around it, and a backslash before each that needs one.
  defp argument_length(argument),
    do: utf16_length(argument) + length(:binary.matches(argument, ["\"", "\\"])) + 3

  # Without the command, which can hold a password.
  defp check_command(command) do
    args = Enum.drop(command, 1)

    if "{files}" in args or Enum.any?(args, &String.contains?(&1, "{file}")),
      do: :ok,
      else: {:error, "The signing command has no {file}, which stands for the file to sign."}
  end

  defp find_signer(program) do
    case System.find_executable(program) do
      nil -> {:error, "The signing command #{program} was not found."}
      found -> {:ok, found}
    end
  end

  # What is signed already, by Microsoft or whoever built Erlang, keeps that signature.
  defp unsigned(folder) do
    for name <- files(folder),
        file = Path.join(folder, name),
        program?(file) and not signed?(file),
        do: file
  end

  # By its first bytes, as Windows goes by them: a library can be called .dll, .node or .pyd.
  defp program?(file), do: File.open!(file, [:read, :binary], &IO.binread(&1, 2)) == "MZ"

  defp signed?(program), do: signature(program) == :whole

  # What a program's header says of a signature: the fifth entry of the data directory, which comes
  # after 96 bytes in a 32-bit header and after 112 in a 64-bit one. It points at the signature in
  # the file, which begins with its own length; in a file that was cut off there is none.
  defp signature(program) do
    image = File.read!(program)

    with <<"MZ", _dos::binary-58, start::little-32, _rest::binary>> <- image,
         <<_::binary-size(^start), "PE", 0, 0, _coff::binary-20, header::binary>> <- image,
         <<magic::little-16, _::binary>> when magic in [0x10B, 0x20B] <- header,
         before = if(magic == 0x20B, do: 112, else: 96) + 4 * 8,
         <<_::binary-size(^before), at::little-32, size::little-32, _::binary>> when size > 0 <-
           header do
      case image do
        <<_::binary-size(^at), entry::binary-size(^size), _::binary>> -> whole(entry)
        _cut_off -> :damaged
      end
    else
      _not_signed -> :none
    end
  end

  defp whole(<<length::little-32, _::binary>> = entry) when length in 9..byte_size(entry)//1,
    do: :whole

  defp whole(_entry), do: :damaged

  # The file a tool makes is what counts, and one from an earlier run doesn't.
  defp produce(file, tool, args, opts \\ []) do
    File.rm(file)

    with {:ok, output} <- run(tool, args, opts) do
      if File.regular?(file),
        do: :ok,
        else: {:error, "#{tool} reported success, but made no #{file}:\n#{output}"}
    end
  end

  defp run(tool, args, opts \\ []) do
    case System.cmd(tool, args, [stderr_to_stdout: true] ++ opts) do
      {output, 0} -> {:ok, output}
      {output, status} -> {:error, "#{tool} failed with #{status}:\n#{output}"}
    end
  end

  defp find_tool(tool, tools) do
    {program, places, hint} = Map.fetch!(@tools, tool)

    case tools do
      %{^tool => path} ->
        # Some run in another folder.
        path = Path.expand(path)

        if File.regular?(path),
          do: {:ok, path},
          else: {:error, "There is no #{program} at #{path}."}

      %{} ->
        case newest(places) || System.find_executable(program) do
          nil -> {:error, "#{program} not found. #{hint}."}
          path -> {:ok, path}
        end
    end
  end

  defp hint(tool), do: @tools |> Map.fetch!(tool) |> elem(2)

  # Several SDKs can be installed side by side; compared as numbers, 10.0.9 is before 10.0.26100.
  defp newest(places) do
    places
    |> Enum.flat_map(fn {variable, pattern} ->
      case System.get_env(variable) do
        nil -> []
        root -> root |> String.replace("\\", "/") |> Path.join(pattern) |> Path.wildcard()
      end
    end)
    |> Enum.max_by(
      fn path -> for [number] <- Regex.scan(~r/\d+/, path), do: String.to_integer(number) end,
      fn -> nil end
    )
  end
end
