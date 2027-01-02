defmodule HobDev.Release.StandIns do
  @moduledoc """
  Releases as Windows and macOS build them, as far as the packagers look at them, and shell scripts
  that stand in for the tools of those systems.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]
  import HobDev.Release.TestSupport

  @doc """
  As much of a release built on Windows as staging looks at, with the real `elixir.bat`, and what
  else a package is made of. For `setup`.
  """
  @spec windows_release(map()) :: {:ok, keyword()}
  def windows_release(%{tmp_dir: tmp}) do
    release = Path.join(tmp, "rel/sample_notes")

    write_tree!(release, %{
      "releases/start_erl.data" => "17.0 1.2.3",
      "releases/1.2.3/sample_notes.rel" => "",
      "releases/1.2.3/env.bat" => "@echo off\nrem the app's own\n",
      "releases/1.2.3/vm.args" => "+Q 65536\n",
      "releases/1.2.3/elixir.bat" =>
        File.read!(Application.app_dir(:elixir, "../../bin/elixir.bat")),
      "bin/sample_notes.bat" => "start",
      "erts-17.0/bin/erl.exe" => program("an unsigned program"),
      "erts-17.0/bin/beam.smp.dll" => "beam",
      "erts-17.0/bin/beam.smp.pdb" => "symbols",
      "lib/notes-1.2.3/ebin/Elixir.Notes.beam" => "module",
      "erl_crash.dump" => "from trying it here"
    })

    write_tree!(tmp, %{
      "icons/icon.ico" => "icon",
      "hob_launcher.exe" => program("launcher"),
      "crt/msvcp140.dll" => "1",
      "crt/vcruntime140.dll" => "2",
      "crt/vcruntime140_1.dll" => "3"
    })

    app =
      sample_app(
        name: "Café Notes",
        release_dir: release,
        icons_dir: Path.join(tmp, "icons")
      )

    {:ok,
     app: app,
     folder: Path.join(tmp, "dist/Café Notes"),
     launcher: Path.join(tmp, "hob_launcher.exe"),
     crt: Path.join(tmp, "crt")}
  end

  @doc """
  A program's header as far as the entry that points at its signature, then `rest`, and at the end a
  signature of `signature_size` bytes.
  """
  @spec program(binary(), non_neg_integer(), {integer(), integer()}) :: binary()
  def program(rest, signature_size \\ 0, {magic, directory} \\ {0x20B, 112}) do
    header = <<magic::little-16, 0::size(directory - 2)-unit(8), 0::32-unit(8)>>
    dos = <<"MZ", 0::58-unit(8), 80::little-32, 0::16-unit(8)>>

    before = <<dos::binary, "PE", 0, 0, 0::20-unit(8), header::binary>>

    signature =
      if signature_size > 0,
        do: <<signature_size::little-32, 0::size(signature_size - 4)-unit(8)>>,
        else: ""

    at = byte_size(before) + 8 + byte_size(rest)
    <<before::binary, at::little-32, signature_size::little-32, rest::binary, signature::binary>>
  end

  @doc "Every file below `root`, by its path there."
  @spec contents(Path.t()) :: %{Path.t() => binary()}
  def contents(root) do
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, root), File.read!(path)}
  end

  @doc "A shell script called `name` in `tmp`."
  @spec tool(Path.t(), String.t(), String.t()) :: Path.t()
  def tool(tmp, name, script) do
    path = Path.join(tmp, name)
    File.write!(path, "#!/bin/sh\n" <> script)
    File.chmod!(path, 0o755)
    path
  end

  @doc """
  Windows' tools, which write down in `log` that they were called, and on what. For `setup`, after
  `windows_release/1`.
  """
  @spec windows_tools(map()) :: {:ok, keyword()}
  def windows_tools(%{tmp_dir: tmp} = context) do
    log = Path.join(tmp, "log")
    File.write!(Path.join(tmp, "signed.exe"), program("signed", 64))
    File.write!(Path.join(tmp, "plain.exe"), program("plain", 0))

    tools = %{
      cargo:
        tool(tmp, "cargo", """
        mkdir -p "$5/release"
        cp '#{context.launcher}' "$5/release/hob_launcher.exe"
        echo "$5" > '#{tmp}/build'
        """),
      vswhere: tool(tmp, "vswhere", "echo '#{context.crt}'"),
      rcedit:
        tool(tmp, "rcedit", """
        echo "brand $(basename "$1")" >> '#{log}'
        printf 'Café Notes' | iconv -t UTF-16LE >> "$1"
        """),
      # Stops, as Inno Setup does, until the uninstaller it leaves is signed.
      iscc:
        tool(tmp, "iscc", """
        dir="$(sed -n 's/^SignedUninstallerDir="\\(.*\\)"/\\1/p' "$2" | tr '\\\\' /)"
        if [ "$dir" ] && ! cmp -s "$dir/uninst-1.e32" '#{tmp}/signed.exe'
        then
          cp '#{tmp}/plain.exe' "$dir/uninst-1.e32"
          exit 2
        fi
        echo "$dir" > '#{tmp}/uninstaller'
        echo "compile $(basename "$2")" >> '#{log}'
        cp '#{tmp}/plain.exe' "$(dirname "$2")/Café Notes-Setup.exe"
        """)
    }

    signer =
      tool(tmp, "signer", """
      echo "sign $(basename "$1")" >> '#{log}'
      cp '#{tmp}/signed.exe' "$1"
      """)

    {:ok, tools: tools, sign: [signer, "{file}"], log: log, out: Path.join(tmp, "out")}
  end

  @doc "The part of a release's `erl` that packaging for macOS changes."
  @spec mac_erl() :: String.t()
  def mac_erl do
    """
    #!/bin/sh
    BINDIR="$(cd "$(dirname "$0")" && pwd -P)"
    ROOTDIR="${ERL_ROOTDIR:-"$(dirname "$(dirname "$BINDIR")")"}"
    export ROOTDIR
    export BINDIR
    exec "$BINDIR/erlexec" ${1+"$@"}
    """
  end

  @doc "As much of a release built on a Mac as packaging looks at, in `dir`. For `setup`."
  @spec mac_release(map()) :: map()
  def mac_release(%{tmp_dir: dir}) do
    write_tree!(dir, %{
      "icons/icon.icns" => "icns",
      "release/bin/sample_notes" => "#!/bin/sh\n",
      "release/releases/COOKIE" => "secret",
      "release/releases/start_erl.data" => "17.1 1.2.3",
      "release/releases/1.2.3/sample_notes.rel" => "",
      "release/erts-17.1/bin/beam.smp" =>
        universal([thin(:executable, :x86_64), thin(:executable, :arm64)]),
      "release/erts-17.1/bin/erl" => mac_erl(),
      "release/erts-17.1/bin/epmd" => thin(:executable),
      "release/erts-17.1/bin/erl_child_setup" => thin(:executable),
      "release/erts-17.1/bin/heart" => thin(:executable),
      "release/erts-17.1/bin/inet_gethost" => thin(:executable),
      "release/lib/notes-1.0/priv/lib.1.dylib" => thin(:dylib),
      "release/lib/notes-1.0/priv/lib.dylib" => {:link, "lib.1.dylib"},
      "release/erl_crash.dump" => "old",
      "release/tmp/log/erlang.log.1" => "from the developer's machine"
    })

    app =
      sample_app(release_dir: Path.join(dir, "release"), icons_dir: Path.join(dir, "icons"))

    %{app: app, out: Path.join(dir, "out")}
  end

  @doc """
  Puts Apple's tools on the PATH as scripts that write down in the returned file how they were
  called. `codesign` and `xcrun` fail for what is in `REFUSE`, and `ANSWER` is what `xcrun` says.
  """
  @spec mac_tools!(Path.t()) :: Path.t()
  def mac_tools!(dir) do
    tools = %{
      "codesign" => ~S"""
      for last; do :; done
      case "$*" in *"$REFUSE"*) echo "refused: $REFUSE"; exit 1;; esac
      while [ $# -gt 0 ]; do
        if [ "$1" = --entitlements ]; then cp "$2" "$LOG.$(basename "$last").plist"; fi
        shift
      done
      """,
      "ditto" => ~S"""
      if [ "$1" = -c ]; then for last; do :; done; echo zip > "$last"; else cp -RP "$1" "$2"; fi
      """,
      "hdiutil" => ~S"""
      for last; do :; done
      while [ "$1" != -srcfolder ]; do shift; done
      ls "$2" > "$last"
      """,
      "plutil" => ~S"""
      for last; do :; done
      grep -q "<key>CFBundleExecutable" "$last" || { echo "no value"; exit 1; }
      sed -n 's|.*<key>CFBundleExecutable</key><string>\(.*\)</string>.*|\1|p' "$last"
      """,
      "xcrun" => ~S"""
      case "$*" in *"$REFUSE"*) echo "refused: $REFUSE"; exit 69;; esac
      [ -z "$PROGRESS" ] || echo "$PROGRESS" >&2
      printf '%s' "$ANSWER"
      """
    }

    scripts =
      for {name, body} <- tools, into: %{} do
        {name, "#!/bin/sh\n(printf '%s\\037' #{name} \"$@\"; echo) >> \"$LOG\"\n" <> body}
      end

    path = System.fetch_env!("PATH")
    log = Path.join(dir, "log")
    env = %{"PATH" => write_tree!(Path.join(dir, "tools"), scripts) <> ":" <> path, "LOG" => log}
    System.put_env(Map.merge(env, %{"REFUSE" => "nothing at all", "ANSWER" => ""}))

    on_exit(fn ->
      System.put_env("PATH", path)
      for name <- ["LOG", "REFUSE", "ANSWER", "PROGRESS"], do: System.delete_env(name)
    end)

    log
  end
end
