defmodule HobDev.Release.MacOS do
  @moduledoc """
  Builds a macOS `.app` bundle from a `HobDev.Release.App` and a finished `mix release`,
  computes Hardened Runtime entitlements and inside-out signing order, and constructs the
  `codesign`, `notarytool`, `stapler`, `hdiutil` and `ditto` command lines.

  File contents and command lines are pure functions. Only `package/3`, `clean_release!/1`,
  `discover_mach_o/1`, `sign/3`, `notarize/3`, `staple/2`, `create_dmg/3` and `create_zip/3`
  touch the filesystem or run external tools.
  """

  alias HobDev.Release.{App, MachO}

  @type command :: {String.t(), [String.t()]}

  @type notary_auth ::
          {:keychain_profile, String.t()}
          | {:api_key, %{key_path: String.t(), key_id: String.t(), issuer: String.t()}}
          | {:apple_id, %{apple_id: String.t(), team_id: String.t(), password: String.t()}}

  @type document_type :: %{
          required(:name) => String.t(),
          optional(:role) => String.t(),
          optional(:content_types) => [String.t()],
          optional(:extensions) => [String.t()],
          optional(:handler_rank) => String.t(),
          optional(:icon_file) => String.t()
        }

  @type signing_step :: %{
          path: Path.t(),
          kind: :library | :executable | :nested_bundle | :app_bundle,
          entitlements: boolean()
        }

  @type tool_error :: {:missing_tool, String.t(), String.t()}

  @default_minimum_system_version "13.0"

  @stray_artifacts [
    "release.out.log",
    "release.err.log",
    "bin/erl_crash.dump",
    "erl_crash.dump",
    ".DS_Store"
  ]

  @nested_bundle_extensions [".framework", ".xpc", ".appex", ".bundle", ".app"]

  @usage_key_aliases %{
    apple_events: "NSAppleEventsUsageDescription",
    bluetooth: "NSBluetoothAlwaysUsageDescription",
    calendars: "NSCalendarsUsageDescription",
    camera: "NSCameraUsageDescription",
    contacts: "NSContactsUsageDescription",
    desktop_folder: "NSDesktopFolderUsageDescription",
    documents_folder: "NSDocumentsFolderUsageDescription",
    downloads_folder: "NSDownloadsFolderUsageDescription",
    local_network: "NSLocalNetworkUsageDescription",
    location: "NSLocationWhenInUseUsageDescription",
    microphone: "NSMicrophoneUsageDescription",
    network_volumes: "NSNetworkVolumesUsageDescription",
    photos: "NSPhotoLibraryUsageDescription",
    removable_volumes: "NSRemovableVolumesUsageDescription"
  }

  @beam_entitlements [
    {
      "com.apple.security.cs.allow-jit",
      "Allows the BEAM JIT compiler (x86_64 and arm64) to allocate MAP_JIT writable/executable pages."
    },
    {
      "com.apple.security.cs.allow-unsigned-executable-memory",
      "Allows writable/executable memory outside MAP_JIT; keeps OTP runtimes running if a code path falls back outside MAP_JIT."
    },
    {
      "com.apple.security.cs.disable-library-validation",
      "Allows dlopen of bundled NIFs (.so) and dynamic libraries (.dylib) not signed by Apple or the same Team ID."
    }
  ]

  @tool_hints %{
    "codesign" =>
      "codesign ships with macOS Xcode Command Line Tools (`xcode-select --install`). On Linux, see rcodesign (apple-codesign) caveats in docs/release-macos.md.",
    "xcrun" =>
      "xcrun (notarytool, stapler) ships with macOS Xcode Command Line Tools (`xcode-select --install`).",
    "hdiutil" =>
      "hdiutil is built into macOS and has no drop-in equivalent in this packager on Linux.",
    "ditto" =>
      "ditto is built into macOS; plain `zip -r` breaks symlinks, permissions and extended attributes on signed .app bundles.",
    "spctl" => "spctl is built into macOS for local Gatekeeper assessment."
  }

  @doc """
  Sanitizes a display name into a single safe macOS bundle filename component (without `.app`).

  Replaces path separators (`/`, `:`), control characters and leading/trailing dots or spaces
  so a name can never escape the output directory or become `.` or `..`.
  """
  @spec safe_bundle_stem(String.t()) :: String.t()
  def safe_bundle_stem(name) when is_binary(name) do
    cleaned =
      name
      |> String.replace(~r/[\x00-\x1F\x7F\/:]+/u, "-")
      |> String.replace(~r/\.{2,}/, ".")
      |> String.replace(~r/^[.\-\s]+|[.\-\s]+$/u, "")

    if cleaned == "", do: "App", else: cleaned
  end

  @doc "The bundle layout paths under `output_dir` for `app`."
  @spec layout(App.t(), Path.t()) :: %{
          stem: String.t(),
          bundle: Path.t(),
          contents: Path.t(),
          macos: Path.t(),
          resources: Path.t(),
          release: Path.t(),
          info_plist: Path.t(),
          launcher: Path.t(),
          icon: Path.t()
        }
  def layout(%App{} = app, output_dir) do
    stem = safe_bundle_stem(app.name)
    bundle = Path.join(output_dir, stem <> ".app")
    contents = Path.join(bundle, "Contents")
    macos = Path.join(contents, "MacOS")
    resources = Path.join(contents, "Resources")

    %{
      stem: stem,
      bundle: bundle,
      contents: contents,
      macos: macos,
      resources: resources,
      release: Path.join(resources, "release"),
      info_plist: Path.join(contents, "Info.plist"),
      launcher: Path.join(macos, stem),
      icon: Path.join(resources, "icon.icns")
    }
  end

  @doc """
  Escapes a string for XML 1.0 text content inside a plist and drops characters that XML 1.0
  forbids (control bytes other than tab, LF and CR).
  """
  @spec xml_escape(String.t()) :: String.t()
  def xml_escape(value) when is_binary(value) do
    value
    |> strip_invalid_xml_chars()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end

  @doc "Quotes a single argument for POSIX `/bin/sh`."
  @spec sh_quote(String.t()) :: String.t()
  def sh_quote(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\\''") <> "'"
  end

  @doc "Renders a `{program, args}` command as a copy-pasteable POSIX shell line."
  @spec format_command(command()) :: String.t()
  def format_command({program, args}) do
    Enum.map_join([program | args], " ", &sh_quote/1)
  end

  @doc """
  Renders `Contents/Info.plist` for `app`.

  Options:
  - `:minimum_system_version` — string, default `#{@default_minimum_system_version}`.
  - `:build_version` — `CFBundleVersion`, defaults to `app.version`. Apple rejects uploads that
    reuse a build number.
  - `:category` — `LSApplicationCategoryType` UTI, e.g. `"public.app-category.productivity"`.
  - `:copyright` — `NSHumanReadableCopyright`.
  - `:document_types` — list of `t:document_type/0` maps for `CFBundleDocumentTypes`.
  - `:usage_descriptions` — map or keyword list of short atoms (e.g. `:camera`) or exact
    `"NS...UsageDescription"` keys to explanation strings.
  """
  @spec info_plist(App.t(), keyword()) :: String.t()
  def info_plist(%App{} = app, opts \\ []) do
    stem = safe_bundle_stem(app.name)
    build_version = Keyword.get(opts, :build_version, app.version)
    min_os = Keyword.get(opts, :minimum_system_version, @default_minimum_system_version)
    category = Keyword.get(opts, :category)
    copyright = Keyword.get(opts, :copyright)
    doc_types = Keyword.get(opts, :document_types, [])
    usage = Keyword.get(opts, :usage_descriptions, [])

    base_entries =
      [
        plist_kv("CFBundleName", app.name),
        plist_kv("CFBundleDisplayName", app.name),
        plist_kv("CFBundleIdentifier", app.identifier),
        plist_kv("CFBundleVersion", build_version),
        plist_kv("CFBundleShortVersionString", app.version),
        plist_kv("CFBundleExecutable", stem),
        plist_kv("CFBundleIconFile", "icon"),
        plist_kv("CFBundlePackageType", "APPL"),
        plist_kv("LSMinimumSystemVersion", min_os),
        plist_bool("NSHighResolutionCapable", true)
      ]
      |> maybe_append(category, &plist_kv("LSApplicationCategoryType", &1))
      |> maybe_append(copyright, &plist_kv("NSHumanReadableCopyright", &1))
      |> append_usage_descriptions(usage)
      |> append_document_types(doc_types)

    wrap_plist_dict(base_entries)
  end

  @doc "The default Hardened Runtime entitlements required by the BEAM, with explanations."
  @spec beam_entitlements() :: [{String.t(), String.t()}]
  def beam_entitlements, do: @beam_entitlements

  @doc """
  Returns the entitlement key/value list to embed in the plist.

  Options:
  - `:allow_dyld_environment_variables` — boolean, default `false`.
  - `:extra` — map or keyword list of additional entitlements (string or atom keys).
  """
  @spec entitlements(keyword()) :: [{String.t(), boolean() | String.t() | [String.t()]}]
  def entitlements(opts \\ []) do
    base = Enum.map(@beam_entitlements, fn {key, _reason} -> {key, true} end)

    with_dyld =
      if Keyword.get(opts, :allow_dyld_environment_variables, false) do
        base ++ [{"com.apple.security.cs.allow-dyld-environment-variables", true}]
      else
        base
      end

    extra =
      opts
      |> Keyword.get(:extra, [])
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Enum.sort_by(&elem(&1, 0))

    (with_dyld ++ extra)
    |> Map.new()
    |> Enum.sort_by(&elem(&1, 0))
  end

  @doc "Renders the Hardened Runtime entitlements XML plist."
  @spec entitlements_plist(keyword()) :: String.t()
  def entitlements_plist(opts \\ []) do
    entries =
      opts
      |> entitlements()
      |> Enum.map(fn {key, value} -> plist_entry(key, value) end)

    wrap_plist_dict(entries)
  end

  @doc """
  Renders the POSIX `/bin/sh` launcher written to `Contents/MacOS/<executable>`.

  Finder starts apps with `/` as the working directory and installed bundles in `/Applications`
  (or under App Translocation) are read-only, so `RELEASE_TMP` and `ERL_CRASH_DUMP` are pointed
  at a writable per-user directory before `exec`ing the release script.
  """
  @spec launcher_script(App.t()) :: String.t()
  def launcher_script(%App{} = app) do
    id_dir = safe_bundle_stem(app.identifier)
    otp_app = sh_quote(app.otp_app)

    """
    #!/bin/sh
    set -eu
    here="$(cd "$(dirname "$0")" && pwd)"
    export RELEASE_DISTRIBUTION=none
    export RELEASE_TMP="${TMPDIR:-/tmp}/#{id_dir}"
    export ERL_CRASH_DUMP="$RELEASE_TMP/erl_crash.dump"
    mkdir -p "$RELEASE_TMP"
    exec "$here/../Resources/release/bin/"#{otp_app} start "$@"
    """
  end

  @doc """
  Returns the inside-out signing order for `bundle_path` given discovered `{path, info}` pairs
  for Mach-O files inside it.

  Libraries (`.dylib`, `.so`, Mach-O bundles) are signed before executables, deeper paths
  before shallower ones, nested bundles (`.framework`, `.xpc`, `.appex`, `.bundle`, `.app`)
  after their contents, and the outer `.app` bundle last. `beam.smp` and the outer `.app`
  bundle receive the BEAM Hardened Runtime entitlements; nested libraries do not.
  """
  @spec signing_order(Path.t(), [{Path.t(), MachO.info()}], [Path.t()]) :: [signing_step()]
  def signing_order(bundle_path, mach_o_entries, nested_bundles \\ []) do
    normalized_root = Path.expand(bundle_path)

    file_steps =
      mach_o_entries
      |> Enum.filter(fn {_path, info} -> MachO.signable?(info) end)
      |> Enum.map(fn {path, info} ->
        expanded = Path.expand(path)
        kind = if info.file_type == :executable, do: :executable, else: :library

        %{
          path: expanded,
          kind: kind,
          entitlements: kind == :executable and needs_beam_entitlements?(expanded)
        }
      end)
      |> Enum.sort_by(&file_sort_key(&1, normalized_root))
      |> Enum.uniq_by(& &1.path)

    bundle_steps =
      nested_bundles
      |> Enum.map(&Path.expand/1)
      |> Enum.reject(&(&1 == normalized_root))
      |> Enum.uniq()
      |> Enum.sort_by(&{-path_depth(&1, normalized_root), &1})
      |> Enum.map(&%{path: &1, kind: :nested_bundle, entitlements: false})

    file_steps ++
      bundle_steps ++ [%{path: normalized_root, kind: :app_bundle, entitlements: true}]
  end

  @doc """
  Builds the `codesign` command line for one path.

  Pass `identity: "-"` for ad-hoc local signing; `--timestamp` is omitted there because
  `codesign` rejects timestamping ad-hoc signatures. Never adds `--deep` by default: nested
  code must be signed inside-out first.
  """
  @spec codesign_command(Path.t(), String.t(), keyword()) :: command()
  def codesign_command(path, identity, opts \\ []) do
    timestamp = Keyword.get(opts, :timestamp, identity != "-")
    entitlements_path = Keyword.get(opts, :entitlements)

    args =
      ["--force", "--options", "runtime"]
      |> maybe_append(timestamp, fn _ -> "--timestamp" end)
      |> maybe_append_list(entitlements_path, &["--entitlements", &1])
      |> Kernel.++(["--sign", identity, path])

    {"codesign", args}
  end

  @doc "Builds the strict verification command for a signed `.app` bundle."
  @spec verify_command(Path.t()) :: command()
  def verify_command(bundle_path) do
    {"codesign", ["--verify", "--deep", "--strict", "--verbose=2", bundle_path]}
  end

  @doc "Builds the Gatekeeper assessment command for a signed `.app` bundle."
  @spec gatekeeper_command(Path.t()) :: command()
  def gatekeeper_command(bundle_path) do
    {"spctl", ["--assess", "--type", "exec", "--verbose=4", bundle_path]}
  end

  @doc """
  Builds the `hdiutil` command line to create a compressed read-only `.dmg` from `source_dir`.
  """
  @spec dmg_command(Path.t(), Path.t(), keyword()) :: command()
  def dmg_command(source_dir, dmg_path, opts \\ []) do
    volume_name = Keyword.get(opts, :volume_name, Path.basename(dmg_path, ".dmg"))

    {"hdiutil",
     [
       "create",
       "-volname",
       volume_name,
       "-srcfolder",
       source_dir,
       "-ov",
       "-format",
       "UDZO",
       dmg_path
     ]}
  end

  @doc """
  Builds the `ditto` command line for a notarization/distribution `.zip`.

  Uses `ditto` rather than `zip -r` so symlinks, executable bits and extended attributes on
  signed bundles survive intact.
  """
  @spec zip_command(Path.t(), Path.t()) :: command()
  def zip_command(bundle_path, zip_path) do
    {"ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", bundle_path, zip_path]}
  end

  @doc """
  Builds the `xcrun notarytool submit` command line for `artifact_path` (`.zip` or `.dmg`).
  """
  @spec notary_submit_command(Path.t(), notary_auth(), keyword()) :: command()
  def notary_submit_command(artifact_path, auth, opts \\ []) do
    wait = Keyword.get(opts, :wait, true)

    args =
      ["notarytool", "submit", artifact_path] ++
        notary_auth_args(auth) ++
        if(wait, do: ["--wait"], else: [])

    {"xcrun", args}
  end

  @doc """
  Builds the `xcrun stapler staple` command line.

  Apple only supports stapling `.app`, `.dmg` and `.pkg`; `.zip` archives return an error.
  """
  @spec stapler_command(Path.t()) ::
          {:ok, command()} | {:error, {:cannot_staple, :zip, String.t()}}
  def stapler_command(artifact_path) do
    if String.downcase(Path.extname(artifact_path)) == ".zip" do
      {:error,
       {:cannot_staple, :zip,
        "Apple cannot staple notarization tickets to .zip files. Staple the .app before zipping, or distribute a .dmg."}}
    else
      {:ok, {"xcrun", ["stapler", "staple", artifact_path]}}
    end
  end

  @doc "Checks whether `tool` is on `PATH`, returning install guidance when missing."
  @spec check_tool(String.t(), (String.t() -> String.t() | nil)) :: :ok | {:error, tool_error()}
  def check_tool(tool, finder \\ &System.find_executable/1) do
    if finder.(tool) do
      :ok
    else
      hint = Map.get(@tool_hints, tool, "Install #{tool} and ensure it is on PATH.")
      {:error, {:missing_tool, tool, hint}}
    end
  end

  @doc """
  Walks `bundle_path` and returns `{mach_o_entries, nested_bundles}` by reading file headers
  with `HobDev.Release.MachO.inspect_file/1`.
  """
  @spec discover_mach_o(Path.t()) :: {[{Path.t(), MachO.info()}], [Path.t()]}
  def discover_mach_o(bundle_path) do
    root = Path.expand(bundle_path)
    walk_bundle(root, root, [], [])
  end

  @doc """
  Removes files that should not ship inside a copied release: stray logs/crash dumps,
  development-only `*inspect*` NIFs, duplicate `gpui_nif.so` alongside a variant NIF, and
  debug/instrumented ERTS emulators (without touching `.beam` modules like `Debug.beam`).
  """
  @spec clean_release!(Path.t()) :: :ok
  def clean_release!(release_dir) do
    for rel <- @stray_artifacts, do: File.rm(Path.join(release_dir, rel))
    clean_inspect_nifs(release_dir)
    clean_debug_emulators(release_dir)
    :ok
  end

  @doc """
  Assembles an unsigned `.app` bundle from `app` and `app.release_dir` inside `output_dir`.

  Options are forwarded to `info_plist/2`. Pass `allow_distribution: true` only when the app
  intentionally runs Erlang distribution (`epmd`); desktop apps leave it off.
  """
  @spec package(App.t(), Path.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def package(%App{} = app, output_dir, opts \\ []) do
    release_exec = Path.join([app.release_dir, "bin", app.otp_app])
    icon_src = Path.join(app.icons_dir, "icon.icns")
    allow_dist = Keyword.get(opts, :allow_distribution, false)
    paths = layout(app, output_dir)

    with :ok <- require_file(release_exec, :missing_release_executable),
         :ok <- require_file(icon_src, :missing_icon),
         :ok <- check_distribution_off(app.release_dir, allow_dist),
         :ok <- File.rm_rf(paths.bundle) |> normalize_rm_rf(),
         :ok <- File.mkdir_p(paths.macos),
         :ok <- File.mkdir_p(paths.resources),
         :ok <- copy_tree(app.release_dir, paths.release),
         :ok <- clean_release!(paths.release),
         :ok <- File.cp(icon_src, paths.icon),
         :ok <- File.write(paths.launcher, launcher_script(app)),
         :ok <- File.chmod(paths.launcher, 0o755),
         :ok <- File.write(paths.info_plist, info_plist(app, opts)) do
      {:ok, paths.bundle}
    end
  end

  @doc """
  Signs every Mach-O file, nested bundle and the outer `.app` bundle in inside-out order.

  Options:
  - `:entitlements_path` — reuse an existing plist instead of writing a temporary one.
  - `:entitlements_opts` — passed to `entitlements_plist/1` when generating a temp plist.
  - `:finder` — executable lookup function (for testing).
  - `:runner` — `(program, args) -> {output, status}` function (for testing).
  """
  @spec sign(Path.t(), String.t(), keyword()) :: {:ok, [Path.t()]} | {:error, term()}
  def sign(bundle_path, identity, opts \\ []) do
    finder = Keyword.get(opts, :finder, &System.find_executable/1)
    runner = Keyword.get(opts, :runner, &default_runner/2)
    timestamp = Keyword.get(opts, :timestamp, identity != "-")

    with :ok <- check_tool("codesign", finder),
         {:ok, entitlements_path, cleanup?} <- resolve_entitlements_file(opts) do
      try do
        {entries, nested} = discover_mach_o(bundle_path)
        steps = signing_order(bundle_path, entries, nested)
        run_signing_steps(steps, identity, entitlements_path, timestamp, runner)
      after
        if cleanup?, do: File.rm(entitlements_path)
      end
    end
  end

  @doc "Submits a `.zip` or `.dmg` to Apple's notarization service with `xcrun notarytool`."
  @spec notarize(Path.t(), notary_auth(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def notarize(artifact_path, auth, opts \\ []) do
    finder = Keyword.get(opts, :finder, &System.find_executable/1)
    runner = Keyword.get(opts, :runner, &default_runner/2)

    with :ok <- check_tool("xcrun", finder) do
      {program, args} = notary_submit_command(artifact_path, auth, opts)
      run_command(program, args, runner)
    end
  end

  @doc "Staples a notarization ticket onto a `.app`, `.dmg` or `.pkg` with `xcrun stapler`."
  @spec staple(Path.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def staple(artifact_path, opts \\ []) do
    finder = Keyword.get(opts, :finder, &System.find_executable/1)
    runner = Keyword.get(opts, :runner, &default_runner/2)

    with {:ok, {program, args}} <- stapler_command(artifact_path),
         :ok <- check_tool("xcrun", finder) do
      run_command(program, args, runner)
    end
  end

  @doc """
  Creates a compressed `.dmg` containing `bundle_path` and an `/Applications` symlink using
  `hdiutil`.
  """
  @spec create_dmg(Path.t(), Path.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def create_dmg(bundle_path, dmg_path, opts \\ []) do
    finder = Keyword.get(opts, :finder, &System.find_executable/1)
    runner = Keyword.get(opts, :runner, &default_runner/2)

    with :ok <- check_tool("hdiutil", finder) do
      staging =
        Path.join(System.tmp_dir!(), "hob_dmg_#{System.unique_integer([:positive, :monotonic])}")

      try do
        dest_app = Path.join(staging, Path.basename(bundle_path))

        with :ok <- File.mkdir_p(staging),
             :ok <- copy_tree(bundle_path, dest_app),
             :ok <- File.ln_s("/Applications", Path.join(staging, "Applications")),
             {program, args} = dmg_command(staging, dmg_path, opts),
             {:ok, _output} <- run_command(program, args, runner) do
          {:ok, dmg_path}
        end
      after
        File.rm_rf(staging)
      end
    end
  end

  @doc "Creates a notarization-ready `.zip` containing `bundle_path` using `ditto`."
  @spec create_zip(Path.t(), Path.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def create_zip(bundle_path, zip_path, opts \\ []) do
    finder = Keyword.get(opts, :finder, &System.find_executable/1)
    runner = Keyword.get(opts, :runner, &default_runner/2)

    with :ok <- check_tool("ditto", finder) do
      {program, args} = zip_command(bundle_path, zip_path)

      with {:ok, _output} <- run_command(program, args, runner) do
        {:ok, zip_path}
      end
    end
  end

  defp strip_invalid_xml_chars(binary) do
    binary
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
    |> filter_xml_codepoints()
  end

  defp filter_xml_codepoints(valid_utf8) do
    for <<char::utf8 <- valid_utf8>>, valid_xml_char?(char), into: <<>>, do: <<char::utf8>>
  end

  defp valid_xml_char?(char) when char in [0x9, 0xA, 0xD], do: true
  defp valid_xml_char?(char) when char in 0x20..0xD7FF, do: true
  defp valid_xml_char?(char) when char in 0xE000..0xFFFD, do: true
  defp valid_xml_char?(char) when char in 0x10000..0x10FFFF, do: true
  defp valid_xml_char?(_char), do: false

  defp wrap_plist_dict(entries) do
    body = Enum.join(entries, "\n")

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    #{body}
    </dict>
    </plist>
    """
  end

  defp plist_entry(key, value) when is_boolean(value), do: plist_bool(key, value)
  defp plist_entry(key, value) when is_binary(value), do: plist_kv(key, value)
  defp plist_entry(key, values) when is_list(values), do: plist_string_array(key, values)

  defp plist_kv(key, value, indent \\ "  ") do
    "#{indent}<key>#{xml_escape(key)}</key>\n#{indent}<string>#{xml_escape(value)}</string>"
  end

  defp plist_bool(key, value, indent \\ "  ") do
    tag = if value, do: "<true/>", else: "<false/>"
    "#{indent}<key>#{xml_escape(key)}</key>\n#{indent}#{tag}"
  end

  defp plist_string_array(key, values, indent \\ "  ") do
    items = Enum.map_join(values, "\n", &"#{indent}  <string>#{xml_escape(&1)}</string>")
    "#{indent}<key>#{xml_escape(key)}</key>\n#{indent}<array>\n#{items}\n#{indent}</array>"
  end

  defp maybe_append(list, nil, _fun), do: list
  defp maybe_append(list, false, _fun), do: list
  defp maybe_append(list, value, fun), do: list ++ [fun.(value)]

  defp maybe_append_list(list, nil, _fun), do: list
  defp maybe_append_list(list, value, fun), do: list ++ fun.(value)

  defp append_usage_descriptions(entries, []), do: entries
  defp append_usage_descriptions(entries, map) when map == %{}, do: entries

  defp append_usage_descriptions(entries, usage) do
    usage_entries =
      usage
      |> Enum.map(fn {key, text} -> {normalize_usage_key(key), text} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, text} -> plist_kv(key, text) end)

    entries ++ usage_entries
  end

  defp normalize_usage_key(key) when is_atom(key), do: Map.fetch!(@usage_key_aliases, key)
  defp normalize_usage_key(key) when is_binary(key), do: key

  defp append_document_types(entries, []), do: entries

  defp append_document_types(entries, doc_types) do
    dicts = Enum.map_join(doc_types, "\n", &render_document_type/1)
    entries ++ ["  <key>CFBundleDocumentTypes</key>\n  <array>\n#{dicts}\n  </array>"]
  end

  defp render_document_type(doc) do
    role = Map.get(doc, :role, "Viewer")

    fields =
      [
        plist_kv("CFBundleTypeName", doc.name, "      "),
        plist_kv("CFBundleTypeRole", role, "      ")
      ]
      |> maybe_append(Map.get(doc, :handler_rank), &plist_kv("LSHandlerRank", &1, "      "))
      |> maybe_append(Map.get(doc, :icon_file), &plist_kv("CFBundleTypeIconFile", &1, "      "))
      |> maybe_append(
        non_empty(Map.get(doc, :content_types)),
        &plist_string_array("LSItemContentTypes", &1, "      ")
      )
      |> maybe_append(
        non_empty(Map.get(doc, :extensions)),
        &plist_string_array("CFBundleTypeExtensions", &1, "      ")
      )

    "    <dict>\n#{Enum.join(fields, "\n")}\n    </dict>"
  end

  defp non_empty(nil), do: nil
  defp non_empty([]), do: nil
  defp non_empty(list), do: list

  defp file_sort_key(step, root) do
    kind_rank = if step.kind == :library, do: 0, else: 1
    {-path_depth(step.path, root), kind_rank, step.path}
  end

  defp path_depth(path, root) do
    path
    |> Path.relative_to(root)
    |> Path.split()
    |> length()
  end

  defp needs_beam_entitlements?(path) do
    Regex.match?(~r|/erts-[^/]+/bin/beam(\.[^/]+)?$|, path)
  end

  defp notary_auth_args({:keychain_profile, profile}), do: ["--keychain-profile", profile]

  defp notary_auth_args({:api_key, %{key_path: key_path, key_id: key_id, issuer: issuer}}) do
    ["--key", key_path, "--key-id", key_id, "--issuer", issuer]
  end

  defp notary_auth_args({:apple_id, %{apple_id: email, team_id: team_id, password: password}}) do
    ["--apple-id", email, "--team-id", team_id, "--password", password]
  end

  defp walk_bundle(dir, root, mach_o_acc, bundle_acc) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce(Enum.sort(names), {mach_o_acc, bundle_acc}, fn name, {m_acc, b_acc} ->
          path = Path.join(dir, name)
          inspect_bundle_entry(path, root, m_acc, b_acc)
        end)

      {:error, _reason} ->
        {mach_o_acc, bundle_acc}
    end
  end

  defp inspect_bundle_entry(path, root, mach_o_acc, bundle_acc) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        updated_bundles =
          if path != root and nested_bundle?(path) do
            [path | bundle_acc]
          else
            bundle_acc
          end

        walk_bundle(path, root, mach_o_acc, updated_bundles)

      {:ok, %File.Stat{type: :regular}} ->
        case MachO.inspect_file(path) do
          {:ok, info} -> {[{path, info} | mach_o_acc], bundle_acc}
          _other -> {mach_o_acc, bundle_acc}
        end

      _other ->
        {mach_o_acc, bundle_acc}
    end
  end

  defp nested_bundle?(path) do
    Enum.any?(@nested_bundle_extensions, &String.ends_with?(String.downcase(path), &1))
  end

  defp clean_inspect_nifs(release_dir) do
    for native_dir <-
          Path.wildcard(Path.join([release_dir, "lib", "gpui_native-*", "priv", "native"])) do
      for inspect_file <- Path.wildcard(Path.join(native_dir, "*inspect*")) do
        File.rm(inspect_file)
      end

      # Source builds load gpui_nif_<variant>.so; Rustler's plain copy beside it is unused.
      if Path.wildcard(Path.join(native_dir, "gpui_nif_*.so")) != [] do
        File.rm(Path.join(native_dir, "gpui_nif.so"))
      end
    end
  end

  defp clean_debug_emulators(release_dir) do
    for bin_dir <- Path.wildcard(Path.join([release_dir, "erts-*", "bin"])),
        file <- Path.wildcard(Path.join(bin_dir, "*")),
        Path.extname(file) != ".beam",
        Regex.match?(~r/\.(debug|valgrind|asan|emu|lcnt)\./, Path.basename(file)) do
      File.rm(file)
    end
  end

  defp require_file(path, tag) do
    if File.regular?(path), do: :ok, else: {:error, {tag, path}}
  end

  defp check_distribution_off(_release_dir, true), do: :ok

  defp check_distribution_off(release_dir, false) do
    env_files = Path.wildcard(Path.join([release_dir, "releases", "*", "env.sh"]))

    disabled? =
      Enum.any?(env_files, fn file ->
        case File.read(file) do
          {:ok, content} -> String.contains?(content, "RELEASE_DISTRIBUTION=none")
          {:error, _reason} -> false
        end
      end)

    if disabled? do
      :ok
    else
      {:error,
       {:distribution_enabled,
        "Expected RELEASE_DISTRIBUTION=none in releases/*/env.sh so the desktop app does not start epmd."}}
    end
  end

  defp normalize_rm_rf({:ok, _removed}), do: :ok
  defp normalize_rm_rf({:error, reason, path}), do: {:error, {reason, path}}

  # `cp -RP` preserves symlinks inside OTP releases instead of dereferencing them.
  defp copy_tree(src, dest) do
    case System.cmd("cp", ["-RP", src, dest], stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> {:error, {:copy_failed, status, String.trim(output)}}
    end
  end

  defp resolve_entitlements_file(opts) do
    case Keyword.get(opts, :entitlements_path) do
      nil ->
        path =
          Path.join(
            System.tmp_dir!(),
            "hob_entitlements_#{System.unique_integer([:positive, :monotonic])}.plist"
          )

        content = entitlements_plist(Keyword.get(opts, :entitlements_opts, []))

        with :ok <- File.write(path, content) do
          {:ok, path, true}
        end

      path ->
        {:ok, path, false}
    end
  end

  defp run_signing_steps(steps, identity, entitlements_path, timestamp, runner) do
    Enum.reduce_while(steps, {:ok, []}, fn step, {:ok, signed} ->
      cmd_opts =
        if step.entitlements do
          [entitlements: entitlements_path, timestamp: timestamp]
        else
          [timestamp: timestamp]
        end

      {program, args} = codesign_command(step.path, identity, cmd_opts)

      case run_command(program, args, runner) do
        {:ok, _output} -> {:cont, {:ok, [step.path | signed]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, signed} -> {:ok, Enum.reverse(signed)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_command(program, args, runner) do
    case runner.(program, args) do
      {output, 0} -> {:ok, output}
      {output, status} -> {:error, {:command_failed, program, args, status, String.trim(output)}}
    end
  end

  defp default_runner(program, args) do
    System.cmd(program, args, stderr_to_stdout: true)
  end
end
