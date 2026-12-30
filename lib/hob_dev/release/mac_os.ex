defmodule HobDev.Release.MacOS do
  @moduledoc """
  Makes a macOS app bundle from a finished `mix release`, and signs, notarizes and wraps it.

  `package/3` needs only `cp`, `chmod` and `pwd`. The rest runs Apple's tools and needs a Mac:
  `sign/4`, then `create_dmg/4` or `create_zip/2`, then `notarize/2` and `staple/1`.

  None of it has run on a Mac yet. `docs/release-macos.md` says what is checked, what isn't, and
  what is known to be weak about an app whose main program is a shell script.
  """

  alias HobDev.Release.{App, MachO}

  @type command :: {String.t(), [String.t()]}

  @typedoc """
  A document type the app opens. `:extensions` and `:content_types` (uniform type identifiers)
  say which files; macOS ignores the extensions when there are content types. `:role` is
  `"Viewer"` unless given, `:rank` is Apple's `LSHandlerRank`.
  """
  @type document_type :: %{
          required(:name) => String.t(),
          optional(:role) => String.t(),
          optional(:rank) => String.t(),
          optional(:extensions) => [String.t(), ...],
          optional(:content_types) => [String.t(), ...]
        }

  @typedoc """
  How to log in to Apple's notary service. A password is not among them: `notarytool` would take
  it as an argument, which any process on the Mac can read. Store it once with
  `xcrun notarytool store-credentials` and name the profile here. `:issuer` is left out for an
  individual API key.
  """
  @type notary_login ::
          {:keychain_profile, String.t()}
          | {:api_key,
             %{
               required(:key_path) => Path.t(),
               required(:key_id) => String.t(),
               optional(:issuer) => String.t()
             }}

  @type signing_step :: %{
          path: Path.t(),
          kind: :library | :executable | :bundle,
          entitlements?: boolean()
        }

  @type tool_error ::
          {:missing_tool, String.t(), String.t()}
          | {:command_failed, String.t(), non_neg_integer(), String.t()}

  @info_options [
    :build_version,
    :document_types,
    minimum_system_version: "13.0",
    usage_descriptions: %{}
  ]

  @document_type_keys [:name, :role, :rank, :extensions, :content_types]

  @beam_entitlements %{
    "com.apple.security.cs.allow-jit" =>
      "The BEAM's JIT writes machine code into MAP_JIT memory: always on Apple silicon, and as " <>
        "the second choice on Intel.",
    "com.apple.security.cs.allow-unsigned-executable-memory" =>
      "On Intel the JIT first maps the same memory twice, writable and executable, which " <>
        "MAP_JIT doesn't cover.",
    "com.apple.security.cs.disable-library-validation" =>
      "Lets the BEAM load a NIF, or a library a NIF needs, that isn't signed by the same team. " <>
        "With an ad-hoc signature there is no team, so every NIF is one."
  }

  @nested_bundles ~w(.app .appex .bundle .framework .xpc)

  # What erlexec runs: `beam.smp`, or `beam.emu` and the like when vm.args names a flavour.
  @emulator ~r"/erts-[^/]+/bin/beam(\.[^/]+)?\z"

  @hints %{
    "codesign" => "It comes with macOS.",
    "ditto" => "It comes with macOS.",
    "hdiutil" => "It comes with macOS.",
    "plutil" => "It comes with macOS.",
    "xcrun" => "Install Xcode, or its command line tools with `xcode-select --install`."
  }

  # ── File contents ──────────────────────────────────────────────────────────

  @doc """
  `name` as the file name of the bundle and its program: no path separators or control
  characters, no leading or trailing dots, spaces or hyphens, and short enough for a file name.
  A name with nothing left is `"App"`.
  """
  @spec safe_bundle_stem(String.t()) :: String.t()
  def safe_bundle_stem(name) do
    stem =
      name
      |> String.replace_invalid("-")
      |> String.replace(~r"[\p{C}\p{Zl}\p{Zp}/:]+"u, "-")
      |> trim_stem()
      |> shorten()
      |> trim_stem()

    if stem == "", do: "App", else: stem
  end

  defp trim_stem(name), do: String.replace(name, ~r/\A[.\-\s]+|[.\-\s]+\z/u, "")

  # A file name holds 255 bytes, and `.app` is added to this one.
  defp shorten(name) when byte_size(name) <= 251, do: name
  defp shorten(name), do: name |> String.slice(0..-2//1) |> shorten()

  @doc "Where everything in the bundle for `app` goes."
  @spec layout(App.t(), Path.t()) :: %{
          bundle: Path.t(),
          info_plist: Path.t(),
          launcher: Path.t(),
          resources: Path.t(),
          icon: Path.t(),
          release: Path.t()
        }
  def layout(%App{} = app, output_dir) do
    stem = safe_bundle_stem(app.name)
    bundle = Path.join(output_dir, stem <> ".app")
    resources = Path.join(bundle, "Contents/Resources")

    %{
      bundle: bundle,
      info_plist: Path.join(bundle, "Contents/Info.plist"),
      launcher: Path.join([bundle, "Contents/MacOS", stem]),
      resources: resources,
      icon: Path.join(resources, "icon.icns"),
      # Apple wants code in Contents/MacOS and Contents/Frameworks, but codesign takes any folder
      # there with a dot in its name (`stdlib-8.1`) for a broken bundle. In Resources it doesn't.
      release: Path.join(resources, "release")
    }
  end

  @doc """
  `Contents/Info.plist` for `app`. Raises `ArgumentError` for something macOS would misread.

    * `:minimum_system_version` - `"13.0"` unless given.
    * `:build_version` - `CFBundleVersion`, one to three numbers. Otherwise the app's version
      without its pre-release part, so give one to tell `1.0.0-rc.1` from `1.0.0`.
    * `:document_types` - a list of `t:document_type/0`.
    * `:usage_descriptions` - why the app wants each protected thing, by Apple's key:
      `%{"NSCameraUsageDescription" => "Scans pages."}`.

  `architectures` are the ones the release runs on. macOS can't read them from a launcher that is
  a script, and then runs the app under Rosetta, or asks to install it.
  """
  @spec info_plist(App.t(), keyword(), [MachO.arch()]) :: String.t()
  def info_plist(%App{} = app, options \\ [], architectures \\ []) do
    options = Keyword.validate!(options, @info_options)
    version = numeric_version(app.version)
    build_version = options[:build_version] || version
    require_numbers!(:build_version, build_version)
    require_numbers!(:minimum_system_version, options[:minimum_system_version])
    require_identifier!(app.identifier)

    usage =
      Enum.map(options[:usage_descriptions], fn {key, text} ->
        if key =~ ~r/\ANS\w+UsageDescription\z/,
          do: {key, text},
          else: raise(ArgumentError, "not a usage description key: #{inspect(key)}")
      end)

    plist(
      [
        {"CFBundleName", app.name},
        {"CFBundleDisplayName", app.name},
        {"CFBundleIdentifier", app.identifier},
        {"CFBundleVersion", build_version},
        {"CFBundleShortVersionString", version},
        {"CFBundleExecutable", safe_bundle_stem(app.name)},
        {"CFBundleIconFile", "icon"},
        {"CFBundlePackageType", "APPL"},
        {"LSMinimumSystemVersion", options[:minimum_system_version]},
        {"NSHighResolutionCapable", true}
      ] ++
        for(
          names = [_ | _] <- [architecture_names(architectures)],
          do: {"LSArchitecturePriority", names}
        ) ++
        for(
          types = [_ | _] <- [options[:document_types]],
          do: {"CFBundleDocumentTypes", Enum.map(types, &document_type/1)}
        ) ++ Enum.sort(usage)
    )
  end

  # Apple allows digits and dots only, in three numbers.
  defp numeric_version(version) do
    parsed = Version.parse!(version)
    "#{parsed.major}.#{parsed.minor}.#{parsed.patch}"
  end

  defp require_numbers!(option, value) do
    if not (is_binary(value) and value =~ ~r/\A[0-9]+(\.[0-9]+){0,2}\z/) do
      raise ArgumentError, "#{inspect(option)} must be one to three numbers: #{inspect(value)}"
    end
  end

  # The launcher also builds a path from it.
  defp require_identifier!(identifier) do
    if not (identifier =~ ~r/\A[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+\z/) do
      raise ArgumentError,
            "a bundle identifier has letters, digits, hyphens and dots: #{inspect(identifier)}"
    end
  end

  # Native first, so that an Apple silicon Mac doesn't translate a release that runs on both.
  defp architecture_names(architectures) do
    for arch <- [:arm64, :x86_64], arch in architectures, do: Atom.to_string(arch)
  end

  defp document_type(type) do
    unknown = Map.keys(type) -- @document_type_keys

    if unknown != [] or not (is_map_key(type, :extensions) or is_map_key(type, :content_types)) do
      raise ArgumentError,
            "a document type has a :name, and :extensions or :content_types: #{inspect(type)}"
    end

    extensions = for name <- Map.get(type, :extensions, []), do: String.trim_leading(name, ".")

    for {key, value} <- [
          {"CFBundleTypeName", type.name},
          {"CFBundleTypeRole", Map.get(type, :role, "Viewer")},
          {"LSHandlerRank", type[:rank]},
          {"CFBundleTypeExtensions", extensions},
          {"LSItemContentTypes", type[:content_types]}
        ],
        value not in [nil, []],
        do: {key, value}
  end

  @doc """
  The exceptions to the hardened runtime that the BEAM needs, each with its reason. Apple's
  notary service accepts only programs with the hardened runtime.
  """
  @spec beam_entitlements() :: %{String.t() => String.t()}
  def beam_entitlements, do: @beam_entitlements

  @doc """
  The entitlements file: the BEAM's, changed by `changes`. A usage description isn't enough for
  the camera or the microphone, which also need
  `%{"com.apple.security.device.camera" => true}` or `"com.apple.security.device.audio-input"`.
  """
  @spec entitlements_plist(%{String.t() => boolean() | String.t() | [String.t()]}) :: String.t()
  def entitlements_plist(changes \\ %{}) do
    @beam_entitlements
    |> Map.new(fn {key, _reason} -> {key, true} end)
    |> Map.merge(changes)
    |> Enum.sort()
    |> plist()
  end

  @doc """
  The program macOS starts, `Contents/MacOS/<name>`.

  It `exec`s, as do the release's scripts and `erlexec` after it, so the BEAM keeps the process
  macOS started. An installed app can't write beside itself and starts in `/`, which is why the
  release's temporary files and a crash dump get a folder of their own.
  """
  @spec launcher_script(App.t()) :: String.t()
  def launcher_script(%App{} = app) do
    require_identifier!(app.identifier)

    """
    #!/bin/sh
    set -eu
    here="$(CDPATH='' cd "$(dirname "$0")" && pwd)"
    # A desktop app has no node name, and starts no epmd.
    export RELEASE_DISTRIBUTION=none
    export RELEASE_TMP="${TMPDIR:-/tmp}/#{app.identifier}-$(id -u)"
    export ERL_CRASH_DUMP="$RELEASE_TMP/erl_crash.dump"
    # A release that reboots after its runtime configuration writes that, evaluated, there.
    (umask 077 && mkdir -p "$RELEASE_TMP")
    exec "$here/../Resources/release/bin/"#{sh_quote(app.otp_app)} start
    """
  end

  @doc "`value` as one word for `/bin/sh`."
  @spec sh_quote(String.t()) :: String.t()
  def sh_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  @doc "`value` as XML text, without the characters XML can't hold."
  @spec xml_escape(String.t()) :: String.t()
  def xml_escape(value) do
    value
    |> String.replace_invalid("")
    |> String.replace(
      ~r/[^\x{9}\x{A}\x{D}\x{20}-\x{D7FF}\x{E000}-\x{FFFD}\x{10000}-\x{10FFFF}]/u,
      ""
    )
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  # A dictionary is a list of pairs, so that keys keep their order.
  defp plist(pairs) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    #{plist_value(pairs, "")}
    </plist>
    """
  end

  defp plist_value([{_key, _value} | _rest] = pairs, indent) do
    inner = indent <> "  "

    entries =
      Enum.map_join(pairs, "\n", fn {key, value} ->
        "#{inner}<key>#{xml_escape(key)}</key>\n#{plist_value(value, inner)}"
      end)

    "#{indent}<dict>\n#{entries}\n#{indent}</dict>"
  end

  defp plist_value(items, indent) when is_list(items) do
    "#{indent}<array>\n#{Enum.map_join(items, "\n", &plist_value(&1, indent <> "  "))}\n#{indent}</array>"
  end

  defp plist_value(true, indent), do: "#{indent}<true/>"
  defp plist_value(false, indent), do: "#{indent}<false/>"

  defp plist_value(text, indent) when is_binary(text),
    do: "#{indent}<string>#{xml_escape(text)}</string>"

  # ── The bundle ─────────────────────────────────────────────────────────────

  @doc """
  Makes the unsigned bundle in `output_dir`, replacing an earlier one, and returns its path.
  Options are those of `info_plist/3`. `app.release_dir` is only read.
  """
  @spec package(App.t(), Path.t(), keyword()) ::
          {:ok, Path.t()}
          | {:error,
             {:missing_file, Path.t()}
             | {:overlapping_folders, Path.t(), Path.t()}
             | {:broken_links, [Path.t()]}
             | tool_error()}
  def package(%App{} = app, output_dir, options \\ []) do
    icon = Path.join(app.icons_dir, "icon.icns")
    launcher = launcher_script(app)
    # Raises for a bad option before anything is written.
    _plist = info_plist(app, options)

    with :ok <- require_file(Path.join([app.release_dir, "bin", app.otp_app])),
         :ok <- require_file(icon),
         :ok <- File.mkdir_p!(output_dir),
         {:ok, output_dir} <- real_path(output_dir),
         paths = layout(app, output_dir),
         :ok <- keep_apart(app, output_dir, paths.bundle),
         File.rm_rf!(paths.bundle),
         File.mkdir_p!(Path.dirname(paths.launcher)),
         File.mkdir_p!(paths.release),
         # `/.` copies what a release_dir that is a symlink points to. Copying the link itself
         # would make what follows change the caller's release.
         {:ok, _output} <- run("cp", ["-RP", Path.join(app.release_dir, "."), paths.release]),
         :ok <- drop_unshipped(paths.release),
         :ok <- require_whole_links(paths.bundle) do
      File.cp!(icon, paths.icon)
      File.write!(paths.launcher, launcher)
      File.chmod!(paths.launcher, 0o755)
      File.write!(paths.info_plist, info_plist(app, options, emulator_arches(paths.release)))

      # The release was built under the developer's umask, but runs for every user of the Mac.
      with {:ok, _output} <- run("chmod", ["-R", "u=rwX,go=rX", paths.bundle]),
           do: {:ok, paths.bundle}
    end
  end

  defp require_file(path),
    do: if(File.regular?(path), do: :ok, else: {:error, {:missing_file, path}})

  defp real_path(dir) do
    with {:ok, output} <- run("pwd", ["-P"], cd: dir),
         do: {:ok, String.trim_trailing(output, "\n")}
  end

  # Replacing the bundle would delete a release or icon inside it, and a bundle inside the release
  # would be copied into itself.
  defp keep_apart(app, output_dir, bundle) do
    with {:ok, release_dir} <- real_path(app.release_dir),
         {:ok, icons_dir} <- real_path(app.icons_dir) do
      Enum.find_value(
        [{release_dir, bundle}, {icons_dir, bundle}, {output_dir, release_dir}],
        :ok,
        fn {inner, outer} ->
          if inside?(inner, outer), do: {:error, {:overlapping_folders, inner, outer}}
        end
      )
    end
  end

  defp inside?(path, dir), do: List.starts_with?(Path.split(path), Path.split(dir))

  defp drop_unshipped(release) do
    files = for {path, :regular} <- walk(release), do: Path.relative_to(path, release)
    files |> unshipped() |> Enum.each(&File.rm!(Path.join(release, &1)))
    # Left by running the release where it was built: logs, and configuration evaluated there. The
    # launcher gives the installed app another folder.
    File.rm_rf!(Path.join(release, "tmp"))
    :ok
  end

  @doc """
  Which of a release's `files`, relative to it, an installed app has no use for:

    * crash dumps from running the release where it was built;
    * debug and instrumented emulators. The interpreter, `beam.emu`, stays: `vm.args` can ask
      for it;
    * of GPUI's native libraries, the inspector builds, and the plain `gpui_nif.so` Rustler
      leaves beside the variant that is loaded, but only where a production variant remains.
  """
  @spec unshipped([Path.t()]) :: [Path.t()]
  def unshipped(files) do
    production_dirs =
      for file <- files, production_nif?(file), uniq: true, do: Path.dirname(file)

    Enum.filter(files, fn file ->
      file in ["erl_crash.dump", "bin/erl_crash.dump"] or
        file =~ ~r"\Aerts-[^/]+/bin/beam\.(asan|debug|lcnt|valgrind)\.[^/]+\z" or
        (Path.dirname(file) in production_dirs and
           (inspector_nif?(file) or Path.basename(file) == "gpui_nif.so"))
    end)
  end

  @native_dir "\\Alib/gpui_native-[^/]+/priv/native/"

  # A source build is `gpui_nif_vanilla.so`; a downloaded one ends in `--vanilla.so`.
  defp production_nif?(file) do
    file =~ ~r"#{@native_dir}(gpui_nif_|libgpui_nif-)[^/]+\.so\z" and not inspector_nif?(file)
  end

  defp inspector_nif?(file),
    do: file =~ ~r"#{@native_dir}(gpui_nif_|libgpui_nif-)[^/]*-inspect\.so\z"

  defp require_whole_links(bundle) do
    case broken_links(bundle) do
      [] -> :ok
      links -> {:error, {:broken_links, links}}
    end
  end

  @doc """
  The symlinks in `bundle` that `codesign --strict` refuses: those that lead nowhere, or out of
  the bundle to anything but macOS's own files, or into it by an absolute path.
  """
  @spec broken_links(Path.t()) :: [Path.t()]
  def broken_links(bundle) do
    for {path, :symlink} <- walk(bundle),
        not File.exists?(path) or not (system_link?(path) or stays_inside?(path, bundle)),
        do: path
  end

  defp system_link?(link),
    do: link |> File.read_link!() |> String.starts_with?(["/System/", "/Library/"])

  # Follows the links on the way, unlike comparing expanded paths.
  defp stays_inside?(link, bundle),
    do: link |> Path.relative_to(bundle) |> Path.safe_relative(bundle) != :error

  defp emulator_arches(release) do
    for {path, :regular} <- walk(release),
        path =~ @emulator,
        {:ok, info} <- [MachO.inspect_file(path)],
        arch <- info.arches,
        uniq: true,
        do: arch
  end

  # Everything below `dir` with its type, without following symlinks.
  defp walk(dir) do
    dir
    |> File.ls!()
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      path = Path.join(dir, name)

      case File.lstat!(path).type do
        :directory -> [{path, :directory} | walk(path)]
        type -> [{path, type}]
      end
    end)
  end

  # ── Signing ────────────────────────────────────────────────────────────────

  @doc """
  The order to sign in: whatever is inside something comes before it, and the app comes last.

  `code` are the Mach-O files with their type, `nested` the bundles inside `bundle`. Among
  neighbours, libraries come first and programs last. The emulator gets the entitlements: they
  belong to the program a process runs, and `beam.smp` is what `erlexec` replaces itself with.
  So does the app, for the checks macOS makes against the app a process belongs to. Libraries
  and other programs get none.
  """
  @spec signing_order(Path.t(), [{Path.t(), MachO.file_type()}], [Path.t()]) :: [signing_step()]
  def signing_order(bundle, code, nested \\ []) do
    files =
      Enum.map(code, fn
        {path, :executable} -> %{path: path, kind: :executable, entitlements?: path =~ @emulator}
        {path, _library} -> %{path: path, kind: :library, entitlements?: false}
      end)

    bundles = Enum.map(nested, &%{path: &1, kind: :bundle, entitlements?: false})
    app = %{path: bundle, kind: :bundle, entitlements?: true}

    Enum.sort_by([app | files ++ bundles], fn step ->
      rank = %{library: 0, bundle: 1, executable: 2}[step.kind]
      {-length(Path.split(step.path)), rank, step.path}
    end)
  end

  @doc """
  The command that signs one step. `identity` is a certificate's name, or `"-"` for an ad-hoc
  signature, which only this Mac trusts.

  Never with `--deep`, which would give every file the same entitlements.
  """
  @spec codesign_command(signing_step(), App.t(), String.t(), Path.t()) :: command()
  def codesign_command(step, %App{} = app, identity, entitlements_file) do
    {"codesign",
     ["--force", "--sign", identity] ++
       timestamp(identity) ++
       if(step.kind == :library, do: [], else: ["--options", "runtime"]) ++
       if(step.entitlements?, do: ["--entitlements", entitlements_file], else: []) ++
       if(step.kind == :bundle, do: [], else: ["--identifier", code_identifier(app, step.path)]) ++
       [step.path]}
  end

  # The notary service asks for Apple's timestamp. An ad-hoc signature has nowhere to put one.
  defp timestamp("-"), do: []
  defp timestamp(_identity), do: ["--timestamp"]

  # A bundle's identifier comes from its Info.plist. Without one here, every app's emulator would
  # be plain "beam" to macOS's privacy settings.
  defp code_identifier(app, path),
    do: "#{app.identifier}.#{String.replace(Path.basename(path), ~r/[^A-Za-z0-9.-]+/, "-")}"

  @doc """
  Signs `bundle`, made from `app` by `package/3`, from the inside out, and has `codesign` verify
  the result. Returns what was signed, in order. `entitlements` changes the BEAM's, as for
  `entitlements_plist/1`.
  """
  @spec sign(App.t(), Path.t(), String.t(), map()) ::
          {:ok, [Path.t()]} | {:error, {:no_emulator, Path.t()} | tool_error()}
  def sign(%App{} = app, bundle, identity, entitlements \\ %{}) do
    bundle = Path.expand(bundle)

    with {:ok, _path} <- find_tool("codesign"),
         {:ok, steps} <- signing_steps(bundle) do
      in_temporary_dir(fn dir ->
        file = Path.join(dir, "entitlements.plist")
        File.write!(file, entitlements_plist(entitlements))

        with :ok <- each_ok(steps, &codesign(codesign_command(&1, app, identity, file))),
             :ok <- codesign({"codesign", ["--verify", "--deep", "--strict", bundle]}),
             do: {:ok, Enum.map(steps, & &1.path)}
      end)
    end
  end

  defp signing_steps(bundle) do
    entries = walk(bundle)

    code =
      for {path, :regular} <- entries,
          {:ok, info} <- [MachO.inspect_file(path)],
          MachO.signable?(info),
          do: {path, info.file_type}

    # A folder that is only named like a bundle can't be signed; the code in it still is.
    nested =
      for {path, :directory} <- entries,
          Path.extname(path) in @nested_bundles,
          info_plist = nested_info_plist(path),
          do: {path, info_plist}

    with {:ok, mains} <- main_programs(nested) do
      # Signing a bundle signs its main program, and signing the program would sign the bundle,
      # too early for its neighbours.
      code = Enum.reject(code, fn {path, _type} -> path in mains end)
      steps = signing_order(bundle, code, Enum.map(nested, &elem(&1, 0)))

      # Without this, a release built on Linux would be signed and pass verification.
      if Enum.any?(steps, &(&1.kind == :executable and &1.entitlements?)),
        do: {:ok, steps},
        else: {:error, {:no_emulator, bundle}}
    end
  end

  defp nested_info_plist(bundle) do
    ~w(Contents/Info.plist Resources/Info.plist Info.plist)
    |> Enum.map(&Path.join(bundle, &1))
    |> Enum.find(&File.regular?/1)
  end

  defp main_programs(nested) do
    Enum.reduce_while(nested, {:ok, []}, fn {bundle, info_plist}, {:ok, mains} ->
      dir = Path.join(bundle, "Contents/MacOS")

      # A framework has no such folder, and code beside its library is no obstacle to signing it.
      if File.dir?(dir) do
        case run("plutil", ["-extract", "CFBundleExecutable", "raw", "-o", "-", info_plist]) do
          {:ok, name} -> {:cont, {:ok, [Path.join(dir, String.trim(name)) | mains]}}
          error -> {:halt, error}
        end
      else
        {:cont, {:ok, mains}}
      end
    end)
  end

  defp codesign({"codesign", args}) do
    with {:ok, _output} <- run("codesign", args), do: :ok
  end

  defp each_ok(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # ── Distribution ───────────────────────────────────────────────────────────

  @doc """
  Puts the signed `bundle` in a disk image beside a link to `/Applications`, and signs the image.
  """
  @spec create_dmg(App.t(), Path.t(), Path.t(), String.t()) ::
          {:ok, Path.t()} | {:error, tool_error()}
  def create_dmg(%App{} = app, bundle, dmg, identity) do
    dmg = Path.expand(dmg)

    in_temporary_dir(fn dir ->
      File.ln_s!("/Applications", Path.join(dir, "Applications"))

      with {:ok, _output} <- run("ditto", [bundle, Path.join(dir, Path.basename(bundle))]),
           {:ok, _output} <- run_command(dmg_command(app, dir, dmg)),
           :ok <-
             codesign(
               {"codesign",
                ["--force", "--sign", identity] ++
                  timestamp(identity) ++ ["--identifier", app.identifier <> ".dmg", dmg]}
             ),
           :ok <- codesign({"codesign", ["--verify", "--strict", dmg]}),
           do: {:ok, dmg}
    end)
  end

  @doc "The command that makes a compressed, read-only disk image of `dir`."
  @spec dmg_command(App.t(), Path.t(), Path.t()) :: command()
  def dmg_command(%App{} = app, dir, dmg) do
    {"hdiutil",
     ["create", "-volname", safe_bundle_stem(app.name), "-srcfolder", dir] ++
       ["-format", "UDZO", "-ov", dmg]}
  end

  @doc "Puts `bundle` in a `.zip`."
  @spec create_zip(Path.t(), Path.t()) :: {:ok, Path.t()} | {:error, tool_error()}
  def create_zip(bundle, zip) do
    zip = Path.expand(zip)
    with {:ok, _output} <- run_command(zip_command(bundle, zip)), do: {:ok, zip}
  end

  @doc "The command that zips `bundle`. Apple's tool, because `zip` follows symlinks."
  @spec zip_command(Path.t(), Path.t()) :: command()
  def zip_command(bundle, zip), do: {"ditto", ["-c", "-k", "--keepParent", bundle, zip]}

  @doc """
  Sends a `.dmg` or `.zip` to Apple's notary service, waits, and returns the submission's id once
  Apple has accepted it. After `:not_accepted`, `xcrun notarytool log <id>` says why.
  """
  @spec notarize(Path.t(), notary_login()) ::
          {:ok, String.t()}
          | {:error, {:not_accepted, map()} | {:unreadable_answer, String.t()} | tool_error()}
  def notarize(artifact, login) do
    # Not the exit status: `--wait` succeeds when the answer has come, whatever it is.
    # Its error output goes to the terminal; mixed into the answer it would spoil the JSON.
    {tool, args} = notary_command(artifact, login)

    with {:ok, output} <- run(tool, args, stderr_to_stdout: false) do
      case JSON.decode(output) do
        {:ok, %{"status" => "Accepted", "id" => id}} -> {:ok, id}
        {:ok, %{"status" => _other} = answer} -> {:error, {:not_accepted, answer}}
        _unreadable -> {:error, {:unreadable_answer, output}}
      end
    end
  end

  @doc "The command that submits `artifact` and waits for the answer as JSON."
  @spec notary_command(Path.t(), notary_login()) :: command()
  def notary_command(artifact, login) do
    {"xcrun",
     ["notarytool", "submit", artifact] ++
       login_args(login) ++ ["--wait", "--output-format", "json"]}
  end

  defp login_args({:keychain_profile, profile}), do: ["--keychain-profile", profile]

  defp login_args({:api_key, %{key_path: key_path, key_id: key_id} = key}) do
    ["--key", key_path, "--key-id", key_id] ++
      if(key[:issuer], do: ["--issuer", key.issuer], else: [])
  end

  @doc """
  Attaches Apple's ticket to a notarized `.app` or `.dmg`, so that it opens on a Mac that is
  offline, and checks that it is there. A `.zip` can't hold one: staple the app, then zip it
  again.
  """
  @spec staple(Path.t()) :: :ok | {:error, tool_error()}
  def staple(artifact) do
    each_ok(["staple", "validate"], fn action ->
      with {:ok, _output} <- run_command(stapler_command(action, artifact)), do: :ok
    end)
  end

  @doc "The `stapler` command for `action`, `\"staple\"` or `\"validate\"`."
  @spec stapler_command(String.t(), Path.t()) :: command()
  def stapler_command(action, artifact), do: {"xcrun", ["stapler", action, artifact]}

  # ── Tools ──────────────────────────────────────────────────────────────────

  defp run_command({tool, args}), do: run(tool, args)

  # Errors name the tool but not its arguments, which say how to log in to the notary service.
  defp run(tool, args, options \\ []) do
    with {:ok, path} <- find_tool(tool) do
      case System.cmd(path, args, Keyword.merge([stderr_to_stdout: true], options)) do
        {output, 0} -> {:ok, output}
        {output, status} -> {:error, {:command_failed, tool, status, output}}
      end
    end
  end

  defp find_tool(tool) do
    case System.find_executable(tool) do
      nil -> {:error, {:missing_tool, tool, Map.get(@hints, tool, "It is a standard tool.")}}
      path -> {:ok, path}
    end
  end

  defp in_temporary_dir(fun) do
    # The process id, because the integer is only unique within this VM.
    name = "hob-release-#{System.pid()}-#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), name)
    File.mkdir!(dir)

    try do
      fun.(dir)
    after
      File.rm_rf!(dir)
    end
  end
end
