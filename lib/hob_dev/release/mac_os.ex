defmodule HobDev.Release.MacOS do
  @moduledoc """
  Makes a macOS app bundle from a finished `mix release`, and signs, notarizes and wraps it.

  `package/3` needs only `cp`, `chmod`, `diff` and `pwd`. The rest runs Apple's tools and needs a Mac:
  `sign/4`, then `create_dmg/4` or `create_zip/2`, then `notarize/2` and `staple/1`.

  `docs/release-macos.md` says what has been checked on a Mac and what hasn't.

  What can go wrong comes back as `{:error, sentence}`, to be shown to the person as it is.
  """

  require Logger

  alias HobDev.Release.{App, MachO, NativeLibrary, Notices, XML}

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

  # The other programs Erlang looks for beside the emulator and nowhere else. Without
  # inet_gethost, the first name lookup ends the app.
  @beside_emulator ~w(epmd erl_child_setup inet_gethost)

  @run_erlexec ~r/^exec "\$BINDIR\/erlexec"/m

  @from_apple "It comes with macOS, and this step needs a Mac."

  @hints %{
    "codesign" => @from_apple,
    "ditto" => @from_apple,
    "hdiutil" => @from_apple,
    "plutil" => @from_apple,
    "xcrun" => "Install Xcode, or its command line tools: xcode-select --install"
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
          notices: Path.t(),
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
      notices: Path.join(resources, Notices.file_name()),
      # Apple wants code in Contents/MacOS and Contents/Frameworks, but codesign takes any folder
      # there with a dot in its name (`stdlib-8.1`) for a broken bundle. In Resources it doesn't.
      # Only the emulator goes to Contents/MacOS: see `move_emulator/1`.
      release: Path.join(resources, "release")
    }
  end

  @doc """
  `Contents/Info.plist` for `app`, or a sentence about what macOS would misread.

    * `:minimum_system_version` - `"13.0"` unless given.
    * `:build_version` - `CFBundleVersion`, one to three numbers. Otherwise the app's version
      without its pre-release part, so give one to tell `1.0.0-rc.1` from `1.0.0`.
    * `:document_types` - a list of `t:document_type/0`.
    * `:usage_descriptions` - why the app wants each protected thing, by Apple's key:
      `%{"NSCameraUsageDescription" => "Scans pages."}`.

  `architectures` are the ones the release runs on. macOS can't read them from a launcher that is
  a script, and then runs the app under Rosetta, or asks to install it.
  """
  @spec info_plist(App.t(), keyword(), [MachO.arch()]) :: {:ok, String.t()} | {:error, String.t()}
  def info_plist(%App{} = app, options \\ [], architectures \\ []) do
    with {:ok, options} <- known_options(options),
         {:ok, version} <- numeric_version(app.version),
         :ok <- check_identifier(app.identifier),
         :ok <- options |> option_problems() |> each_ok(&{:error, &1}) do
      {:ok,
       plist(
         [
           {"CFBundleName", app.name},
           {"CFBundleDisplayName", app.name},
           {"CFBundleIdentifier", app.identifier},
           {"CFBundleVersion", options[:build_version] || version},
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
           ) ++ Enum.sort(options[:usage_descriptions])
       )}
    end
  end

  defp known_options(options) do
    with {:error, unknown} <- Keyword.validate(options, @info_options),
         do: {:error, "Unknown options for a Mac app: #{Enum.join(unknown, ", ")}."}
  end

  @doc "What macOS would misread in the values of `options`, those of `info_plist/3`."
  @spec option_problems(keyword()) :: [String.t()]
  def option_problems(options) do
    numbers =
      for name <- [:build_version, :minimum_system_version],
          value = options[name],
          do: check_numbers(name, value)

    checks =
      numbers ++
        Enum.map(options[:usage_descriptions] || %{}, &check_usage_description/1) ++
        Enum.map(options[:document_types] || [], &check_document_type/1)

    for {:error, sentence} <- checks, do: sentence
  end

  @doc "Every field of `app` that a Mac app can't have, with why."
  @spec problems(App.t()) :: [{atom(), String.t()}]
  def problems(%App{} = app) do
    checks = [
      name: check_free_name(safe_bundle_stem(app.name), ["beam.smp" | @beside_emulator]),
      identifier: check_identifier(app.identifier),
      version: numeric_version(app.version)
    ]

    for {field, {:error, sentence}} <- checks, do: {field, sentence}
  end

  @doc """
  What this Mac lacks for `package/3` and signing with `identity`, and for notarizing with `login`
  unless that is `nil`. It signs a small program and logs in to the notary service, because both
  otherwise fail only after the build.
  """
  @spec tool_problems(String.t(), notary_login() | nil) :: [String.t()]
  def tool_problems(identity, login) do
    tools =
      ~w(cp chmod diff pwd codesign ditto hdiutil plutil) ++ if(login, do: ["xcrun"], else: [])

    missing = for tool <- tools, {:error, sentence} <- [find_tool(tool)], do: sentence
    missing ++ identity_problems(identity) ++ login_problems(login)
  end

  defp identity_problems("-"), do: []

  # Only signing tells for sure: codesign also takes part of a certificate's name, unless that fits
  # several, its SHA-1, and names that the keychain has for a certificate.
  defp identity_problems(identity) do
    # Without codesign there is nothing to try, which is reported already.
    with {:ok, _path} <- find_tool("codesign"),
         {:error, sentence} <- try_signing(identity) do
      [
        "This Mac can't sign with #{inspect(identity)}. This lists the certificates it has: " <>
          "security find-identity -v -p codesigning\n" <> sentence
      ]
    else
      _signed_or_no_codesign -> []
    end
  end

  defp try_signing(identity) do
    erts = "erts-#{:erlang.system_info(:version)}"

    in_temporary_dir(System.tmp_dir!(), fn dir ->
      program = Path.join(dir, "erl_child_setup")
      File.cp!(Path.join([:code.root_dir(), erts, "bin/erl_child_setup"]), program)
      File.chmod!(program, 0o755)
      run("codesign", ["--force", "--sign", identity, program])
    end)
  end

  defp login_problems(nil), do: []

  defp login_problems(login) do
    # Without xcrun there is nothing to log in with, which is reported already.
    with {:ok, _path} <- find_tool("xcrun"),
         {:error, sentence} <- run("xcrun", ["notarytool", "history"] ++ login_args(login)) do
      [
        "Can't log in to Apple's notary service. xcrun notarytool store-credentials stores a " <>
          "login. " <> hide_key(sentence, login)
      ]
    else
      _logged_in_or_no_xcrun -> []
    end
  end

  # Apple allows digits and dots only, in three numbers.
  defp numeric_version(version) do
    case Version.parse(version) do
      {:ok, parsed} -> {:ok, "#{parsed.major}.#{parsed.minor}.#{parsed.patch}"}
      :error -> {:error, "The app's version must be like 1.2.3, not #{inspect(version)}."}
    end
  end

  defp check_numbers(option, value) do
    if is_binary(value) and value =~ ~r/\A[0-9]+(\.[0-9]+){0,2}\z/,
      do: :ok,
      else:
        {:error, "#{option} must be one to three numbers, like \"1.2\", not #{inspect(value)}."}
  end

  # The launcher also builds a path from it.
  defp check_identifier(identifier) do
    if identifier =~ ~r/\A[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+\z/,
      do: :ok,
      else:
        {:error,
         "macOS takes an app identifier like org.example.my-notes, with only letters, digits, " <>
           "hyphens and dots, not #{inspect(identifier)}."}
  end

  defp check_usage_description({key, _text}) do
    if key =~ ~r/\ANS\w+UsageDescription\z/,
      do: :ok,
      else: {:error, "Apple has no usage description called #{inspect(key)}."}
  end

  defp check_document_type(type) do
    kinds = extensions(type) ++ Map.get(type, :content_types, [])
    unknown = Map.keys(type) -- @document_type_keys

    wrong =
      cond do
        # Without its value, which can be anything.
        unknown != [] ->
          "This one has something else: #{Enum.map_join(unknown, ", ", &inspect/1)}."

        type[:name] in [nil, ""] or kinds == [] or "" in kinds ->
          "This one doesn't fit: #{inspect(type)}"

        true ->
          nil
      end

    if wrong,
      do:
        {:error,
         "A document type needs a :name, and :extensions or :content_types, and can have a " <>
           ":role and a :rank. #{wrong}"},
      else: :ok
  end

  defp extensions(type),
    do: for(name <- Map.get(type, :extensions, []), do: String.trim_leading(name, "."))

  # Native first, so that an Apple silicon Mac doesn't translate a release that runs on both.
  defp architecture_names(architectures) do
    for arch <- [:arm64, :x86_64], arch in architectures, do: Atom.to_string(arch)
  end

  defp document_type(type) do
    for {key, value} <- [
          {"CFBundleTypeName", type.name},
          {"CFBundleTypeRole", Map.get(type, :role, "Viewer")},
          {"LSHandlerRank", type[:rank]},
          {"CFBundleTypeExtensions", extensions(type)},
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
  @spec launcher_script(App.t()) :: {:ok, String.t()} | {:error, String.t()}
  def launcher_script(%App{} = app) do
    with :ok <- check_identifier(app.identifier) do
      {:ok,
       """
       #!/bin/sh
       set -e
       here="$(CDPATH='' cd "$(dirname "$0")" && pwd)"
       # A desktop app has no node name, and starts no epmd.
       export RELEASE_DISTRIBUTION=none
       export RELEASE_TMP="${TMPDIR:-/tmp}/#{app.identifier}-$(id -u)"
       export ERL_CRASH_DUMP="$RELEASE_TMP/erl_crash.dump"
       # A release that reboots after its runtime configuration writes that, evaluated, there.
       (umask 077 && mkdir -p "$RELEASE_TMP")
       exec "$here/../Resources/release/bin/"#{sh_quote(app.otp_app)} start
       """}
    end
  end

  @doc "`value` as one word for `/bin/sh`."
  @spec sh_quote(String.t()) :: String.t()
  def sh_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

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
        "#{inner}<key>#{XML.escape(key)}</key>\n#{plist_value(value, inner)}"
      end)

    "#{indent}<dict>\n#{entries}\n#{indent}</dict>"
  end

  defp plist_value(items, indent) when is_list(items) do
    "#{indent}<array>\n#{Enum.map_join(items, "\n", &plist_value(&1, indent <> "  "))}\n#{indent}</array>"
  end

  defp plist_value(true, indent), do: "#{indent}<true/>"
  defp plist_value(false, indent), do: "#{indent}<false/>"

  defp plist_value(text, indent) when is_binary(text),
    do: "#{indent}<string>#{XML.escape(text)}</string>"

  # ── The bundle ─────────────────────────────────────────────────────────────

  @doc """
  Makes the unsigned bundle in `output_dir` and returns its path. An earlier one is replaced once
  the new one is complete. `app.release_dir` is only read. Options are those of `info_plist/3`, and:

    * `:warn` - a function that is called with each sentence about what the licence notices in the
      bundle lack. They are logged as warnings unless given.
  """
  @spec package(App.t(), Path.t(), keyword()) :: {:ok, Path.t()} | {:error, String.t()}
  def package(%App{} = app, output_dir, options \\ []) do
    {warn, options} = Keyword.pop(options, :warn, &Logger.warning/1)
    output_dir = Path.expand(output_dir)
    bundle = layout(app, output_dir).bundle

    # The property list only to check its input before anything is written.
    with {:ok, _plist} <- info_plist(app, options),
         :ok <- check_input(app),
         :ok <- keep_apart(app, output_dir, bundle),
         :ok <- make_folder(output_dir) do
      # Beside the bundle, so that putting it in place is a rename.
      in_temporary_dir(output_dir, fn dir ->
        paths = layout(app, dir)

        with :ok <- assemble(app, paths, options, warn),
             :ok <- put_in_place(paths.bundle, bundle, Path.join(dir, "replaced")),
             do: {:ok, bundle}
      end)
    end
  end

  defp make_folder(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, "Can't make the folder #{dir}: #{:file.format_error(reason)}."}
    end
  end

  # Only renames, so that neither bundle is ever there in part. Deleting the old one first could
  # stop halfway, at a file that belongs to root for example, and leave none that works.
  defp put_in_place(new, bundle, aside) do
    case File.rename(bundle, aside) do
      :ok ->
        with {:error, _sentence} = error <- move(new, bundle) do
          File.rename!(aside, bundle)
          error
        end

      {:error, :enoent} ->
        move(new, bundle)

      {:error, reason} ->
        {:error, "Can't replace #{bundle}: #{:file.format_error(reason)}."}
    end
  end

  defp move(new, bundle) do
    with {:error, reason} <- File.rename(new, bundle),
         do: {:error, "Can't put the app at #{bundle}: #{:file.format_error(reason)}."}
  end

  defp check_input(app) do
    program = Path.join([app.release_dir, "bin", app.otp_app])

    cond do
      not File.regular?(program) ->
        {:error,
         "There is no release at #{app.release_dir}: #{program} is missing. Run mix release."}

      not File.regular?(icon(app)) ->
        {:error, "There is no icon at #{icon(app)}. mix hob.icon --platforms makes one."}

      true ->
        :ok
    end
  end

  defp icon(app), do: Path.join(app.icons_dir, "icon.icns")

  defp assemble(app, paths, options, warn) do
    File.mkdir_p!(Path.dirname(paths.launcher))
    File.mkdir_p!(paths.release)
    File.cp!(icon(app), paths.icon)

    # `/.` copies what a release_dir that is a symlink points to. Copying the link itself would
    # make what follows change the caller's release.
    with {:ok, launcher} <- launcher_script(app),
         :ok <- run_quietly("cp", ["-RP", Path.join(app.release_dir, "."), paths.release]),
         {:ok, plist} <- info_plist(app, options, emulator_arches(paths.release)),
         :ok <- File.write!(paths.info_plist, plist),
         :ok <- File.write!(paths.launcher, launcher),
         :ok <- File.chmod!(paths.launcher, 0o755),
         # The release was built under the developer's umask, but runs for every user of the Mac.
         :ok <- run_quietly("chmod", ["-R", "u=rwX,go=rX", paths.bundle]),
         :ok <- relink_frameworks(paths.release),
         :ok <- drop_unshipped(paths.release),
         :ok <- move_emulator(paths),
         :ok <- Notices.write(app.release_dir, paths.notices, warn),
         :ok <- File.chmod!(paths.notices, 0o644) do
      case broken_links(paths.bundle) do
        [] ->
          :ok

        links ->
          {:error,
           "macOS doesn't accept symlinks that lead nowhere or out of the app: " <>
             Enum.map_join(links, ", ", &in_release(&1, app, paths))}
      end
    end
  end

  # A framework names its current version, and what is in it, with symlinks. `mix release` copies an
  # app's priv with copies in their place, which codesign takes for a broken framework.
  defp relink_frameworks(dir) do
    if Path.extname(dir) == ".framework", do: relink(dir)

    for name <- File.ls!(dir),
        path = Path.join(dir, name),
        File.lstat!(path).type == :directory,
        do: relink_frameworks(path)

    :ok
  end

  defp relink(framework) do
    current = Path.join(framework, "Versions/Current")

    with {:ok, %{type: :directory}} <- File.lstat(current),
         versions = File.ls!(Path.dirname(current)) -- ["Current"],
         version when is_binary(version) <-
           Enum.find(versions, &same?(Path.join([framework, "Versions", &1]), current)),
         do: replace_with_link(current, version)

    if match?({:ok, %{type: :symlink}}, File.lstat(current)) do
      for name <- File.ls!(framework) -- ["Versions"],
          path = Path.join(framework, name),
          File.lstat!(path).type != :symlink,
          same?(path, Path.join(current, name)),
          do: replace_with_link(path, Path.join("Versions/Current", name))
    end
  end

  # Only a copy may go, so nothing is lost if the framework was put together differently.
  defp same?(path, other) do
    {_output, status} = System.cmd("diff", ["-rq", path, other], stderr_to_stdout: true)
    status == 0
  end

  defp replace_with_link(path, target) do
    File.rm_rf!(path)
    File.ln_s!(target, path)
  end

  # A process belongs to an app, for macOS, only if the path of the program it runs is in the app's
  # Contents/MacOS. The launcher's own place there is lost when it `exec`s the emulator, and a
  # symlink doesn't count.
  defp move_emulator(paths) do
    with {:ok, bin} <- erlang_programs(paths.release),
         moving =
           for(
             name <- File.ls!(bin),
             name in @beside_emulator or Path.join(bin, name) =~ @emulator,
             do: name
           ),
         :ok <- check_free_name(Path.basename(paths.launcher), moving) do
      for name <- moving,
          do: File.rename!(Path.join(bin, name), Path.join(Path.dirname(paths.launcher), name))

      point_erl_at_emulator(Path.join(bin, "erl"))
    end
  end

  defp erlang_programs(release) do
    versions =
      for "erts-" <> _version = dir <- File.ls!(release),
          File.regular?(Path.join([release, dir, "bin/erl"])),
          do: dir

    case versions do
      [erts] ->
        {:ok, Path.join([release, erts, "bin"])}

      [] ->
        {:error, "The release has no Erlang in it. Run mix release with include_erts on."}

      several ->
        {:error,
         "The release has more than one Erlang in it: #{several |> Enum.sort() |> Enum.join(", ")}. " <>
           "Delete the release and run mix release again."}
    end
  end

  # Without regard to case, as on a Mac's disk.
  defp check_free_name(launcher, programs) do
    if String.downcase(launcher) in programs,
      do:
        {:error,
         "A Mac app can't be called #{launcher}, because Erlang has a program of that name. " <>
           "Choose another name."},
      else: :ok
  end

  # `erl` tells erlexec and the emulator where Erlang's programs are, in BINDIR. The ones that
  # stay, such as heart, are found through PATH.
  defp point_erl_at_emulator(erl) do
    script = File.read!(erl)

    if script =~ @run_erlexec do
      File.write!(
        erl,
        String.replace(script, @run_erlexec, """
        PATH="$BINDIR:$PATH"
        export PATH
        erlexec="$BINDIR/erlexec"
        BINDIR="$(cd "$BINDIR/../../../../MacOS" && pwd -P)"
        exec "$erlexec"\
        """)
      )
    else
      {:error,
       "The release's erl script doesn't start Erlang in the way hob_dev knows, so macOS " <>
         "wouldn't know which app it is. This hob_dev may be too old for your Elixir."}
    end
  end

  # Where the caller can mend it, rather than in the copy, which is gone by then.
  defp in_release(link, app, paths),
    do: Path.join(app.release_dir, Path.relative_to(link, paths.release))

  # Replacing the bundle would delete a release or icon inside it, and a bundle inside the release
  # would be copied into itself.
  defp keep_apart(app, output_dir, bundle) do
    # A bundle that is a symlink holds nothing: only the link would be replaced.
    bundle_id = file_id(bundle, &File.lstat/1)
    release_id = file_id(app.release_dir)

    Enum.find_value(
      [
        {app.release_dir, bundle, bundle_id},
        {app.icons_dir, bundle, bundle_id},
        {output_dir, app.release_dir, release_id}
      ],
      :ok,
      fn {inner, outer, outer_id} ->
        if outer_id && inside?(inner, outer_id),
          do: {:error, "#{inner} is inside #{outer}. Choose another folder for the app."}
      end
    )
  end

  # Compares the folders and not their names, which a Mac's disk usually takes in any case.
  defp inside?(path, outer_id),
    do: path |> real_parents() |> Enum.any?(&(file_id(&1) == outer_id))

  # `path` and what it is in, without symlinks. What doesn't exist yet is left out.
  defp real_parents(path) do
    existing = path |> Path.expand() |> parents() |> Enum.find(&File.dir?/1)
    {real, 0} = System.cmd("pwd", ["-P"], cd: existing)
    real |> String.trim_trailing("\n") |> parents()
  end

  defp parents("/"), do: ["/"]
  defp parents(path), do: [path | path |> Path.dirname() |> parents()]

  defp file_id(path, stat \\ &File.stat/1) do
    case stat.(path) do
      {:ok, stat} -> {stat.major_device, stat.inode}
      {:error, _reason} -> nil
    end
  end

  defp drop_unshipped(release) do
    NativeLibrary.drop_spare(release)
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
    * the plain `hob_nif.so` that Rustler leaves where a source build of hob puts
      `hob_nif_<variant>.so`, which is the one it loads.

  Of several variants all stay, the inspector's too: the names don't show which one a release loads.
  `HobDev.Release.NativeLibrary` asks the release, and leaves only that one.
  """
  @spec unshipped([Path.t()]) :: [Path.t()]
  def unshipped(files) do
    source_builds =
      for file <- files,
          file =~ ~r"\Alib/hob_native-[^/]+/priv/native/hob_nif_[^/]+\.so\z",
          uniq: true,
          do: Path.join(Path.dirname(file), "hob_nif.so")

    Enum.filter(files, fn file ->
      file in ["erl_crash.dump", "bin/erl_crash.dump"] or file in source_builds or
        file =~ ~r"\Aerts-[^/]+/bin/beam\.(asan|debug|lcnt|valgrind)\.[^/]+\z"
    end)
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
        {path, :executable} ->
          %{path: path, kind: :executable, entitlements?: emulator?(path, bundle)}

        {path, _library} ->
          %{path: path, kind: :library, entitlements?: false}
      end)

    bundles = Enum.map(nested, &%{path: &1, kind: :bundle, entitlements?: false})
    app = %{path: bundle, kind: :bundle, entitlements?: true}

    Enum.sort_by([app | files ++ bundles], fn step ->
      rank = %{library: 0, bundle: 1, executable: 2}[step.kind]
      {-length(Path.split(step.path)), rank, step.path}
    end)
  end

  # Where `move_emulator/1` puts it.
  defp emulator?(path, bundle) do
    Path.dirname(path) == Path.join(bundle, "Contents/MacOS") and
      Path.basename(path) =~ ~r/\Abeam(\..+)?\z/
  end

  # Never with `--deep`, which would give every file the same entitlements.
  defp codesign(step, app, identity, entitlements_file) do
    run_quietly(
      "codesign",
      ["--force", "--sign", identity] ++
        timestamp(identity) ++
        if(step.kind == :library, do: [], else: ["--options", "runtime"]) ++
        if(step.entitlements?, do: ["--entitlements", entitlements_file], else: []) ++
        if(step.kind == :bundle, do: [], else: ["--identifier", code_identifier(app, step.path)]) ++
        [step.path]
    )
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
  the result. Returns what was signed, in order.

  `identity` is a certificate's name, or `"-"` for an ad-hoc signature, which only this Mac trusts.
  `entitlements` changes the BEAM's, as for `entitlements_plist/1`.
  """
  @spec sign(App.t(), Path.t(), String.t(), map()) ::
          {:ok, [Path.t()]} | {:error, String.t()}
  def sign(%App{} = app, bundle, identity, entitlements \\ %{}) do
    bundle = Path.expand(bundle)

    with {:ok, _path} <- find_tool("codesign"),
         :ok <- check_bundle(bundle),
         {:ok, steps} <- signing_steps(bundle) do
      in_temporary_dir(System.tmp_dir!(), fn dir ->
        file = Path.join(dir, "entitlements.plist")
        File.write!(file, entitlements_plist(entitlements))

        # `--deep` doesn't look at the signatures of programs in Contents/Resources, the emulator's
        # among them: to the app they are files like any other. So each is verified by itself.
        with :ok <- each_ok(steps, &codesign(&1, app, identity, file)),
             :ok <- each_ok(steps, &run_quietly("codesign", ["--verify", "--strict", &1.path])),
             :ok <- run_quietly("codesign", ["--verify", "--deep", "--strict", bundle]),
             do: {:ok, Enum.map(steps, & &1.path)}
      end)
    end
  end

  defp check_bundle(bundle) do
    if File.dir?(bundle), do: :ok, else: {:error, "There is no app at #{bundle}."}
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

    with {:ok, mains} <- main_code(nested) do
      # Signing a bundle signs its main program or library, and signing that would sign the
      # bundle, too early for what is beside it.
      code = Enum.reject(code, fn {path, _type} -> file_id(path) in mains end)
      steps = signing_order(bundle, code, Enum.map(nested, &elem(&1, 0)))

      # Without this, a release built on Linux would be signed and pass verification.
      if Enum.any?(steps, &(&1.kind == :executable and &1.entitlements?)),
        do: {:ok, steps},
        else:
          {:error,
           "#{bundle} holds no Erlang for macOS. Run mix release on a Mac, with include_erts on."}
    end
  end

  defp nested_info_plist(bundle) do
    ~w(Contents/Info.plist Resources/Info.plist Info.plist)
    |> Enum.map(&Path.join(bundle, &1))
    |> Enum.find(&File.regular?/1)
  end

  # By file, because a framework's Info.plist leads to its library through symlinks.
  defp main_code(nested) do
    Enum.reduce_while(nested, {:ok, []}, fn {bundle, info_plist}, {:ok, mains} ->
      case ~w(Contents/MacOS Versions/Current)
           |> Enum.map(&Path.join(bundle, &1))
           |> Enum.find(&File.dir?/1) do
        # Nothing to run, such as a bundle of pictures.
        nil ->
          {:cont, {:ok, mains}}

        dir ->
          case run("plutil", ["-extract", "CFBundleExecutable", "raw", "-o", "-", info_plist]) do
            {:ok, name} ->
              main = Path.join(dir, String.trim(name))
              {:cont, {:ok, [file_id(main) | mains]}}

            error ->
              {:halt, error}
          end
      end
    end)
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
          {:ok, Path.t()} | {:error, String.t()}
  def create_dmg(%App{} = app, bundle, dmg, identity) do
    in_temporary_dir(System.tmp_dir!(), fn dir ->
      File.ln_s!("/Applications", Path.join(dir, "Applications"))
      image = ["-volname", safe_bundle_stem(app.name), "-srcfolder", dir, "-format", "UDZO"]
      signature = ["--force", "--sign", identity] ++ timestamp(identity)

      with :ok <- run_quietly("ditto", [bundle, Path.join(dir, Path.basename(bundle))]),
           :ok <- run_quietly("hdiutil", ["create"] ++ image ++ ["-ov", dmg]),
           :ok <-
             run_quietly("codesign", signature ++ ["--identifier", app.identifier <> ".dmg", dmg]),
           :ok <- run_quietly("codesign", ["--verify", "--strict", dmg]),
           do: {:ok, dmg}
    end)
  end

  @doc "Puts `bundle` in a `.zip`."
  @spec create_zip(Path.t(), Path.t()) :: {:ok, Path.t()} | {:error, String.t()}
  def create_zip(bundle, zip) do
    # Apple's tool, because `zip` follows symlinks.
    with :ok <- run_quietly("ditto", ["-c", "-k", "--keepParent", bundle, zip]), do: {:ok, zip}
  end

  @doc """
  Sends a `.dmg` or `.zip` to Apple's notary service, waits, and returns the submission's id once
  Apple has accepted it.
  """
  @spec notarize(Path.t(), notary_login()) :: {:ok, String.t()} | {:error, String.t()}
  def notarize(artifact, login) do
    with {:error, sentence} <- submit(artifact, login), do: {:error, hide_key(sentence, login)}
  end

  defp submit(artifact, login) do
    args =
      ["notarytool", "submit", artifact] ++
        login_args(login) ++ ["--wait", "--output-format", "json"]

    # Its error output goes to the terminal; mixed into the answer it would spoil the JSON.
    with {:ok, output} <- run("xcrun", args, stderr_to_stdout: false) do
      # Not the exit status: `--wait` succeeds when the answer has come, whatever it is.
      case JSON.decode(output) do
        {:ok, %{"status" => "Accepted", "id" => id}} ->
          {:ok, id}

        {:ok, %{"status" => status, "id" => id}} ->
          {:error,
           "Apple didn't accept #{artifact}: #{status}. To see why, run " <>
             "xcrun notarytool log #{id} with the same login."}

        _unreadable ->
          {:error, "notarytool gave an answer that can't be read:\n#{String.trim(output)}"}
      end
    end
  end

  # notarytool may repeat what it was given.
  defp hide_key(sentence, {:keychain_profile, _name}), do: sentence

  defp hide_key(sentence, {:api_key, key}) do
    values = for {_name, value} <- key, value not in [nil, ""], do: value
    String.replace(sentence, values, "(hidden)")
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
  @spec staple(Path.t()) :: :ok | {:error, String.t()}
  def staple(artifact) do
    each_ok(["staple", "validate"], &run_quietly("xcrun", ["stapler", &1, artifact]))
  end

  # ── Tools ──────────────────────────────────────────────────────────────────

  defp run_quietly(tool, args) do
    with {:ok, _output} <- run(tool, args), do: :ok
  end

  # Errors name the tool but not its arguments, which say how to log in to the notary service.
  defp run(tool, args, options \\ []) do
    with {:ok, path} <- find_tool(tool) do
      case System.cmd(path, args, Keyword.merge([stderr_to_stdout: true], options)) do
        {output, 0} -> {:ok, output}
        {output, status} -> {:error, failure(tool, status, String.trim(output))}
      end
    end
  end

  defp failure(tool, status, ""), do: "#{tool} failed (exit #{status})."
  defp failure(tool, status, output), do: "#{tool} failed (exit #{status}):\n#{output}"

  defp find_tool(tool) do
    case System.find_executable(tool) do
      nil ->
        {:error,
         "#{tool} not found. #{Map.get(@hints, tool, "It is part of the system: check PATH.")}"}

      path ->
        {:ok, path}
    end
  end

  defp in_temporary_dir(parent, fun) do
    # The process id, because the integer is only unique within this VM.
    name = "hob-release-#{System.pid()}-#{System.unique_integer([:positive])}"
    dir = Path.join(parent, name)
    File.mkdir!(dir)

    try do
      fun.(dir)
    after
      # Raising here would hide what `fun` found, or turn its success into a failure.
      with {:error, _reason, _file} <- File.rm_rf(dir),
           {:error, reason, file} <- rm_read_only(dir) do
        Logger.warning("#{dir} is left over: can't delete #{file}: #{:file.format_error(reason)}")
      end
    end
  end

  # A release can hold folders nobody may write to, and so can its copy.
  defp rm_read_only(dir) do
    System.cmd("chmod", ["-R", "u+rwX", dir], stderr_to_stdout: true)
    File.rm_rf(dir)
  end
end
