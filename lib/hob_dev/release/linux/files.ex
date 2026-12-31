defmodule HobDev.Release.Linux.Files do
  @moduledoc """
  The text files in a Linux package: desktop entry, AppStream metainfo, Debian control file, and
  the scripts that start, install and remove the app.

  `check/1` comes first: the other functions rely on what it refuses, and quote or escape the
  rest for the file they write.
  """

  alias HobDev.Release.App
  alias HobDev.Release.XML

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
  # would let another program control it. bin/erl makes sure of it.
  RELEASE_DISTRIBUTION=none
  export RELEASE_TMP ERL_CRASH_DUMP RELEASE_DISTRIBUTION

  exec "$here/bin/$app" start
  """

  # In place of the release's own erts-*/bin/erl, which becomes erl-start. env.sh, vm.args, the
  # files that vm.args includes and half a dozen variables can all name a node, so none of them is
  # read here: erlexec itself says what the emulator would get.
  @erl ~S"""
  #!/bin/sh
  # Starts Erlang, unless that would start a node that other programs can connect to.
  set -eu
  here=$(dirname "$0")
  # erlexec starts epmd as soon as it reads a name, also when it only lists the arguments.
  arguments=$("$here/erl-start" -start_epmd false -emu_args_exit "$@")
  # Everywhere, also after -extra, where a name would only be the app's: an argument with a line
  # break in it can look like -extra, and launch passes none on.
  if printf '%s\n' "$arguments" | grep -qxE -e '-s?name'; then
    echo "Not started: env.sh, vm.args or a variable turns Erlang distribution on (-name or -sname)." >&2
    exit 1
  fi
  """

  # What install.sh and uninstall.sh share. Everything of theirs is in lib/.<identifier>:
  #
  #   a, b     the release, in one of the two; lib/<app> is a link to that one. install/ in it
  #            has a copy of each file that went to share/.
  #   record   whose folder this is, the prefix, and the folders that weren't there before
  #   temp     the path of the file that is being put somewhere else
  #
  # A link changes in one step, so an update that is stopped anywhere leaves the old version or
  # the new one, and whatever else is in there can go.
  #
  # The folder can't be made with its record in it, nor removed in one step. Around both there is
  # lib/.<identifier>.claim, a link to nothing whose text says whose it is.
  @installer_common ~S"""
  mark="install.sh of $id"

  fail() {
    printf '%s\n' "$1" >&2
    exit 1
  }

  # The paths that are used in the folder $1.
  below() {
    prefix=$1
    own=$prefix/lib/.$id
    claim=$own.claim
    home=$prefix/lib/$app
    link=$prefix/bin/$app
  }

  free() { [ ! -e "$1" ] && [ ! -L "$1" ]; }

  recorded() {
    [ -f "$own/record" ] && [ ! -L "$own/record" ] && [ "$(head -n 1 "$own/record")" = "$mark" ]
  }

  # Whether these scripts put $1 there. The only place that decides it: what is neither ours nor
  # free is never written to, replaced or removed. A link is looked at and never followed.
  ours() {
    case $1 in
      "$claim") [ "$(readlink "$1")" = "$mark" ] ;;
      "$own") [ -d "$1" ] && [ ! -L "$1" ] && { recorded || ours "$claim"; } ;;
      "$own"/*) ours "$own" ;;
      "$home") case $(readlink "$1") in ".$id/a" | ".$id/b") ;; *) return 1 ;; esac ;;
      "$link")
        case $(readlink "$1") in
          "$home/launch" | "$was/lib/$app/launch") ;;
          *) return 1 ;;
        esac
        ;;
      # Written down before it was made. The path is looked at too, as a full disk can cut it
      # short, to that of a folder.
      "$temp")
        case $1 in */../*) return 1 ;; "$prefix"/*) ;; *) return 1 ;; esac
        case ${1##*/} in ".$id."??????????) ;; *) return 1 ;; esac
        [ -L "$1" ] || [ ! -d "$1" ]
        ;;
      # In share/: as it was put there. Otherwise it is the person's, also if it began as ours.
      *)
        [ -f "$1" ] && [ ! -L "$1" ] &&
          { cmp -s "$1" "$own/a/install/${1#"$prefix"/}" ||
            cmp -s "$1" "$own/b/install/${1#"$prefix"/}"; }
        ;;
    esac
  }

  remove() { if ours "$1"; then rm -rf "$1"; fi; }

  # `note FILE LINE...` writes a file of our own folder, and never through a link.
  note() {
    note=$1
    shift
    if [ -L "$note" ]; then remove "$note"; fi
    printf '%s\n' "$@" > "$note"
  }

  # `put file SOURCE PATH` or `put link TEXT PATH`, in one step. What isn't ours stays.
  put() {
    free "$3" || ours "$3" || return 0
    if [ "$1" = file ] && cmp -s "$2" "$3"; then return; fi
    mkdir -p "${3%/*}"
    temp=$(mktemp -u "${3%/*}/.$id.XXXXXXXXXX")
    note "$own/temp" "$temp"
    if [ "$1" = link ]; then ln -sT "$2" "$temp"; else cp -T "$2" "$temp"; fi
    mv -fT "$temp" "$3"
    remove "$own/temp"
  }

  # The files for share/ that the release in $1 brings.
  shared() {
    if [ -d "$1/install" ]; then (cd "$1/install" && find share -type f | LC_ALL=C sort); fi
  }

  # The folder may have been moved since a path was written down; then the path has too.
  moved() {
    while IFS= read -r path; do
      case $path in "$was" | "$was"/*) path=$prefix${path#"$was"} ;; esac
      printf '%s\n' "$path"
    done
  }

  read_state() {
    was=$prefix made= temp= current=
    if recorded; then
      was=$(sed -n 2p "$own/record")
      was=${was:-$prefix}
      made=$(sed 1,2d "$own/record" | moved)
    fi
    if ours "$own" && [ -f "$own/temp" ] && [ ! -L "$own/temp" ]; then temp=$(moved < "$own/temp"); fi
    case $(readlink "$home") in
      ".$id/a") current=a ;;
      ".$id/b") current=b ;;
    esac
  }

  # One run at a time. The lock is on the folder lib/ itself: it leaves no file behind, and ends
  # with the script however that ends. False if lib/ was removed in the meantime.
  lock() {
    # `command`, or a folder that has just gone would end the script.
    command exec 9< "$prefix/lib" || return 1
    code=0
    flock -w 60 9 2> /dev/null || code=$?
    case $code in
      0) [ "$prefix/lib" -ef "/proc/$$/fd/9" ] ;;
      1) fail "Something else is being installed or removed in $prefix. Try again when it is done." ;;
      # Some network drives have no locks for folders.
      *) printf '%s\n' "$prefix/lib can't be locked. Don't run this twice at once." >&2 ;;
    esac
  }

  # Deepest first. rmdir leaves a folder with something in it.
  remove_folders() {
    printf '%s\n' "$made" | while IFS= read -r folder; do
      rmdir "$folder" 2> /dev/null || :
    done
  }

  # Removes lib/.<identifier>, unless the person put something in it.
  dismantle() {
    if free "$claim"; then ln -sT "$mark" "$claim"; fi
    for part in a b temp record.new record; do remove "$own/$part"; done
    if ours "$own"; then
      if [ -z "$(ls -A "$own")" ]; then
        rmdir "$own"
      else
        printf '%s\n' "$own has files in it that aren't the app's. It stays."
      fi
    fi
    remove "$claim"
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
  usage="Usage: ./install.sh [folder]"
  if [ $# -gt 1 ]; then fail "$usage"; fi
  case ${1-$HOME/.local} in
    "" | -*) fail "$usage" ;;
  esac
  target=$(readlink -m -- "${1-$HOME/.local}")
  # Folders the app wouldn't start from. The desktop entry format has no = in a program's path,
  # GNOME doesn't find a program with a % in it, however it is written, and the release's own
  # script reads \b and the like as escapes. A line break would end the Exec= line.
  case ${1-}$target in
    *[%=\\[:cntrl:]]*) fail "Can't install into a folder with %, =, \\ or a line break in its name." ;;
  esac
  if [ "$target" = / ]; then fail "Can't install into / itself. Choose a folder in it."; fi
  below "$target"
  source=$(dirname "$(readlink -f "$0")")/$app

  refuse() {
    made=$library
    remove_folders
    fail "$1 is there already, and this script didn't put it there. Nothing was changed."
  }

  # Every folder on the way to $1 is a folder or free. The way may lead through links, as from
  # ~/.local/bin to ~/bin.
  way() {
    folder=$prefix/${1%/*}
    while [ -n "$folder" ] && [ ! -d "$folder" ]; do
      free "$folder" || refuse "$folder"
      folder=${folder%/*}
    done
  }

  # Every path that this script will touch is free or ours.
  check() {
    for path in "$claim" "$own" "$home" "$link"; do
      free "$path" || ours "$path" || refuse "$path"
    done
    way "bin/$app"
    for file in $(shared "$source"); do
      way "$file"
      # One that the installed version brought and the person changed stays as it is.
      free "$prefix/$file" || ours "$prefix/$file" ||
        { [ -n "$current" ] && [ -f "$own/$current/install/$file" ]; } || refuse "$prefix/$file"
    done
  }

  # The folders that have to be made for these files.
  lacking() {
    for file; do
      folder=$prefix/${file%/*}
      while [ -n "$folder" ] && free "$folder"; do
        printf '%s\n' "$folder"
        folder=${folder%/*}
      done
    done
  }

  # What another run is changing can only be judged once it is done, so the lock comes first. It
  # needs lib/, which a removal can take away just before.
  library=
  tries=0
  until
    library="$(lacking "lib/$app")
  $library"
    mkdir -p "$prefix/lib" 2> /dev/null && lock
  do
    tries=$((tries + 1))
    if [ "$tries" = 20 ]; then
      mkdir -p "$prefix/lib" || true
      fail "Can't use $prefix/lib."
    fi
  done
  read_state
  check

  next=a
  if [ "$current" = a ]; then next=b; fi
  # Written down before any is made, for uninstall.sh to remove once they are empty.
  made=$({
    printf '%s\n' "$made" "$library"
    lacking "bin/$app" $(shared "$source") $(shared "$own/a") $(shared "$own/b")
  } | sed '/^$/d' | LC_ALL=C sort -ru)
  record() {
    note "$own/record.new" "$mark" "$1" "$made"
    mv -fT "$own/record.new" "$own/record"
  }

  # Makes bin/ and share/ those of the release in $1, and removes the one in $2.
  settle() {
    for file in $(shared "$own/$1"); do put file "$own/$1/install/$file" "$prefix/$file"; done
    put link "$home/launch" "$link"
    for file in $(shared "$own/$2"); do
      if [ ! -f "$own/$1/install/$file" ]; then remove "$prefix/$file"; fi
    done
    remove "$own/$2"
    remove_folders
    refresh_icons
  }

  # A failure, a full disk for one, leaves what was there before.
  copying=
  undo() {
    remove "$temp"
    if [ "$(readlink "$home")" = ".$id/$next" ]; then
      return
    elif [ -z "$current" ]; then
      dismantle
      remove_folders
    elif [ -n "$copying" ]; then
      remove "$own/$next"
    fi
  }
  trap undo EXIT
  trap 'exit 1' HUP INT TERM

  if ! recorded; then
    if free "$claim"; then ln -sT "$mark" "$claim"; fi
    if free "$own"; then mkdir "$own"; fi
  fi
  record "$was"
  remove "$claim"
  # First what an earlier run didn't get to, if it was stopped.
  remove "$temp"
  if [ -n "$current" ]; then
    settle "$current" "$next"
  else
    remove "$own/a"
    remove "$own/b"
  fi

  copying=yes
  cp -RT "$source" "$own/$next"
  # Exec= quotes ", ` and $ with a backslash, and the file format doubles each backslash.
  entry=install/share/applications/$id.desktop
  quoted=$(printf '%s' "$link" | sed 's/["`$]/\\\\&/g') awk '
    /^Exec=/ { print "Exec=\"" ENVIRON["quoted"] "\""; next }
    { print }
  ' "$source/$entry" > "$own/$next/$entry"

  put link ".$id/$next" "$home"
  settle "$next" "${current:-b}"
  record "$prefix"

  for file in $(shared "$own/$next"); do
    ours "$prefix/$file" ||
      printf '%s\n' "$prefix/$file was changed since it was installed. It stays as it is."
  done
  printf '%s\n' "$name is installed. Start it from your applications, or with $link" \
    "To remove it, run $home/uninstall.sh"
  """

  @uninstall ~S"""
  # Removes what install.sh installed. Settings, documents and logs stay.
  here=$(dirname "$(readlink -f "$0")")
  absent="$name isn't installed in $here. Nothing was removed."
  own=${here%/*}
  [ "${own##*/}" = ".$id" ] && recorded || fail "$absent"
  prefix=$(sed -n 2p "$own/record")
  if [ "$prefix/lib/.$id" -ef "$own" ]; then below "$prefix"; else below "${own%/lib/*}"; fi
  lock || fail "$absent"
  read_state
  ours "$own" || fail "$absent"
  free "$claim" || ours "$claim" || fail "$claim isn't this app's. Nothing was removed."

  remove "$temp"
  remove "$link"
  for file in $({ shared "$own/a"; shared "$own/b"; } | sort -u); do
    remove "$prefix/$file"
    free "$prefix/$file" ||
      printf '%s\n' "$prefix/$file was changed since it was installed. It stays: delete it if you don't need it."
  done
  remove_folders
  refresh_icons

  # The person has only this script to call, so it goes last, with the copies it compares with.
  if [ -n "$current" ]; then
    find "$own" -mindepth 2 -maxdepth 2 ! -samefile "$own/$current/uninstall.sh" \
      ! -samefile "$own/$current/install" -exec rm -rf {} +
  fi
  remove "$home"
  dismantle
  remove_folders

  printf '%s\n' "$name is removed."
  """

  @doc "Refuses an app whose fields can't be written into the package, saying which one and why."
  @spec check(App.t()) :: :ok | {:error, String.t()}
  def check(%App{} = app) do
    case problems(app) do
      [] -> :ok
      [{_field, message} | _rest] -> {:error, "Can't package #{inspect(app.name)}: #{message}"}
    end
  end

  @doc "Every field of `app` that can't be written into the package, with why."
  @spec problems(App.t()) :: [{atom(), String.t()}]
  def problems(%App{} = app) do
    checks = [
      {:name, line?(app.name), "name must be one line of text"},
      {:publisher, line?(app.publisher), "publisher must be one line of text"},
      {:description, text?(app.description),
       "description must be text without control characters"},
      {:otp_app, app.otp_app =~ @otp_app,
       "otp_app must be two or more lowercase letters, digits and underscores, starting with a letter"},
      {:identifier,
       app.identifier =~ @identifier and byte_size(app.identifier) <= @longest_identifier,
       "identifier must be a reverse-DNS name such as com.example.my-notes"},
      {:version, match?({:ok, _version}, Version.parse(app.version)),
       "version must be a semantic version such as 1.2.0 or 1.2.0-rc.1"},
      {:categories, Enum.all?(app.categories, &(&1 =~ @category)),
       "categories must be freedesktop.org menu categories such as Office"},
      {:homepage, app.homepage == nil or web_address?(app.homepage),
       "homepage must be an http or https address"}
    ]

    for {field, good?, message} <- checks, not good?, do: {field, message}
  end

  @doc "Whether `text` is one line that a header or a script can hold."
  @spec line?(String.t()) :: boolean()
  def line?(text),
    do: String.printable?(text) and text =~ ~r/\S/ and not (text =~ ~r/[\x00-\x1F\x7F]/)

  # Neither XML nor a desktop entry can hold the control characters refused here.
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
        do: [~s(  <url type="homepage">#{XML.escape(app.homepage)}</url>)],
        else: []

    Enum.join(
      [
        ~s(<?xml version="1.0" encoding="UTF-8"?>),
        ~s(<component type="desktop-application">),
        "  <id>#{app.identifier}</id>",
        "  <metadata_license>CC0-1.0</metadata_license>",
        "  <name>#{XML.escape(String.trim(app.name))}</name>",
        "  <summary>#{XML.escape(summary(app))}</summary>",
        "  <developer_name>#{XML.escape(String.trim(app.publisher))}</developer_name>",
        "  <description>",
        Enum.map_join(paragraphs, "\n", &"    <p>#{XML.escape(&1)}</p>"),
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

    # hob opens the Vulkan loader while running, so dpkg-shlibdeps can't see it. By name, as
    # NVIDIA's driver doesn't bring it. Not in Depends, as hob can also draw with OpenGL.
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

  @doc """
  `erts-*/bin/erl` of the packaged release: starts nothing that would have a node name. To try a
  release without starting it, `command` is what runs instead of Erlang.
  """
  @spec erl_script(String.t()) :: String.t()
  def erl_script(command \\ ~S(exec "$here/erl-start" "$@")), do: @erl <> command <> "\n"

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
    set -euf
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
