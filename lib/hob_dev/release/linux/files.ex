defmodule HobDev.Release.Linux.Files do
  @moduledoc """
  The text files in a Linux package: desktop entry, AppStream metainfo, Debian control file, and
  the scripts that start, install and remove the app.

  `check/1` comes first: the other functions rely on what it refuses, and quote or escape the
  rest for the file they write.
  """

  alias HobDev.Release.App

  # `\z`, because `$` also matches before a final newline, which would end up in a path.
  @otp_app ~r/\A[a-z][a-z0-9_]+\z/
  @identifier ~r/\A[A-Za-z0-9][A-Za-z0-9-]*(\.[A-Za-z0-9_-]+)+\z/
  @category ~r/\A[A-Za-z0-9-]+\z/

  # File names end at 255 bytes, and `.metainfo.xml` is added to the identifier.
  @longest_identifier 240

  @launch ~S"""
  here=$(dirname "$(readlink -f "$0")")

  # What another Elixir app that starts this one, or a developer's shell, has set for Erlang. It
  # would send the release to that app's version and configuration, or turn distribution on.
  for name in $(env | LC_ALL=C sed -nE 's/^((RELEASE|ERL|ELIXIR)_[A-Za-z0-9_]*)=.*/\1/p'); do
    unset "$name"
  done

  # The installed release can be read-only, and a release writes its evaluated configuration to
  # RELEASE_TMP at each start. Never /tmp: another user could make the folder there first and
  # change the configuration this app then runs.
  cache=${XDG_CACHE_HOME:-$HOME/.cache}/$app
  if [ -w "${XDG_RUNTIME_DIR:-}" ]; then
    # With the user's number, so that a start with sudo doesn't leave a folder of root's in the
    # way of the next one.
    RELEASE_TMP=$XDG_RUNTIME_DIR/$app-$(id -u)
  else
    RELEASE_TMP=$cache/tmp
  fi
  mkdir -p "$cache"
  mkdir -p -m 700 "$RELEASE_TMP"
  # Otherwise a crash dump lands in whatever folder the desktop started the app in.
  ERL_CRASH_DUMP=$cache/erl_crash.dump

  # A desktop app has no use for Erlang distribution: no epmd, no node name, no cookie that
  # would let another program control it.
  RELEASE_DISTRIBUTION=none
  export RELEASE_TMP ERL_CRASH_DUMP RELEASE_DISTRIBUTION

  exec "$here/bin/$app" start
  """

  # What install.sh and uninstall.sh share. Everything of theirs is in lib/.<identifier>:
  #
  #   a, b     the release, in one of the two; lib/<app> is a link to that one. install/ in it
  #            has a copy of each file that went to share/.
  #   record   the prefix, then the folders that weren't there before
  #
  # A link changes in one step, so an update that is stopped anywhere leaves the old version or
  # the new one, and whatever else is in there can go.
  @installer_common ~S"""
  fail() {
    printf '%s\n' "$1" >&2
    exit 1
  }

  exists() { [ -e "$1" ] || [ -L "$1" ]; }

  # The files for share/ that the release in $1 brings.
  shared() {
    if [ -d "$1/install" ]; then (cd "$1/install" && find share -type f | LC_ALL=C sort); fi
  }

  # Whether $1 below the prefix is as install.sh wrote it. Otherwise it is the person's, also if
  # it began as ours.
  ours() {
    [ -f "$prefix/$1" ] && [ ! -L "$prefix/$1" ] &&
      { cmp -s "$prefix/$1" "$own/a/install/$1" || cmp -s "$prefix/$1" "$own/b/install/$1"; }
  }

  our_link() {
    case $(readlink "$link") in
      "$prefix/lib/$app/launch" | "$was/lib/$app/launch") return 0 ;;
    esac
    return 1
  }

  # The folder may have been moved since; then the recorded paths have too.
  read_record() {
    was=$(head -n 1 "$own/record")
    made=$(sed 1d "$own/record" | while IFS= read -r folder; do
      case $folder in "$was"/*) folder=$prefix${folder#"$was"} ;; esac
      printf '%s\n' "$folder"
    done)
  }

  # Deepest first. rmdir leaves a folder with something in it.
  remove_folders() {
    printf '%s\n' "$made" | while IFS= read -r folder; do
      if [ -d "$folder" ]; then rmdir "$folder" 2> /dev/null || :; fi
    done
  }

  # Desktops look for new icons when the theme folder's time changes. A cache is refreshed but
  # never made: GTK trusts one that is there, and would miss the icons other apps add later.
  refresh_icons() {
    icons=$prefix/share/icons/hicolor
    if [ ! -d "$icons" ]; then return; fi
    touch "$icons"
    if [ -f "$icons/icon-theme.cache" ] && command -v gtk-update-icon-cache > /dev/null; then
      gtk-update-icon-cache -q -f -t "$icons" || :
    fi
  }

  """

  @install ~S"""
  # Installs the app for one user, without root: ./install.sh [folder], ~/.local by default.
  # Over an earlier version, it replaces it.
  case ${1-$HOME/.local} in
    "" | -*) fail "Usage: ./install.sh [folder]" ;;
  esac
  prefix=$(readlink -m -- "${1-$HOME/.local}")
  prefix=${prefix%/}
  # Folders the app wouldn't start from. The desktop entry format has no = in a program's path,
  # GNOME doesn't find a program with a % in it, however it is written, and the release's own
  # script reads \b and the like as escapes. A line break would end the Exec= line.
  case ${1-}$prefix in
    *[%=\\[:cntrl:]]*) fail "Can't install into a folder with %, =, \\ or a line break in its name." ;;
  esac

  source=$(dirname "$(readlink -f "$0")")/$app
  own=$prefix/lib/.$id
  home=$prefix/lib/$app
  link=$prefix/bin/$app
  was=$prefix
  made=
  if [ -f "$own/record" ]; then read_record; fi
  current=
  case $(readlink "$home") in
    ".$id/a") current=a ;;
    ".$id/b") current=b ;;
  esac
  next=a
  if [ "$current" = a ]; then next=b; fi

  # Nothing is written before these checks.
  free() { fail "$1 is there already, and this script didn't put it there. Nothing was changed."; }
  if exists "$home" && [ -z "$current" ]; then free "$home"; fi
  if exists "$link" && ! our_link; then free "$link"; fi
  for file in $(shared "$source"); do
    if exists "$prefix/$file" && ! ours "$file"; then
      # One that the installed version brought and the person changed stays as it is.
      [ -n "$current" ] && [ -f "$own/$current/install/$file" ] || free "$prefix/$file"
    fi
  done

  # Written down before any is made, for uninstall.sh to remove once they are empty.
  made=$({
    printf '%s\n' "$made"
    for file in "lib/$app" "bin/$app" $(shared "$source") $(shared "$own/a") $(shared "$own/b"); do
      folder=$prefix/${file%/*}
      while [ -n "$folder" ] && [ ! -d "$folder" ]; do
        printf '%s\n' "$folder"
        folder=${folder%/*}
      done
    done
  } | sed '/^$/d' | LC_ALL=C sort -ru)
  record() {
    printf '%s\n' "$1" "$made" > "$own/record.new"
    mv "$own/record.new" "$own/record"
  }

  # Makes bin/ and share/ those of the release in $1, and removes the one in $2.
  settle() {
    for file in $(shared "$own/$1"); do
      folder=$prefix/${file%/*}
      rm -f "$folder/.$id.new"
      if ! exists "$prefix/$file" || ours "$file"; then
        if ! cmp -s "$own/$1/install/$file" "$prefix/$file"; then
          mkdir -p "$folder"
          cp "$own/$1/install/$file" "$folder/.$id.new"
          mv "$folder/.$id.new" "$prefix/$file"
        fi
      fi
    done
    if [ "$(readlink "$link")" != "$home/launch" ]; then
      mkdir -p "$prefix/bin"
      rm -f "$prefix/bin/.$id.new"
      ln -s "$home/launch" "$prefix/bin/.$id.new"
      mv -T "$prefix/bin/.$id.new" "$link"
    fi
    for file in $(shared "$own/$2"); do
      rm -f "$prefix/${file%/*}/.$id.new"
      if [ ! -f "$own/$1/install/$file" ] && ours "$file"; then rm -f "$prefix/$file"; fi
    done
    rm -rf "$own/$2"
    remove_folders
    refresh_icons
  }

  # A failure, a full disk for one, leaves what was there before.
  copying=
  undo() {
    if [ "$(readlink "$home")" = ".$id/$next" ]; then
      return
    elif [ -z "$current" ]; then
      rm -rf "$own"
      remove_folders
    elif [ -n "$copying" ]; then
      rm -rf "$own/$next"
    fi
  }
  trap undo EXIT
  trap 'exit 1' HUP INT TERM

  mkdir -p "$own"
  record "$was"
  # First what an earlier run didn't get to, if it was stopped.
  if [ -n "$current" ]; then settle "$current" "$next"; else rm -rf "$own/a" "$own/b"; fi

  copying=yes
  cp -R "$source" "$own/$next"
  # Exec= quotes ", ` and $ with a backslash, and the file format doubles each backslash.
  entry=install/share/applications/$id.desktop
  quoted=$(printf '%s' "$link" | sed 's/["`$]/\\\\&/g') awk '
    /^Exec=/ { print "Exec=\"" ENVIRON["quoted"] "\""; next }
    { print }
  ' "$source/$entry" > "$own/$next/$entry"

  rm -f "$own/link"
  ln -s ".$id/$next" "$own/link"
  mv -T "$own/link" "$home"
  settle "$next" "${current:-b}"
  record "$prefix"

  for file in $(shared "$own/$next"); do
    ours "$file" || printf '%s\n' "$prefix/$file was changed since it was installed. It stays as it is."
  done
  printf '%s\n' "$name is installed. Start it from your applications, or with $link" \
    "To remove it, run $home/uninstall.sh"
  """

  @uninstall ~S"""
  # Removes what install.sh installed. Settings, documents and logs stay.
  here=$(dirname "$(readlink -f "$0")")
  own=${here%/*}
  [ "${own##*/}" = ".$id" ] && [ -f "$own/record" ] ||
    fail "$name isn't installed in $here. Nothing was removed."
  prefix=$(head -n 1 "$own/record")
  if [ ! "$prefix/lib/.$id" -ef "$own" ]; then prefix=${own%/lib/*}; fi
  read_record
  home=$prefix/lib/$app
  link=$prefix/bin/$app

  if our_link; then rm -f "$link"; fi
  rm -f "$prefix/bin/.$id.new"
  for file in $({ shared "$own/a"; shared "$own/b"; } | sort -u); do
    rm -f "$prefix/${file%/*}/.$id.new"
    if ours "$file"; then
      rm -f "$prefix/$file"
    elif exists "$prefix/$file"; then
      printf '%s\n' "$prefix/$file was changed since it was installed. It stays: delete it if you don't need it."
    fi
  done
  remove_folders
  refresh_icons

  # This script and the copies in install/ go last, so that it can be run again if it is stopped.
  for version in a b; do
    if [ ! "$own/$version" -ef "$here" ]; then rm -rf "$own/$version"; fi
  done
  find "$here" -mindepth 1 -maxdepth 1 ! -name uninstall.sh ! -name install -exec rm -rf {} +
  case $(readlink "$home") in
    ".$id/a" | ".$id/b") rm -f "$home" ;;
  esac
  rm -rf "$own"
  remove_folders

  printf '%s\n' "$name is removed."
  """

  @doc "Refuses an app whose fields can't be written into the package, saying which one and why."
  @spec check(App.t()) :: :ok | {:error, String.t()}
  def check(%App{} = app) do
    [
      {line?(app.name), "name must be one line of text"},
      {line?(app.publisher), "publisher must be one line of text"},
      {text?(app.description), "description must be text without control characters"},
      {app.otp_app =~ @otp_app,
       "otp_app must be two or more lowercase letters, digits and underscores, starting with a letter"},
      {app.identifier =~ @identifier and byte_size(app.identifier) <= @longest_identifier,
       "identifier must be a reverse-DNS name such as com.example.my-notes"},
      {match?({:ok, _version}, Version.parse(app.version)),
       "version must be a semantic version such as 1.2.0 or 1.2.0-rc.1"},
      {Enum.all?(app.categories, &(&1 =~ @category)),
       "categories must be freedesktop.org menu categories such as Office"},
      {app.homepage == nil or web_address?(app.homepage),
       "homepage must be an http or https address"}
    ]
    |> Enum.find(fn {good?, _message} -> not good? end)
    |> case do
      nil -> :ok
      {false, message} -> {:error, "Can't package #{inspect(app.name)}: #{message}"}
    end
  end

  @doc "Whether `text` is one line that a header or a script can hold."
  @spec line?(String.t()) :: boolean()
  def line?(text),
    do: String.printable?(text) and text =~ ~r/\S/ and not (text =~ ~r/[\x00-\x1F\x7F]/)

  # XML 1.0 has no way to write the control characters refused here.
  defp text?(text),
    do: String.printable?(text) and not (text =~ ~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/)

  defp web_address?(address) do
    case URI.new(address) do
      {:ok, %URI{scheme: scheme, host: host}} ->
        scheme in ["http", "https"] and host not in [nil, ""]

      {:error, _part} ->
        false
    end
  end

  @doc "The Debian package's name. Debian allows no underscores."
  @spec package_name(App.t()) :: String.t()
  def package_name(%App{otp_app: otp_app}), do: String.replace(otp_app, "_", "-")

  @doc """
  The Debian version for a semantic version: `1.2.0-rc.1` becomes `1.2.0~rc.1`.

  Debian reads what follows a hyphen as a package revision, which would sort 1.2.0-rc.1 after
  1.2.0 and leave everyone who tried it there. `~` sorts before the end of the version.
  """
  @spec debian_version(String.t()) :: String.t()
  def debian_version(version) do
    [release | build] = String.split(version, "+", parts: 2)

    [String.replace(release, "-", "~", global: false) | build]
    |> Enum.join("+")
    |> String.replace("-", ".")
  end

  @doc """
  The desktop entry, starting the app from `/usr/bin`; `install.sh` puts its own path there.

  `StartupWMClass` and the file's name are the identifier, which is also the window's X11
  `WM_CLASS` and Wayland `app_id`. Without that the dock shows a second, nameless icon.
  """
  @spec desktop_entry(App.t()) :: String.t()
  def desktop_entry(%App{} = app) do
    """
    [Desktop Entry]
    Type=Application
    Name=#{desktop_string(String.trim(app.name))}
    Comment=#{desktop_string(summary(app))}
    Exec=/usr/bin/#{app.otp_app}
    Icon=#{app.identifier}
    Terminal=false
    Categories=#{Enum.map_join(categories(app), &(&1 <> ";"))}
    StartupNotify=true
    StartupWMClass=#{app.identifier}
    """
  end

  # Only the backslash is left to escape: these values are single lines without control
  # characters or outer spaces.
  defp desktop_string(text), do: String.replace(text, "\\", "\\\\")

  @doc "The AppStream metainfo, which software centres read. `date` is the release's."
  @spec metainfo_xml(App.t(), Date.t()) :: String.t()
  def metainfo_xml(%App{} = app, date) do
    paragraphs =
      case paragraphs(app) do
        [] -> [summary(app)]
        paragraphs -> paragraphs
      end

    homepage =
      if app.homepage,
        do: [~s(  <url type="homepage">#{escape_xml(app.homepage)}</url>)],
        else: []

    Enum.join(
      [
        ~s(<?xml version="1.0" encoding="UTF-8"?>),
        ~s(<component type="desktop-application">),
        "  <id>#{app.identifier}</id>",
        "  <metadata_license>CC0-1.0</metadata_license>",
        "  <name>#{escape_xml(String.trim(app.name))}</name>",
        "  <summary>#{escape_xml(summary(app))}</summary>",
        "  <developer_name>#{escape_xml(String.trim(app.publisher))}</developer_name>",
        "  <description>",
        Enum.map_join(paragraphs, "\n", &"    <p>#{escape_xml(&1)}</p>"),
        "  </description>",
        ~s(  <launchable type="desktop-id">#{app.identifier}.desktop</launchable>)
      ] ++
        homepage ++
        [
          "  <categories>",
          Enum.map_join(categories(app), "\n", &"    <category>#{&1}</category>"),
          "  </categories>",
          "  <releases>",
          ~s(    <release version="#{app.version}" date="#{date}"/>),
          "  </releases>",
          "</component>"
        ],
      "\n"
    ) <> "\n"
  end

  @doc "Escapes `text` for an XML element or a quoted attribute."
  @spec escape_xml(String.t()) :: String.t()
  def escape_xml(text) do
    String.replace(text, ["&", "<", ">", "\"", "'"], fn
      "&" -> "&amp;"
      "<" -> "&lt;"
      ">" -> "&gt;"
      "\"" -> "&quot;"
      "'" -> "&apos;"
    end)
  end

  @doc "The `DEBIAN/control` file."
  @spec control(App.t(), %{
          arch: String.t(),
          depends: String.t(),
          installed_kb: pos_integer(),
          maintainer: String.t()
        }) :: String.t()
  def control(%App{} = app, fields) do
    homepage = if app.homepage, do: "Homepage: #{app.homepage}\n", else: ""
    body = app |> paragraphs() |> Enum.map_join("\n .", &"\n #{&1}")

    # GPUI opens the Vulkan loader while running, so dpkg-shlibdeps can't see it. By name, as
    # NVIDIA's driver doesn't bring it. Not in Depends, as GPUI can also draw with OpenGL.
    """
    Package: #{package_name(app)}
    Version: #{debian_version(app.version)}
    Architecture: #{fields.arch}
    Maintainer: #{String.trim(fields.maintainer)}
    Installed-Size: #{fields.installed_kb}
    Depends: #{fields.depends}
    Recommends: libvulkan1, mesa-vulkan-drivers
    Section: utils
    Priority: optional
    #{homepage}Description: #{summary(app)}#{body}
    """
  end

  @doc "Quotes `text` as one word for `sh`."
  @spec shell_quote(String.t()) :: String.t()
  def shell_quote(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"

  @doc """
  `launch`, at the root of the packaged release: starts the app with everything it writes in the
  user's own folders. `/usr/bin/<otp_app>` and `<prefix>/bin/<otp_app>` are links to it.
  """
  @spec launch_script(App.t()) :: String.t()
  def launch_script(%App{} = app), do: "#!/bin/sh\nset -eu\napp=#{app.otp_app}\n" <> @launch

  @doc "`install.sh`, at the root of the tarball beside the release."
  @spec install_script(App.t()) :: String.t()
  def install_script(%App{} = app), do: installer_start(app) <> @install

  @doc """
  `uninstall.sh`, inside the release. It takes no folder: it knows where it was installed, so it
  can't be pointed at the wrong one.
  """
  @spec uninstall_script(App.t()) :: String.t()
  def uninstall_script(%App{} = app), do: installer_start(app) <> @uninstall

  defp installer_start(app) do
    """
    #!/bin/sh
    set -eu
    name=#{shell_quote(String.trim(app.name))}
    app=#{app.otp_app}
    id=#{app.identifier}

    """ <> @installer_common
  end

  defp categories(%App{categories: []}), do: ["Utility"]
  defp categories(%App{categories: categories}), do: categories

  # The description's first line, as in a commit message; an app without one has its name.
  defp summary(app) do
    case app.description
         |> String.trim()
         |> String.split(~r/\R/u, parts: 2)
         |> hd()
         |> squish() do
      "" -> String.trim(app.name)
      summary -> summary
    end
  end

  defp paragraphs(app) do
    app.description
    |> String.trim()
    |> String.split(~r/\R/u, parts: 2)
    |> Enum.drop(1)
    |> Enum.flat_map(&String.split(&1, ~r/\R\s*\R/u))
    |> Enum.map(&squish/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp squish(text), do: text |> String.split() |> Enum.join(" ")
end
