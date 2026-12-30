defmodule HobDev.Release.Linux do
  @moduledoc """
  Packages a finished `mix release` for Linux as a `.deb` and as a tarball that one user can
  install without root. `docs/release-linux.md` says what is in them and how to build them.
  """

  alias HobDev.Release.App
  alias HobDev.Release.Linux.Files

  @required_tools %{
    "dpkg-deb" => "dpkg",
    "dpkg-shlibdeps" => "dpkg-dev",
    "readelf" => "binutils",
    "strip" => "binutils",
    "tar" => "tar"
  }

  # The machine number in a program's ELF header, with Debian's name for it and the one in the
  # tarball's name. GPUI has no builds for others.
  @machines %{0x3E => {"amd64", "x64"}, 0xB7 => {"arm64", "arm64"}}

  @type result :: %{
          deb: Path.t(),
          tarball: Path.t(),
          depends: String.t(),
          glibc: String.t() | nil,
          warnings: [String.t()]
        }

  @doc """
  Writes `<package>_<version>_<arch>.deb` and `<otp_app>-<version>-linux-<arch>.tar.gz` into
  `output_dir`, or neither. The release itself isn't changed.

  In the result, `glibc` is the oldest glibc the packages run with, `depends` the Debian packages
  that the shipped programs and libraries need, and `warnings` what couldn't be checked or looks
  wrong.

  Options:

    * `:maintainer` - the `.deb`'s maintainer, `"Name <address>"`. The app's publisher by default.
    * `:max_glibc` - fail if a file needs a newer glibc than this, such as `"2.35"`.
  """
  @spec package(App.t(), Path.t(), keyword()) :: {:ok, result()} | {:error, String.t()}
  def package(%App{} = app, output_dir, opts \\ []) do
    opts = Keyword.validate!(opts, maintainer: app.publisher, max_glibc: nil)

    with :ok <- Files.check(app),
         {:ok, maintainer_warnings} <- check_maintainer(opts[:maintainer]),
         :ok <- check_tools(),
         {:ok, erts} <- check_release(app),
         {:ok, arch} <- architecture(Path.join([app.release_dir, erts, "bin/beam.smp"])),
         {:ok, icons} <- find_icons(app),
         # Beside the results, so that putting them in place is a rename.
         staging = Path.join(Path.expand(output_dir), ".#{app.otp_app}-#{System.pid()}"),
         {:ok, result} <- build(app, %{erts: erts, arch: arch, icons: icons}, staging, opts) do
      {:ok, update_in(result.warnings, &(maintainer_warnings ++ &1))}
    end
  end

  # -- What is checked first ------------------------------------------------------------------

  defp check_maintainer(maintainer) do
    cond do
      not Files.line?(maintainer) ->
        {:error, "maintainer must be one line of text"}

      maintainer =~ ~r/<[^<>\s]+@[^<>\s]+>\s*\z/ ->
        {:ok, []}

      true ->
        {:ok,
         [
           "The .deb's maintainer, #{inspect(maintainer)}, has no address. " <>
             ~s(Debian expects "Name <address>": pass it as :maintainer.)
         ]}
    end
  end

  defp check_tools do
    case Enum.reject(@required_tools, fn {tool, _package} -> System.find_executable(tool) end) do
      [] ->
        :ok

      missing ->
        {tools, packages} = Enum.unzip(missing)

        {:error,
         "Not found: #{Enum.join(tools, ", ")}. On Debian and Ubuntu: " <>
           "sudo apt install #{packages |> Enum.uniq() |> Enum.join(" ")}"}
    end
  end

  # Returns the name of the release's ERTS folder.
  defp check_release(%App{release_dir: dir} = app) do
    with {:ok, start} <- File.read(Path.join(dir, "releases/start_erl.data")),
         [erts_version, version] <- String.split(start),
         {:ok, [{:release, _name, _erts, applications}]} <-
           :file.consult(Path.join([dir, "releases", version, app.otp_app <> ".rel"])) do
      erts = "erts-" <> erts_version
      leftovers = leftovers(dir, erts, version, applications)

      cond do
        version != app.version ->
          {:error, "#{dir} holds version #{version}, not #{app.version}. Run mix release again."}

        leftovers != [] ->
          {:error,
           "#{dir} also holds files of an earlier build, which mix release leaves there: " <>
             "#{Enum.join(leftovers, ", ")}. Delete the folder and run mix release again."}

        not File.regular?(Path.join([dir, erts, "bin/beam.smp"])) ->
          {:error,
           "#{dir} has no Erlang of its own. Leave include_erts on: people don't have Erlang."}

        distribution_on?(Path.join([dir, "releases", version, "env.sh"])) ->
          {:error,
           "The release's env.sh turns Erlang distribution on, which opens the app to other " <>
             "programs. Set RELEASE_DISTRIBUTION=none in rel/env.sh.eex, or leave it out."}

        true ->
          {:ok, erts}
      end
    else
      _unreadable ->
        {:error,
         "No release of #{app.otp_app} in #{dir}. Make it with MIX_ENV=prod mix release first."}
    end
  end

  defp leftovers(dir, erts, version, applications) do
    current = Enum.map(applications, &"#{elem(&1, 0)}-#{elem(&1, 1)}")

    erts_folders = for "erts-" <> _version = name <- File.ls!(dir), name != erts, do: name

    libraries =
      for name <- File.ls!(Path.join(dir, "lib")),
          name not in current,
          File.dir?(Path.join([dir, "lib", name, "ebin"])),
          do: "lib/" <> name

    releases =
      for name <- File.ls!(Path.join(dir, "releases")),
          name != version,
          File.dir?(Path.join([dir, "releases", name])),
          do: "releases/" <> name

    Enum.sort(erts_folders ++ libraries ++ releases)
  end

  # env.sh runs after `launch` has set RELEASE_DISTRIBUTION=none, so it could turn it on again.
  defp distribution_on?(env_sh) do
    ~r/^[^#\n]*RELEASE_DISTRIBUTION=["']?(\w*)/m
    |> Regex.scan(File.read!(env_sh), capture: :all_but_first)
    |> Enum.any?(&(&1 != ["none"]))
  end

  # Read from the file rather than asked of this machine, which may only be packaging it.
  defp architecture(program) do
    with {:ok, <<0x7F, "ELF", 2, 1, _ident::binary-size(10), _type::16, machine::little-16>>} <-
           File.open!(program, [:read, :binary], &{:ok, IO.binread(&1, 20)}),
         {:ok, names} <- Map.fetch(@machines, machine) do
      {:ok, names}
    else
      _other -> {:error, "#{program} isn't a Linux program for x86-64 or arm64."}
    end
  end

  # Where each icon goes below the prefix, and where it is now.
  defp find_icons(%App{icons_dir: dir, identifier: identifier}) do
    sizes =
      case File.ls(Path.join(dir, "hicolor")) do
        {:ok, names} -> Enum.filter(names, &(&1 =~ ~r/\A\d+x\d+\z/))
        {:error, _reason} -> []
      end

    icons =
      for size <- sizes,
          file = "hicolor/#{size}/apps/#{identifier}.png",
          File.regular?(Path.join(dir, file)),
          into: %{},
          do: {"share/icons/" <> file, Path.join(dir, file)}

    if icons == %{} do
      {:error,
       "No icons in #{dir}/hicolor/<N>x<N>/apps/#{identifier}.png. " <>
         "Make them with mix gpui.icon --platforms."}
    else
      {:ok, icons}
    end
  end

  # -- Building -------------------------------------------------------------------------------

  defp build(app, found, staging, opts) do
    {debian_arch, tarball_arch} = found.arch
    deb_root = Path.join(staging, "deb")
    release = Path.join([deb_root, "opt", app.otp_app])
    stem = "#{app.otp_app}-#{app.version}-linux-#{tarball_arch}"

    deb =
      "#{Files.package_name(app)}_#{Files.debian_version(app.version)}_#{debian_arch}.deb"

    File.rm_rf!(staging)
    File.mkdir_p!(staging)

    try do
      with :ok <- copy_release(app, found.erts, release),
           {:ok, share_warnings} <- write_share(app, found.icons, Path.join(deb_root, "usr")),
           plain_modes!(deb_root),
           programs = elf_files(release),
           strip_warnings = strip(programs, release),
           {:ok, glibc} <- check_glibc(programs, release, opts[:max_glibc]),
           {:ok, depends} <- shared_library_packages(app, debian_arch, programs, staging),
           control = %{arch: debian_arch, depends: depends, maintainer: opts[:maintainer]},
           {:ok, _output} <- build_deb(app, control, deb_root, Path.join(staging, deb)),
           {:ok, _output} <- build_tarball(app, found.icons, deb_root, Path.join(staging, stem)) do
        {:ok,
         %{
           deb: put_in_place!(staging, deb),
           tarball: put_in_place!(staging, stem <> ".tar.gz"),
           depends: depends,
           glibc: glibc,
           warnings: share_warnings ++ strip_warnings
         }}
      end
    after
      File.rm_rf!(staging)
    end
  end

  defp put_in_place!(staging, name) do
    target = Path.join(Path.dirname(staging), name)
    File.rename!(Path.join(staging, name), target)
    target
  end

  defp copy_release(app, erts, target) do
    File.mkdir_p!(target)

    # What starting the release in place leaves behind. tmp also holds its evaluated
    # configuration, with whatever secrets this machine's environment put there.
    for name <- File.ls!(app.release_dir), name not in ["tmp", "erl_crash.dump"] do
      File.cp_r!(Path.join(app.release_dir, name), Path.join(target, name))
    end

    File.rm_rf!(Path.join(target, "bin/erl_crash.dump"))

    for name <- File.ls!(Path.join([target, erts, "bin"])),
        name =~ ~r/\.(debug|valgrind|asan|emu|lcnt)\./ do
      File.rm!(Path.join([target, erts, "bin", name]))
    end

    write!(Path.join(target, "launch"), Files.launch_script(app), 0o755)

    target
    |> Path.join("lib")
    |> File.ls!()
    |> Enum.filter(&(&1 =~ ~r/\A(gpui|hob)_native-/))
    |> Enum.map(&Path.join([target, "lib", &1, "priv/native"]))
    |> Enum.filter(&File.dir?/1)
    |> Enum.find_value(:ok, &drop_unused_nifs/1)
  end

  # A production build loads <name>_nif_<variant>.so, or a precompiled <name>_nif-v<version>-*.so.
  # Beside it lie Rustler's plain copy of the same library, and the inspector's builds, which are
  # for development and large. Returns nothing unless something is wrong.
  defp drop_unused_nifs(dir) do
    {development, others} = dir |> File.ls!() |> Enum.split_with(&(&1 =~ "inspect"))
    loaded? = Enum.any?(others, &(&1 =~ ~r/_nif[_-].+\.so\z/))
    plain = if loaded?, do: Enum.filter(others, &(&1 =~ ~r/_nif\.so\z/)), else: []
    Enum.each(development ++ plain, &File.rm!(Path.join(dir, &1)))

    if development != [] and not loaded? do
      {:error,
       "This release has only GPUI's development library. Build it with MIX_ENV=prod mix release."}
    end
  end

  defp write_share(app, icons, prefix) do
    entry = Path.join([prefix, "share/applications", app.identifier <> ".desktop"])
    metainfo = Path.join([prefix, "share/metainfo", app.identifier <> ".metainfo.xml"])

    write!(entry, Files.desktop_entry(app), 0o644)
    write!(metainfo, Files.metainfo_xml(app, Date.utc_today()), 0o644)

    for {file, source} <- icons do
      File.mkdir_p!(Path.dirname(Path.join(prefix, file)))
      File.cp!(source, Path.join(prefix, file))
    end

    with {:ok, entry_warnings} <-
           validate("desktop-file-validate", "desktop-file-utils", [entry]),
         {:ok, metainfo_warnings} <-
           validate("appstreamcli", "appstream", ["validate", "--no-net", metainfo]) do
      {:ok, entry_warnings ++ metainfo_warnings}
    end
  end

  defp validate(tool, package, args) do
    if System.find_executable(tool) do
      with {:ok, _output} <- run(tool, args), do: {:ok, []}
    else
      {:ok,
       [
         "#{Path.basename(List.last(args))} wasn't checked: #{tool} not found. " <>
           "On Debian and Ubuntu: sudo apt install #{package}"
       ]}
    end
  end

  # Whatever the umask was when the release was built: a file that only its owner may read
  # becomes root's in the .deb, and the app doesn't start for anyone else.
  defp plain_modes!(root) do
    for {path, stat} <- [{root, File.lstat!(root)} | walk(root)], stat.type != :symlink do
      executable? = stat.type == :directory or Bitwise.band(stat.mode, 0o111) != 0
      File.chmod!(path, if(executable?, do: 0o755, else: 0o644))
    end
  end

  defp walk(dir) do
    for name <- File.ls!(dir),
        path = Path.join(dir, name),
        stat = File.lstat!(path),
        entry <- [{path, stat} | if(stat.type == :directory, do: walk(path), else: [])],
        do: entry
  end

  defp elf_files(root) do
    for {path, %File.Stat{type: :regular}} <- walk(root),
        File.open!(path, [:read, :binary], &IO.binread(&1, 4)) == <<0x7F, "ELF">>,
        do: path
  end

  # A library that strip doesn't know still ships, whole.
  defp strip(programs, release) do
    for path <- programs,
        String.ends_with?(path, ".so") or String.starts_with?(path, release <> "/erts-"),
        {:error, message} <- [run("strip", ["--strip-unneeded", path])],
        do: message
  end

  defp check_glibc(programs, release, limit) do
    with {:ok, needs} <- glibc_needs(programs, release) do
      too_new =
        for {version, file} <- needs,
            limit != nil and version_key(version) > version_key(limit),
            do: "#{file} needs #{version}"

      if too_new == [] do
        {:ok, needs |> Enum.map(&elem(&1, 0)) |> newest()}
      else
        {:error,
         "These need a newer glibc than #{limit}: #{Enum.join(too_new, ", ")}. " <>
           "Build on a system with glibc #{limit} or older."}
      end
    end
  end

  defp glibc_needs(programs, release) do
    Enum.reduce_while(programs, {:ok, []}, fn path, {:ok, needs} ->
      case run("readelf", ["--version-info", "--wide", path]) do
        {:ok, output} ->
          version = glibc_needed(output)

          needs =
            if version, do: [{version, Path.relative_to(path, release)} | needs], else: needs

          {:cont, {:ok, needs}}

        error ->
          {:halt, error}
      end
    end)
  end

  @doc """
  The glibc version that a program needs, from what `readelf --version-info` says of it. `nil` if
  it needs none.
  """
  @spec glibc_needed(String.t()) :: String.t() | nil
  def glibc_needed(readelf_output) do
    # A marker rather than a version: relative relocations, which glibc can load since 2.36.
    output = String.replace(readelf_output, "GLIBC_ABI_DT_RELR", "GLIBC_2.36")

    ~r/Name: GLIBC_(\d+(?:\.\d+)*)/
    |> Regex.scan(output, capture: :all_but_first)
    |> List.flatten()
    |> newest()
  end

  defp newest(versions), do: Enum.max_by(versions, &version_key/1, fn -> nil end)

  defp version_key(version), do: version |> String.split(".") |> Enum.map(&String.to_integer/1)

  # What goes in Depends. dpkg-shlibdeps wants to run beside a source package's debian/control.
  defp shared_library_packages(app, arch, programs, staging) do
    package = Files.package_name(app)
    work = Path.join(staging, "shlibdeps")

    write!(
      Path.join(work, "debian/control"),
      "Source: #{package}\n\nPackage: #{package}\nArchitecture: #{arch}\n",
      0o644
    )

    # The release's own libraries are in no Debian package, so it is told where they are, and
    # not to mind.
    own = programs |> Enum.filter(&(&1 =~ ~r/\.so(\.|\z)/)) |> Enum.map(&Path.dirname/1)
    args = ["-O", "--ignore-missing-info"] ++ Enum.map(Enum.uniq(own), &("-l" <> &1)) ++ programs

    with {:ok, output} <- run("dpkg-shlibdeps", args, cd: work) do
      case Regex.run(~r/^shlibs:Depends=(.+)$/m, output) do
        [_line, depends] -> {:ok, depends}
        nil -> {:error, "dpkg-shlibdeps found no dependencies:\n" <> output}
      end
    end
  end

  defp build_deb(app, control, root, deb) do
    link = Path.join([root, "usr/bin", app.otp_app])
    File.mkdir_p!(Path.dirname(link))
    File.ln_s!("/opt/#{app.otp_app}/launch", link)

    bytes = root |> walk() |> Enum.sum_by(fn {_path, stat} -> stat.size end)
    control = Files.control(app, Map.put(control, :installed_kb, div(bytes, 1024) + 1))
    write!(Path.join(root, "DEBIAN/control"), control, 0o644)
    plain_modes!(root)

    run("dpkg-deb", ["--root-owner-group", "--build", root, deb])
  end

  # Takes the release and the shared files over from the .deb's folder, which is done with them.
  defp build_tarball(app, icons, deb_root, root) do
    shared = ["share/metainfo/#{app.identifier}.metainfo.xml" | Map.keys(icons)]
    release = Path.join([root, "lib", app.otp_app])

    File.mkdir_p!(Path.dirname(release))
    File.rename!(Path.join([deb_root, "opt", app.otp_app]), release)
    File.rename!(Path.join(deb_root, "usr/share"), Path.join(root, "share"))
    write!(Path.join(root, "install.sh"), Files.install_script(app, shared), 0o755)
    write!(Path.join(release, "uninstall.sh"), Files.uninstall_script(app, shared), 0o755)
    plain_modes!(root)

    run(
      "tar",
      ["--owner=0", "--group=0", "--numeric-owner"] ++
        ["-C", Path.dirname(root), "-czf", root <> ".tar.gz", Path.basename(root)]
    )
  end

  defp write!(path, content, mode) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    File.chmod!(path, mode)
  end

  # In English, as their output is read here and in the messages.
  defp run(tool, args, opts \\ []) do
    case System.cmd(tool, args, [stderr_to_stdout: true, env: [{"LC_ALL", "C"}]] ++ opts) do
      {output, 0} -> {:ok, output}
      {output, status} -> {:error, "#{tool} failed (exit #{status}):\n#{String.trim(output)}"}
    end
  end
end
