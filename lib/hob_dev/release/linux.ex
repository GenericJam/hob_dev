defmodule HobDev.Release.Linux do
  @moduledoc """
  Packages a finished `mix release` for Linux desktops as a `.deb` and a per-user
  `.tar.gz` with `install.sh` and `uninstall.sh`.

  Pure functions build every file, command line and version report; `package/2` is the
  thin layer that validates the release, copies and cleans it in a temporary staging
  directory, invokes the system tools, and writes the outputs.
  """

  alias HobDev.Release.App

  @stray_artifacts ["release.out.log", "release.err.log", "bin/erl_crash.dump", "erl_crash.dump"]
  @debug_emulator_re ~r/\.(debug|valgrind|asan|emu|lcnt)\./
  @elf_magic <<0x7F, "ELF">>
  @glibc_re ~r/\bGLIBC_(\d+\.\d+(?:\.\d+)?)\b/
  @version_needs_header "Version needs section"
  @identifier_re ~r/^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$/
  @otp_app_re ~r/^[a-z][a-z0-9_]*$/
  @deb_pkg_re ~r/^[a-z0-9][a-z0-9+.-]+$/
  @deb_version_re ~r/^(?:\d+:)?[A-Za-z0-9.+:~-]+$/
  @desktop_exec_reserved ~r/[\s"'\\><~|&;$*?#()`]/
  @default_recommends ["mesa-vulkan-drivers"]

  @desktop_exec_sh ~S"""
  desktop_exec() {
    HOB_EXEC_IN="$1" awk '
      BEGIN {
        s = ENVIRON["HOB_EXEC_IN"]
        gsub(/%/, "%%", s)
        if (s == "" || s ~ /[ \t\r\n"\047\\><~|&;$*?#()`]/) {
          out = ""
          for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            # Desktop Entry string escaping applies on top of Exec quoting.
            if (c == "\\") out = out "\\\\\\\\"
            else if (c == "\"") out = out "\\\\\""
            else if (c == "`") out = out "\\\\`"
            else if (c == "$") out = out "\\\\$"
            else out = out c
          }
          printf "\"%s\"", out
        } else {
          printf "%s", s
        }
      }'
  }
  """

  @tool_packages %{
    "dpkg-deb" => "dpkg",
    "dpkg" => "dpkg",
    "dpkg-shlibdeps" => "dpkg-dev",
    "desktop-file-validate" => "desktop-file-utils",
    "appstreamcli" => "appstream",
    "readelf" => "binutils",
    "strip" => "binutils",
    "lintian" => "lintian",
    "tar" => "tar"
  }

  @type format :: :deb | :tarball

  @type check_status :: :ok | {:skipped, String.t()}

  @type result :: %{
          deb: Path.t() | nil,
          tarball: Path.t() | nil,
          min_glibc: String.t() | nil,
          glibc_files: [{String.t(), String.t()}],
          depends: String.t() | nil,
          warnings: [String.t()],
          checks: %{
            desktop_file: check_status(),
            metainfo: check_status(),
            lintian: check_status()
          }
        }

  @type command :: {String.t(), [String.t()]}

  @doc """
  Packages `app` into a `.deb`, a per-user `.tar.gz`, or both.

  Options:

    * `:output_dir` — where to write packages (default `"dist"`).
    * `:formats` — list containing `:deb` and/or `:tarball` (default `[:deb, :tarball]`).
    * `:arch` — Debian architecture such as `"amd64"` or `"arm64"`. Detected via
      `dpkg --print-architecture` (or `uname -m` for tarball-only builds) when omitted.
    * `:maintainer` — Debian `Maintainer` header (default `app.publisher`).
    * `:section` — Debian `Section` header (default `"utils"`).
    * `:recommends` — Debian `Recommends` packages (default `#{inspect(@default_recommends)}`,
      because GPUI renders with Vulkan).
    * `:keywords` — desktop entry `Keywords` list (default `[]`).
    * `:generic_name` — desktop entry `GenericName` (default `nil`).
    * `:metadata_license` — AppStream `<metadata_license>` SPDX id (default `"CC0-1.0"`).
    * `:date` — ISO date (`YYYY-MM-DD`) for the AppStream `<release>` element.
    * `:max_glibc` — fail if any shipped ELF binary requires a newer glibc (default `nil`).
    * `:find_tool` — lookup function for executables (default `&System.find_executable/1`).
  """
  @spec package(App.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def package(%App{} = app, opts \\ []) do
    formats = Keyword.get(opts, :formats, [:deb, :tarball])
    output_dir = opts |> Keyword.get(:output_dir, "dist") |> Path.expand()
    find_tool = Keyword.get(opts, :find_tool, &System.find_executable/1)

    with :ok <- validate_app(app),
         :ok <- validate_formats(formats),
         :ok <- require_tools(formats, find_tool),
         :ok <- validate_release_dir(app),
         {:ok, icon_files} <- discover_icons(app),
         {:ok, arch} <- resolve_arch(opts, find_tool),
         :ok <- File.mkdir_p(output_dir) do
      run_with_staging(app, icon_files, arch, formats, output_dir, find_tool, opts)
    end
  end

  # ── Validation & Naming ────────────────────────────────────────────────────

  @doc """
  Validates the fields of `app` that end up in filenames, control headers, XML or
  shell scripts.
  """
  @spec validate_app(App.t()) :: :ok | {:error, term()}
  def validate_app(%App{} = app) do
    cond do
      not is_binary(app.name) or String.trim(app.name) == "" ->
        {:error, {:invalid_app, :name, "must be non-empty text"}}

      not is_binary(app.publisher) or String.trim(app.publisher) == "" ->
        {:error, {:invalid_app, :publisher, "must be non-empty text"}}

      not valid_identifier?(app.identifier) ->
        {:error,
         {:invalid_app, :identifier,
          "must be a reverse-DNS id using letters, digits, dots, hyphens or underscores"}}

      not valid_otp_app?(app.otp_app) ->
        {:error,
         {:invalid_app, :otp_app,
          "must start with a lowercase letter and use only lowercase letters, digits or underscores"}}

      not valid_deb_version?(app.version) ->
        {:error, {:invalid_app, :version, "is not a valid Debian package version"}}

      not is_nil(app.homepage) and not valid_url?(app.homepage) ->
        {:error, {:invalid_app, :homepage, "must be an http:// or https:// URL"}}

      true ->
        :ok
    end
  end

  @doc "Derives a valid Debian package name from an OTP app name (`my_notes` -> `my-notes`)."
  @spec deb_package_name(String.t()) ::
          {:ok, String.t()} | {:error, {:invalid_deb_package, String.t()}}
  def deb_package_name(otp_app) when is_binary(otp_app) do
    pkg =
      otp_app
      |> String.downcase()
      |> String.replace("_", "-")

    if String.length(pkg) >= 2 and Regex.match?(@deb_pkg_re, pkg) do
      {:ok, pkg}
    else
      {:error, {:invalid_deb_package, pkg}}
    end
  end

  @doc "Maps a Debian architecture name to the tarball suffix (`amd64` -> `x64`)."
  @spec tar_arch(String.t()) :: String.t()
  def tar_arch("amd64"), do: "x64"
  def tar_arch("x86_64"), do: "x64"
  def tar_arch("aarch64"), do: "arm64"
  def tar_arch(other), do: other

  @doc "Filename for the `.deb` archive."
  @spec deb_filename(App.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def deb_filename(%App{otp_app: otp_app, version: version}, arch) do
    with {:ok, pkg} <- deb_package_name(otp_app) do
      {:ok, "#{pkg}_#{version}_#{arch}.deb"}
    end
  end

  @doc "Top-level directory name inside the per-user tarball (without `.tar.gz`)."
  @spec tarball_stem(App.t(), String.t()) :: String.t()
  def tarball_stem(%App{otp_app: otp_app, version: version}, arch) do
    "#{otp_app}-#{version}-linux-#{tar_arch(arch)}"
  end

  @doc "Message explaining which tool is missing and which apt package provides it."
  @spec missing_tool_message(String.t(), :required | :optional) :: String.t()
  def missing_tool_message(tool, level) do
    pkg = Map.get(@tool_packages, tool, tool)
    prefix = if level == :required, do: "missing required tool", else: "missing optional tool"
    "#{prefix} #{tool}; install it on Debian/Ubuntu with: sudo apt install #{pkg}"
  end

  # ── Escaping & Quoting ─────────────────────────────────────────────────────

  @doc """
  Escapes a value for the Desktop Entry Specification string type (`\\`, newline,
  carriage return, tab, and leading space).
  """
  @spec escape_desktop_string(String.t()) :: String.t()
  def escape_desktop_string(value) when is_binary(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\r", "\\r")
      |> String.replace("\n", "\\n")
      |> String.replace("\t", "\\t")

    case escaped do
      " " <> rest -> "\\s" <> rest
      other -> other
    end
  end

  @doc """
  Quotes a single argument for a Desktop Entry `Exec=` line and escapes `%` as `%%`
  so desktop launchers do not interpret it as a field code.
  """
  @spec quote_exec_arg(String.t()) :: String.t()
  def quote_exec_arg(arg) when is_binary(arg) do
    no_codes = String.replace(arg, "%", "%%")

    if no_codes == "" or Regex.match?(@desktop_exec_reserved, no_codes) do
      escaped =
        no_codes
        |> String.replace("\\", "\\\\")
        |> String.replace("\"", "\\\"")
        |> String.replace("`", "\\`")
        |> String.replace("$", "\\$")

      # Desktop Entry string escaping runs before Exec argument unescaping.
      escape_desktop_string(~s("#{escaped}"))
    else
      no_codes
    end
  end

  @doc "Escapes text for XML element bodies and double-quoted attributes."
  @spec escape_xml(String.t()) :: String.t()
  def escape_xml(value) when is_binary(value) do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end

  @doc "Single-quotes a string for POSIX `sh`."
  @spec shell_quote(String.t()) :: String.t()
  def shell_quote(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  # ── Generated File Contents ────────────────────────────────────────────────

  @doc """
  Renders the freedesktop `.desktop` entry.

  `StartupWMClass` is always `app.identifier`, matching the X11 `WM_CLASS` and Wayland
  `app_id` GPUI assigns to the app's windows.
  """
  @spec desktop_entry(App.t(), keyword()) :: String.t()
  def desktop_entry(%App{} = app, opts \\ []) do
    exec = Keyword.get(opts, :exec, app.otp_app)
    generic_name = Keyword.get(opts, :generic_name)
    keywords = Keyword.get(opts, :keywords, [])
    categories = normalize_categories(app.categories)

    lines =
      [
        "[Desktop Entry]",
        "Type=Application",
        "Name=#{escape_desktop_string(app.name)}"
      ]
      |> append_if(present?(generic_name), fn ->
        "GenericName=#{escape_desktop_string(generic_name)}"
      end)
      |> append_if(present?(app.description), fn ->
        "Comment=#{escape_desktop_string(first_line(app.description))}"
      end)
      |> Kernel.++([
        "Exec=#{quote_exec_arg(exec)}",
        "Icon=#{escape_desktop_string(app.identifier)}",
        "Terminal=false",
        "Categories=#{Enum.map_join(categories, ";", &escape_desktop_string/1)};"
      ])
      |> append_if(keywords != [], fn ->
        "Keywords=#{Enum.map_join(keywords, ";", &escape_desktop_string/1)};"
      end)
      |> Kernel.++([
        "StartupNotify=true",
        "StartupWMClass=#{escape_desktop_string(app.identifier)}"
      ])

    Enum.join(lines, "\n") <> "\n"
  end

  @doc "Renders the AppStream metainfo XML file for `share/metainfo/<identifier>.metainfo.xml`."
  @spec metainfo_xml(App.t(), keyword()) :: String.t()
  def metainfo_xml(%App{} = app, opts \\ []) do
    metadata_license = Keyword.get(opts, :metadata_license, "CC0-1.0")
    date = Keyword.get(opts, :date) || Date.to_iso8601(Date.utc_today())
    summary = summary_text(app)
    paragraphs = description_paragraphs(app)
    categories = normalize_categories(app.categories)
    release_attr = ~s( date="#{escape_xml(date)}")

    homepage_line =
      if present?(app.homepage) do
        ~s(  <url type="homepage">#{escape_xml(app.homepage)}</url>\n)
      else
        ""
      end

    category_lines =
      Enum.map_join(categories, "\n", fn category ->
        "    <category>#{escape_xml(category)}</category>"
      end)

    paragraph_lines =
      Enum.map_join(paragraphs, "\n", fn paragraph ->
        "    <p>#{escape_xml(paragraph)}</p>"
      end)

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <component type="desktop-application">
      <id>#{escape_xml(app.identifier)}</id>
      <metadata_license>#{escape_xml(metadata_license)}</metadata_license>
      <name>#{escape_xml(app.name)}</name>
      <summary>#{escape_xml(summary)}</summary>
      <developer_name>#{escape_xml(app.publisher)}</developer_name>
      <description>
    #{paragraph_lines}
      </description>
      <launchable type="desktop-id">#{escape_xml(app.identifier)}.desktop</launchable>
    #{homepage_line}  <categories>
    #{category_lines}
      </categories>
      <releases>
        <release version="#{escape_xml(app.version)}"#{release_attr}/>
      </releases>
      <content_rating type="oars-1.1"/>
    </component>
    """
  end

  @doc "Formats a Debian `Description:` field with a synopsis line and indented body lines."
  @spec format_deb_description(App.t()) :: String.t()
  def format_deb_description(%App{} = app) do
    summary = summary_text(app)

    raw_lines =
      app.description
      |> to_string()
      |> String.split(~r/\r?\n/)
      |> Enum.map(&String.trim/1)
      |> drop_leading_blanks()
      |> drop_trailing_blanks()

    body_lines =
      case raw_lines do
        [_synopsis | rest] -> rest
        [] -> []
      end
      |> drop_leading_blanks()
      |> Enum.map(fn
        "" -> " ."
        line -> " " <> line
      end)

    case body_lines do
      [] -> summary
      lines -> Enum.join([summary | lines], "\n")
    end
  end

  @doc "Renders `DEBIAN/control` for the `.deb` package."
  @spec control_file(App.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def control_file(%App{} = app, opts) do
    arch = Keyword.fetch!(opts, :arch)
    installed_size_kb = Keyword.fetch!(opts, :installed_size_kb)
    depends = Keyword.fetch!(opts, :depends)
    maintainer = Keyword.get(opts, :maintainer, app.publisher)
    section = Keyword.get(opts, :section, "utils")
    recommends = Keyword.get(opts, :recommends, @default_recommends)

    with {:ok, pkg} <- deb_package_name(app.otp_app) do
      lines =
        [
          "Package: #{pkg}",
          "Version: #{app.version}",
          "Architecture: #{arch}",
          "Maintainer: #{single_line(maintainer)}",
          "Installed-Size: #{installed_size_kb}",
          "Depends: #{depends}"
        ]
        |> append_if(recommends != [], fn ->
          "Recommends: #{Enum.join(recommends, ", ")}"
        end)
        |> Kernel.++([
          "Section: #{single_line(section)}",
          "Priority: optional"
        ])
        |> append_if(present?(app.homepage), fn ->
          "Homepage: #{single_line(app.homepage)}"
        end)
        |> Kernel.++(["Description: #{format_deb_description(app)}"])

      {:ok, Enum.join(lines, "\n") <> "\n"}
    end
  end

  @doc """
  Renders the POSIX `sh` launcher placed in `/usr/bin/<otp_app>` (`.deb`) or
  `bin/<otp_app>` (tarball).

  An installed release is read-only for the user, so `RELEASE_TMP` always points to a
  private per-user directory under `$XDG_RUNTIME_DIR` or `/tmp`.
  """
  @spec launcher_script(App.t(), :system | :relative) :: String.t()
  def launcher_script(%App{otp_app: otp_app}, :system) do
    """
    #!/bin/sh
    set -eu
    export RELEASE_TMP="${XDG_RUNTIME_DIR:-/tmp}/#{otp_app}-$(id -u)"
    mkdir -p -m 700 "$RELEASE_TMP"
    exec "/opt/#{otp_app}/bin/#{otp_app}" start "$@"
    """
  end

  def launcher_script(%App{otp_app: otp_app}, :relative) do
    """
    #!/bin/sh
    set -eu
    here="$(dirname "$(readlink -f "$0")")"
    export RELEASE_TMP="${XDG_RUNTIME_DIR:-/tmp}/#{otp_app}-$(id -u)"
    mkdir -p -m 700 "$RELEASE_TMP"
    exec "$here/../lib/#{otp_app}/bin/#{otp_app}" start "$@"
    """
  end

  @doc """
  Renders `install.sh` for the per-user tarball.

  Rewrites the desktop entry's `Exec=` line with a POSIX `sh` loop instead of `sed`, so
  prefixes containing spaces, `|`, `&`, `\\`, `$`, quotes or `%` stay valid.
  """
  @spec install_script(App.t(), [String.t()]) :: String.t()
  def install_script(%App{name: name, otp_app: otp_app, identifier: id}, icon_rel_paths) do
    icon_copies =
      Enum.map_join(icon_rel_paths, "\n", fn rel ->
        dir = Path.dirname(rel)
        ~s(mkdir -p "$prefix/#{dir}"\ncp "$here/#{rel}" "$prefix/#{rel}")
      end)

    """
    #!/bin/sh
    # Installs #{name} for this user: install.sh [prefix] (default ~/.local).
    set -eu
    prefix="${1:-$HOME/.local}"
    here="$(cd "$(dirname "$0")" && pwd)"
    mkdir -p "$prefix"
    # Absolute, so the desktop entry works from anywhere.
    prefix="$(cd "$prefix" && pwd)"

    # Replace the old release whole so files dropped in this version do not linger.
    rm -rf "$prefix/lib/#{otp_app}"
    mkdir -p "$prefix/bin" "$prefix/lib" "$prefix/share/applications" "$prefix/share/metainfo"
    cp -R "$here/lib/#{otp_app}" "$prefix/lib/#{otp_app}"
    cp "$here/bin/#{otp_app}" "$prefix/bin/#{otp_app}"
    chmod 755 "$prefix/bin/#{otp_app}"
    cp "$here/uninstall.sh" "$prefix/lib/#{otp_app}/uninstall.sh"
    chmod 755 "$prefix/lib/#{otp_app}/uninstall.sh"
    cp "$here/share/metainfo/#{id}.metainfo.xml" "$prefix/share/metainfo/#{id}.metainfo.xml"
    #{icon_copies}

    # Rewrite Exec= with safe Desktop Entry escaping; no sed delimiter issues.
    #{String.trim_trailing(@desktop_exec_sh)}

    exec_value="$(desktop_exec "$prefix/bin/#{otp_app}")"
    tmp_desktop="$(mktemp "$prefix/share/applications/.#{id}.desktop.XXXXXX")"
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        Exec=*) printf 'Exec=%s\\n' "$exec_value" ;;
        *) printf '%s\\n' "$line" ;;
      esac
    done < "$here/share/applications/#{id}.desktop" > "$tmp_desktop"
    mv "$tmp_desktop" "$prefix/share/applications/#{id}.desktop"
    chmod 644 "$prefix/share/applications/#{id}.desktop"

    if command -v update-desktop-database >/dev/null 2>&1; then
      update-desktop-database "$prefix/share/applications" >/dev/null 2>&1 || true
    fi
    if command -v gtk-update-icon-cache >/dev/null 2>&1; then
      gtk-update-icon-cache -q -t "$prefix/share/icons/hicolor" >/dev/null 2>&1 || true
    fi

    echo "#{name} installed in $prefix"
    echo "To uninstall: $prefix/lib/#{otp_app}/uninstall.sh $prefix"
    """
  end

  @doc """
  Renders `uninstall.sh` for the per-user tarball.

  Deletes only this app's binary, release directory, desktop entry, metainfo and icons.
  Shared directories such as `share/icons/hicolor` are never removed recursively.
  """
  @spec uninstall_script(App.t(), [String.t()]) :: String.t()
  def uninstall_script(%App{name: name, otp_app: otp_app, identifier: id}, icon_rel_paths) do
    icon_removes =
      Enum.map_join(icon_rel_paths, "\n", fn rel ->
        ~s(rm -f "$prefix/#{rel}")
      end)

    """
    #!/bin/sh
    # Uninstalls #{name}: uninstall.sh [prefix] (default ~/.local).
    set -eu
    prefix="${1:-$HOME/.local}"
    if [ ! -d "$prefix" ]; then
      echo "#{name} is not installed in $prefix"
      exit 0
    fi
    prefix="$(cd "$prefix" && pwd)"

    rm -f "$prefix/bin/#{otp_app}"
    rm -f "$prefix/share/applications/#{id}.desktop"
    rm -f "$prefix/share/metainfo/#{id}.metainfo.xml"
    #{icon_removes}
    rm -rf "$prefix/lib/#{otp_app}"

    if [ -d "$prefix/share/applications" ] && command -v update-desktop-database >/dev/null 2>&1; then
      update-desktop-database "$prefix/share/applications" >/dev/null 2>&1 || true
    fi
    if [ -d "$prefix/share/icons/hicolor" ] && command -v gtk-update-icon-cache >/dev/null 2>&1; then
      gtk-update-icon-cache -q -t "$prefix/share/icons/hicolor" >/dev/null 2>&1 || true
    fi

    echo "#{name} uninstalled from $prefix"
    """
  end

  # ── Release Cleaning Predicates ────────────────────────────────────────────

  @doc "Runtime artifacts from prior local runs that must never be packaged."
  @spec stray_artifacts() :: [String.t()]
  def stray_artifacts, do: @stray_artifacts

  @doc "Whether `path` (relative to the release root) is a debug or instrumented ERTS emulator."
  @spec debug_emulator?(String.t()) :: boolean()
  def debug_emulator?(rel_path) do
    Regex.match?(~r"^erts-[^/]+/bin/", rel_path) and
      Regex.match?(@debug_emulator_re, Path.basename(rel_path))
  end

  @doc """
  Whether `path` is a development-only or duplicate NIF file inside `gpui_native` or
  `hob_native` (source builds load `*_nif_<variant>.so`, leaving Rustler's plain copy
  unused beside it).
  """
  @spec native_drop_reason(String.t(), [String.t()]) :: :inspect | :duplicate_nif | nil
  def native_drop_reason(rel_path, dir_entries) do
    case Regex.run(~r"^lib/(gpui|hob)_native-[^/]+/priv/native/([^/]+)$", rel_path) do
      [_, pkg, name] ->
        cond do
          String.contains?(name, "inspect") ->
            :inspect

          name == "#{pkg}_nif.so" and
              Enum.any?(dir_entries, &Regex.match?(~r/^#{pkg}_nif_.+\.so$/, &1)) ->
            :duplicate_nif

          true ->
            nil
        end

      nil ->
        nil
    end
  end

  # ── Parsing & glibc Version Checking ───────────────────────────────────────

  @doc "Extracts `shlibs:Depends` from `dpkg-shlibdeps -O` stdout."
  @spec parse_shlibdeps(String.t()) :: {:ok, String.t()} | {:error, :no_shlibdeps}
  def parse_shlibdeps(output) when is_binary(output) do
    output
    |> String.split(~r/\r?\n/)
    |> Enum.find_value(fn line ->
      case line do
        "shlibs:Depends=" <> deps -> String.trim(deps)
        _other -> nil
      end
    end)
    |> case do
      nil -> {:error, :no_shlibdeps}
      "" -> {:error, :no_shlibdeps}
      deps -> {:ok, deps}
    end
  end

  @doc """
  Extracts required `GLIBC_*` symbol versions from `readelf --version-info` output.

  Reads only the `Version needs` section (`.gnu.version_r`) so symbol definitions in
  bundled libraries are not mistaken for runtime requirements.
  """
  @spec parse_glibc_versions(String.t()) :: [String.t()]
  def parse_glibc_versions(readelf_output) when is_binary(readelf_output) do
    readelf_output
    |> version_needs_section()
    |> then(&Regex.scan(@glibc_re, &1, capture: :all_but_first))
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.sort(&(compare_glibc_versions(&1, &2) != :gt))
  end

  @doc "Compares two dotted numeric glibc versions (`2.4` < `2.35`)."
  @spec compare_glibc_versions(String.t(), String.t()) :: :lt | :eq | :gt
  def compare_glibc_versions(left, right) when is_binary(left) and is_binary(right) do
    left_tuple = glibc_tuple(left)
    right_tuple = glibc_tuple(right)

    cond do
      left_tuple < right_tuple -> :lt
      left_tuple > right_tuple -> :gt
      true -> :eq
    end
  end

  @doc "Returns the highest glibc version in `versions`, or `nil` when empty."
  @spec max_glibc_version([String.t()]) :: String.t() | nil
  def max_glibc_version([]), do: nil

  def max_glibc_version(versions) when is_list(versions) do
    Enum.reduce(versions, fn candidate, current ->
      if compare_glibc_versions(candidate, current) == :gt, do: candidate, else: current
    end)
  end

  @doc """
  Checks a `{relative_path, required_glibc}` list against an optional `:max_glibc` limit.
  """
  @spec check_glibc_limit([{String.t(), String.t()}], String.t() | nil) ::
          :ok | {:error, {:glibc_too_new, String.t(), String.t(), [{String.t(), String.t()}]}}
  def check_glibc_limit(_file_versions, nil), do: :ok

  def check_glibc_limit(file_versions, max_allowed) do
    offenders =
      file_versions
      |> Enum.filter(fn {_path, version} ->
        compare_glibc_versions(version, max_allowed) == :gt
      end)
      |> Enum.sort_by(fn {path, version} -> {glibc_tuple(version), path} end, :desc)

    case offenders do
      [] ->
        :ok

      [{_path, highest} | _rest] ->
        {:error, {:glibc_too_new, highest, max_allowed, offenders}}
    end
  end

  # ── Command Builders ───────────────────────────────────────────────────────

  @doc "Command line for building a `.deb` without needing root or `fakeroot`."
  @spec dpkg_deb_command(Path.t(), Path.t()) :: command()
  def dpkg_deb_command(staging_dir, output_deb) do
    {"dpkg-deb", ["--root-owner-group", "--build", staging_dir, output_deb]}
  end

  @doc "Command line for computing shared-library dependencies for shipped ELF files."
  @spec dpkg_shlibdeps_command([Path.t()], [Path.t()], String.t()) :: command()
  def dpkg_shlibdeps_command(lib_dirs, elf_files, tool \\ "dpkg-shlibdeps") do
    lib_flags = Enum.map(lib_dirs, &("-l" <> &1))
    {tool, ["-O", "--ignore-missing-info"] ++ lib_flags ++ elf_files}
  end

  @doc "Command line for reading ELF symbol version requirements."
  @spec readelf_command(Path.t()) :: command()
  def readelf_command(elf_file), do: {"readelf", ["--version-info", elf_file]}

  @doc "Command line for stripping unneeded symbols from a shipped ELF file."
  @spec strip_command(Path.t()) :: command()
  def strip_command(elf_file), do: {"strip", ["--strip-unneeded", elf_file]}

  @doc "Command line for validating a `.desktop` entry."
  @spec desktop_validate_command(Path.t()) :: command()
  def desktop_validate_command(desktop_path), do: {"desktop-file-validate", [desktop_path]}

  @doc "Command line for validating an AppStream metainfo XML file."
  @spec metainfo_validate_command(Path.t()) :: command()
  def metainfo_validate_command(metainfo_path) do
    {"appstreamcli", ["validate", "--no-net", metainfo_path]}
  end

  @doc "Command line for running `lintian` on a built `.deb`."
  @spec lintian_command(Path.t()) :: command()
  def lintian_command(deb_path), do: {"lintian", ["--no-tag-display-limit", deb_path]}

  @doc "Command line for creating a gzipped tarball with root ownership."
  @spec tar_command(Path.t(), String.t(), Path.t()) :: command()
  def tar_command(parent_dir, stem, output_tarball) do
    {"tar", ["--owner=0", "--group=0", "-C", parent_dir, "-czf", output_tarball, stem]}
  end

  # ── Private: Validation ────────────────────────────────────────────────────

  defp validate_formats(formats) when is_list(formats) and formats != [] do
    case Enum.reject(formats, &(&1 in [:deb, :tarball])) do
      [] -> :ok
      unknown -> {:error, {:invalid_formats, unknown}}
    end
  end

  defp validate_formats(other), do: {:error, {:invalid_formats, other}}

  defp valid_identifier?(id) when is_binary(id) do
    byte_size(id) <= 251 and Regex.match?(@identifier_re, id)
  end

  defp valid_identifier?(_), do: false

  defp valid_otp_app?(otp_app) when is_binary(otp_app) do
    Regex.match?(@otp_app_re, otp_app)
  end

  defp valid_otp_app?(_), do: false

  defp valid_deb_version?(version) when is_binary(version) do
    Regex.match?(@deb_version_re, version)
  end

  defp valid_deb_version?(_), do: false

  defp valid_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        host != ""

      _other ->
        false
    end
  end

  defp valid_url?(_), do: false

  defp require_tools(formats, find_tool) do
    required =
      []
      |> append_if(:deb in formats, fn -> ["dpkg-deb", "dpkg-shlibdeps"] end)
      |> append_if(:tarball in formats, fn -> ["tar"] end)
      |> List.flatten()
      |> Enum.uniq()

    case Enum.find(required, &(find_tool.(&1) == nil)) do
      nil -> :ok
      tool -> {:error, {:missing_tool, tool, missing_tool_message(tool, :required)}}
    end
  end

  defp validate_release_dir(%App{release_dir: release_dir, otp_app: otp_app}) do
    launcher = Path.join([release_dir, "bin", otp_app])
    env_files = Path.wildcard(Path.join([release_dir, "releases", "*", "env.sh"]))

    cond do
      not File.dir?(release_dir) ->
        {:error, {:missing_release, release_dir}}

      not File.regular?(launcher) ->
        {:error, {:missing_release_launcher, launcher}}

      env_files == [] ->
        {:error,
         {:distribution_enabled,
          "no releases/*/env.sh found in #{release_dir}; add export RELEASE_DISTRIBUTION=none to rel/env.sh.eex"}}

      not Enum.any?(env_files, &disables_distribution?/1) ->
        {:error,
         {:distribution_enabled,
          "releases/*/env.sh must set RELEASE_DISTRIBUTION=none so a desktop app does not open Erlang distribution"}}

      true ->
        :ok
    end
  end

  defp disables_distribution?(env_file) do
    env_file
    |> File.read!()
    |> String.split(~r/\r?\n/)
    |> Enum.any?(fn line ->
      trimmed = String.trim(line)
      trimmed == "export RELEASE_DISTRIBUTION=none" or trimmed == "RELEASE_DISTRIBUTION=none"
    end)
  end

  defp discover_icons(%App{icons_dir: icons_dir, identifier: id}) do
    hicolor = Path.join(icons_dir, "hicolor")

    if File.dir?(hicolor) do
      pattern = Path.join([hicolor, "*x*", "apps", "#{id}.png"])

      rel_paths =
        pattern
        |> Path.wildcard()
        |> Enum.map(fn full -> Path.join("share/icons", Path.relative_to(full, icons_dir)) end)
        |> Enum.sort()

      case rel_paths do
        [] ->
          {:error,
           {:missing_icons,
            "no hicolor/<N>x<N>/apps/#{id}.png icons found under #{icons_dir}; generate them with mix gpui.icon --platforms"}}

        paths ->
          {:ok, paths}
      end
    else
      {:error,
       {:missing_icons,
        "no hicolor directory found under #{icons_dir}; generate icons with mix gpui.icon --platforms"}}
    end
  end

  defp resolve_arch(opts, find_tool) do
    case Keyword.get(opts, :arch) do
      arch when is_binary(arch) and arch != "" ->
        {:ok, arch}

      _missing ->
        detect_arch(find_tool)
    end
  end

  defp detect_arch(find_tool) do
    cond do
      find_tool.("dpkg") != nil ->
        case System.cmd("dpkg", ["--print-architecture"], stderr_to_stdout: true) do
          {out, 0} -> {:ok, String.trim(out)}
          {out, code} -> {:error, {:command_failed, "dpkg", code, String.trim(out)}}
        end

      find_tool.("uname") != nil ->
        case System.cmd("uname", ["-m"], stderr_to_stdout: true) do
          {out, 0} -> {:ok, normalize_uname_arch(String.trim(out))}
          {out, code} -> {:error, {:command_failed, "uname", code, String.trim(out)}}
        end

      true ->
        {:error, {:missing_tool, "dpkg", missing_tool_message("dpkg", :required)}}
    end
  end

  defp normalize_uname_arch("x86_64"), do: "amd64"
  defp normalize_uname_arch("aarch64"), do: "arm64"
  defp normalize_uname_arch(other), do: other

  # ── Private: Staging & Packaging ───────────────────────────────────────────

  defp run_with_staging(app, icon_files, arch, formats, output_dir, find_tool, opts) do
    staging =
      Path.join(
        System.tmp_dir!(),
        "hob_dev_linux_#{app.otp_app}_#{System.unique_integer([:positive])}"
      )

    try do
      File.mkdir_p!(staging)
      cleaned_release = Path.join(staging, "cleaned_release")
      copy_tree!(app.release_dir, cleaned_release)
      clean_release!(cleaned_release)

      elf_files = find_elf_files(cleaned_release)
      {strip_warnings, _stripped?} = maybe_strip(elf_files, find_tool)

      {glibc_warnings, min_glibc, glibc_files} =
        check_glibc(cleaned_release, elf_files, find_tool)

      with :ok <- check_glibc_limit(glibc_files, Keyword.get(opts, :max_glibc)),
           {:ok, desktop_check, desktop_warnings} <-
             validate_desktop_content(app, staging, find_tool, opts),
           {:ok, metainfo_check, metainfo_warnings} <-
             validate_metainfo_content(app, staging, find_tool, opts),
           {:ok, deb_out, depends, lintian_check, lintian_warnings} <-
             maybe_build_deb(
               app,
               cleaned_release,
               icon_files,
               arch,
               formats,
               output_dir,
               staging,
               find_tool,
               opts
             ),
           {:ok, tarball_out} <-
             maybe_build_tarball(
               app,
               cleaned_release,
               icon_files,
               arch,
               formats,
               output_dir,
               staging,
               find_tool,
               opts
             ) do
        {:ok,
         %{
           deb: deb_out,
           tarball: tarball_out,
           min_glibc: min_glibc,
           glibc_files: glibc_files,
           depends: depends,
           warnings:
             strip_warnings ++
               glibc_warnings ++ desktop_warnings ++ metainfo_warnings ++ lintian_warnings,
           checks: %{
             desktop_file: desktop_check,
             metainfo: metainfo_check,
             lintian: lintian_check
           }
         }}
      end
    after
      File.rm_rf!(staging)
    end
  end

  defp copy_tree!(src, dst) do
    File.mkdir_p!(dst)

    src
    |> File.ls!()
    |> Enum.each(fn entry ->
      src_path = Path.join(src, entry)
      dst_path = Path.join(dst, entry)

      case File.lstat!(src_path) do
        %File.Stat{type: :symlink} ->
          target = File.read_link!(src_path)
          File.ln_s!(target, dst_path)

        %File.Stat{type: :directory} ->
          copy_tree!(src_path, dst_path)

        %File.Stat{type: :regular, mode: mode} ->
          File.cp!(src_path, dst_path)
          File.chmod!(dst_path, Bitwise.band(mode, 0o777))
      end
    end)
  end

  defp clean_release!(release_dir) do
    Enum.each(@stray_artifacts, fn rel ->
      File.rm(Path.join(release_dir, rel))
    end)

    native_dirs =
      Path.wildcard(Path.join([release_dir, "lib", "gpui_native-*", "priv", "native"])) ++
        Path.wildcard(Path.join([release_dir, "lib", "hob_native-*", "priv", "native"]))

    Enum.each(native_dirs, fn dir ->
      entries = File.ls!(dir)

      Enum.each(entries, fn name ->
        full = Path.join(dir, name)
        rel = Path.relative_to(full, release_dir)

        if native_drop_reason(rel, entries) != nil do
          File.rm(full)
        end
      end)
    end)

    release_dir
    |> Path.join("erts-*/bin/*")
    |> Path.wildcard()
    |> Enum.each(fn full ->
      rel = Path.relative_to(full, release_dir)

      if File.regular?(full) and debug_emulator?(rel) do
        File.rm(full)
      end
    end)
  end

  defp find_elf_files(root) do
    root
    |> walk_regular_files()
    |> Enum.filter(&elf_file?/1)
    |> Enum.sort()
  end

  defp walk_regular_files(dir) do
    dir
    |> File.ls!()
    |> Enum.flat_map(fn entry ->
      path = Path.join(dir, entry)

      case File.lstat!(path) do
        %File.Stat{type: :directory} -> walk_regular_files(path)
        %File.Stat{type: :regular} -> [path]
        %File.Stat{} -> []
      end
    end)
  end

  defp elf_file?(path) do
    case File.open(path, [:read, :binary], fn io -> IO.binread(io, 4) end) do
      {:ok, @elf_magic} -> true
      _other -> false
    end
  end

  defp maybe_strip(elf_files, find_tool) do
    if find_tool.("strip") == nil do
      {[missing_tool_message("strip", :optional)], false}
    else
      warnings =
        Enum.flat_map(elf_files, fn path ->
          if String.ends_with?(path, ".so") or Regex.match?(~r"/erts-[^/]+/bin/", path) do
            {cmd, args} = strip_command(path)

            case System.cmd(cmd, args, stderr_to_stdout: true) do
              {_out, 0} -> []
              {out, _code} -> ["strip failed for #{Path.basename(path)}: #{String.trim(out)}"]
            end
          else
            []
          end
        end)

      {warnings, true}
    end
  end

  defp check_glibc(release_dir, elf_files, find_tool) do
    if find_tool.("readelf") == nil do
      {[missing_tool_message("readelf", :optional)], nil, []}
    else
      file_versions =
        Enum.flat_map(elf_files, fn path ->
          {cmd, args} = readelf_command(path)

          case System.cmd(cmd, args, env: [{"LC_ALL", "C"}], stderr_to_stdout: true) do
            {out, 0} ->
              case max_glibc_version(parse_glibc_versions(out)) do
                nil -> []
                version -> [{Path.relative_to(path, release_dir), version}]
              end

            _failed ->
              []
          end
        end)

      highest =
        file_versions
        |> Enum.map(&elem(&1, 1))
        |> max_glibc_version()

      {[], highest, Enum.sort_by(file_versions, fn {p, v} -> {glibc_tuple(v), p} end, :desc)}
    end
  end

  defp validate_desktop_content(app, staging, find_tool, opts) do
    path = Path.join(staging, "#{app.identifier}.desktop")
    File.write!(path, desktop_entry(app, opts))

    if find_tool.("desktop-file-validate") == nil do
      msg = missing_tool_message("desktop-file-validate", :optional)
      {:ok, {:skipped, msg}, [msg]}
    else
      {cmd, args} = desktop_validate_command(path)

      case System.cmd(cmd, args, stderr_to_stdout: true) do
        {_out, 0} -> {:ok, :ok, []}
        {out, _code} -> {:error, {:invalid_desktop_file, String.trim(out)}}
      end
    end
  end

  defp validate_metainfo_content(app, staging, find_tool, opts) do
    path = Path.join(staging, "#{app.identifier}.metainfo.xml")
    File.write!(path, metainfo_xml(app, opts))

    if find_tool.("appstreamcli") == nil do
      msg = missing_tool_message("appstreamcli", :optional)
      {:ok, {:skipped, msg}, [msg]}
    else
      {cmd, args} = metainfo_validate_command(path)

      case System.cmd(cmd, args, stderr_to_stdout: true) do
        {_out, 0} -> {:ok, :ok, []}
        {out, _code} -> {:error, {:invalid_metainfo, String.trim(out)}}
      end
    end
  end

  defp maybe_build_deb(
         app,
         cleaned_release,
         icon_files,
         arch,
         formats,
         output_dir,
         staging,
         find_tool,
         opts
       ) do
    if :deb in formats do
      build_deb(app, cleaned_release, icon_files, arch, output_dir, staging, find_tool, opts)
    else
      {:ok, nil, nil, {:skipped, "deb format not requested"}, []}
    end
  end

  defp build_deb(app, cleaned_release, icon_files, arch, output_dir, staging, find_tool, opts) do
    deb_root = Path.join(staging, "deb")
    opt_app_dir = Path.join([deb_root, "opt", app.otp_app])
    bin_path = Path.join([deb_root, "usr/bin", app.otp_app])
    desktop_path = Path.join([deb_root, "usr/share/applications", "#{app.identifier}.desktop"])
    metainfo_path = Path.join([deb_root, "usr/share/metainfo", "#{app.identifier}.metainfo.xml"])
    debian_dir = Path.join(deb_root, "DEBIAN")

    File.mkdir_p!(Path.join(deb_root, "opt"))
    File.mkdir_p!(Path.dirname(bin_path))
    File.mkdir_p!(Path.dirname(desktop_path))
    File.mkdir_p!(Path.dirname(metainfo_path))
    File.mkdir_p!(debian_dir)
    File.chmod!(debian_dir, 0o755)

    copy_tree!(cleaned_release, opt_app_dir)
    write_executable!(bin_path, launcher_script(app, :system))
    File.write!(desktop_path, desktop_entry(app, opts))
    File.chmod!(desktop_path, 0o644)
    File.write!(metainfo_path, metainfo_xml(app, opts))
    File.chmod!(metainfo_path, 0o644)
    copy_icons!(app.icons_dir, Path.join(deb_root, "usr"), icon_files)
    normalize_dir_modes!(deb_root)

    with {:ok, pkg} <- deb_package_name(app.otp_app),
         {:ok, depends} <- compute_shlibdeps(pkg, arch, opt_app_dir, staging),
         installed_size_kb = directory_size_kb(deb_root),
         {:ok, control} <-
           control_file(
             app,
             Keyword.merge(opts,
               arch: arch,
               installed_size_kb: installed_size_kb,
               depends: depends
             )
           ),
         {:ok, filename} <- deb_filename(app, arch),
         :ok <- write_control!(debian_dir, control),
         output_deb = Path.join(output_dir, filename),
         {cmd, args} = dpkg_deb_command(deb_root, output_deb),
         :ok <- run_required(cmd, args) do
      {lintian_check, lintian_warnings} = maybe_run_lintian(output_deb, find_tool)
      {:ok, output_deb, depends, lintian_check, lintian_warnings}
    end
  end

  defp write_control!(debian_dir, control) do
    path = Path.join(debian_dir, "control")
    File.write!(path, control)
    File.chmod!(path, 0o644)
    :ok
  end

  defp compute_shlibdeps(pkg, arch, opt_app_dir, staging) do
    work = Path.join(staging, "shlibdeps")
    File.mkdir_p!(Path.join(work, "debian"))

    File.write!(
      Path.join([work, "debian", "control"]),
      "Source: #{pkg}\n\nPackage: #{pkg}\nArchitecture: #{arch}\n"
    )

    elf_files = find_elf_files(opt_app_dir)

    lib_dirs =
      elf_files
      |> Enum.filter(fn path ->
        base = Path.basename(path)
        String.ends_with?(base, ".so") or String.contains?(base, ".so.")
      end)
      |> Enum.map(&Path.dirname/1)
      |> Enum.uniq()
      |> Enum.sort()

    {cmd, args} = dpkg_shlibdeps_command(lib_dirs, elf_files)

    case System.cmd(cmd, args, cd: work, env: [{"LC_ALL", "C"}], stderr_to_stdout: true) do
      {out, 0} ->
        case parse_shlibdeps(out) do
          {:ok, deps} -> {:ok, deps}
          {:error, :no_shlibdeps} -> {:error, {:no_shlibdeps, String.trim(out)}}
        end

      {out, code} ->
        {:error, {:command_failed, cmd, code, String.trim(out)}}
    end
  end

  defp maybe_run_lintian(deb_path, find_tool) do
    if find_tool.("lintian") == nil do
      msg = missing_tool_message("lintian", :optional)
      {{:skipped, msg}, [msg]}
    else
      {cmd, args} = lintian_command(deb_path)

      case System.cmd(cmd, args, stderr_to_stdout: true) do
        {_out, 0} -> {:ok, []}
        {out, _code} -> {:ok, ["lintian reported issues:\n" <> String.trim(out)]}
      end
    end
  end

  defp maybe_build_tarball(
         app,
         cleaned_release,
         icon_files,
         arch,
         formats,
         output_dir,
         staging,
         _find_tool,
         opts
       ) do
    if :tarball in formats do
      stem = tarball_stem(app, arch)
      parent = Path.join(staging, "tar")
      root = Path.join(parent, stem)
      bin_path = Path.join([root, "bin", app.otp_app])
      desktop_path = Path.join([root, "share/applications", "#{app.identifier}.desktop"])
      metainfo_path = Path.join([root, "share/metainfo", "#{app.identifier}.metainfo.xml"])

      File.mkdir_p!(Path.join(root, "lib"))
      File.mkdir_p!(Path.dirname(bin_path))
      File.mkdir_p!(Path.dirname(desktop_path))
      File.mkdir_p!(Path.dirname(metainfo_path))

      copy_tree!(cleaned_release, Path.join([root, "lib", app.otp_app]))
      write_executable!(bin_path, launcher_script(app, :relative))
      File.write!(desktop_path, desktop_entry(app, opts))
      File.chmod!(desktop_path, 0o644)
      File.write!(metainfo_path, metainfo_xml(app, opts))
      File.chmod!(metainfo_path, 0o644)
      copy_icons!(app.icons_dir, root, icon_files)
      write_executable!(Path.join(root, "install.sh"), install_script(app, icon_files))
      write_executable!(Path.join(root, "uninstall.sh"), uninstall_script(app, icon_files))
      normalize_dir_modes!(root)

      output_tarball = Path.join(output_dir, stem <> ".tar.gz")
      {cmd, args} = tar_command(parent, stem, output_tarball)

      case run_required(cmd, args) do
        :ok -> {:ok, output_tarball}
        {:error, _reason} = err -> err
      end
    else
      {:ok, nil}
    end
  end

  defp copy_icons!(icons_dir, target_root, icon_rel_paths) do
    Enum.each(icon_rel_paths, fn rel ->
      source_rel = String.replace_prefix(rel, "share/icons/", "")
      src = Path.join(icons_dir, source_rel)
      dst = Path.join(target_root, rel)
      File.mkdir_p!(Path.dirname(dst))
      File.cp!(src, dst)
      File.chmod!(dst, 0o644)
    end)
  end

  defp write_executable!(path, content) do
    File.write!(path, content)
    File.chmod!(path, 0o755)
  end

  defp normalize_dir_modes!(dir) do
    File.chmod!(dir, 0o755)

    dir
    |> File.ls!()
    |> Enum.each(fn entry ->
      path = Path.join(dir, entry)

      case File.lstat!(path) do
        %File.Stat{type: :directory} -> normalize_dir_modes!(path)
        _other -> :ok
      end
    end)
  end

  defp directory_size_kb(dir) do
    bytes =
      dir
      |> walk_regular_files()
      |> Enum.reduce(0, fn path, total ->
        total + File.stat!(path).size
      end)

    max(div(bytes + 1023, 1024), 1)
  end

  defp run_required(cmd, args) do
    case System.cmd(cmd, args, stderr_to_stdout: true) do
      {_out, 0} -> :ok
      {out, code} -> {:error, {:command_failed, cmd, code, String.trim(out)}}
    end
  end

  # ── Private: Text Helpers ──────────────────────────────────────────────────

  defp version_needs_section(output) do
    output
    |> String.split(~r/\r?\n/)
    |> Enum.drop_while(&(not String.starts_with?(&1, @version_needs_header)))
    |> Enum.drop(1)
    |> Enum.take_while(fn line ->
      trimmed = String.trim(line)
      trimmed != "" and not Regex.match?(~r/^Version .+ section /, trimmed)
    end)
    |> Enum.join("\n")
  end

  defp glibc_tuple(version) do
    parts =
      version
      |> String.split(".")
      |> Enum.map(&String.to_integer/1)

    case parts do
      [major, minor] -> {major, minor, 0}
      [major, minor, patch] -> {major, minor, patch}
    end
  end

  defp normalize_categories([]), do: ["Utility"]
  defp normalize_categories(categories), do: categories

  defp summary_text(%App{name: name, description: desc}) do
    line = first_line(desc)
    if line == "", do: name, else: line
  end

  defp first_line(text) do
    text
    |> to_string()
    |> String.split(~r/\r?\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.find("", &(&1 != ""))
  end

  defp description_paragraphs(%App{name: name, description: desc}) do
    paragraphs =
      desc
      |> to_string()
      |> String.split(~r/\r?\n\s*\r?\n/)
      |> Enum.map(fn chunk ->
        chunk
        |> String.split(~r/\r?\n/)
        |> Enum.map_join(" ", &String.trim/1)
        |> String.trim()
      end)
      |> Enum.reject(&(&1 == ""))

    if paragraphs == [], do: [name], else: paragraphs
  end

  defp single_line(value) do
    value
    |> to_string()
    |> String.replace(~r/[\r\n]+/, " ")
    |> String.trim()
  end

  defp drop_leading_blanks(lines), do: Enum.drop_while(lines, &(&1 == ""))

  defp drop_trailing_blanks(lines) do
    lines
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp append_if(list, true, fun), do: list ++ List.wrap(fun.())
  defp append_if(list, false, _fun), do: list
end
