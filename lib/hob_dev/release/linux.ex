defmodule HobDev.Release.Linux do
  @moduledoc """
  Packages a finished `mix release` for Linux as a `.deb` and as a tarball that one user can
  install without root. `docs/release-linux.md` says what is in them and how to build them.
  """

  alias HobDev.Release.App
  alias HobDev.Release.Linux.Files
  alias HobDev.Release.NativeLibrary
  alias HobDev.Release.Notices

  @required_tools %{
    "dpkg-deb" => "dpkg",
    "dpkg-query" => "dpkg",
    "dpkg-shlibdeps" => "dpkg-dev",
    "readelf" => "binutils",
    "strip" => "binutils",
    "tar" => "tar"
  }

  # They check two of the files made. Packaging works without them, with a warning.
  @checkers %{"desktop-file-validate" => "desktop-file-utils", "appstreamcli" => "appstream"}

  # The machine number in a program's ELF header, with Debian's name for it, the one in the
  # tarball's name and the one of the folder with its libraries. hob has no builds for others.
  @machines %{
    0x3E => {"amd64", "x64", "x86_64-linux-gnu"},
    0xB7 => {"arm64", "arm64", "aarch64-linux-gnu"}
  }

  @type result :: %{
          deb: Path.t(),
          tarball: Path.t(),
          depends: String.t(),
          glibc: String.t(),
          warnings: [String.t()]
        }

  @doc """
  Writes `<package>_<version>_<arch>.deb` and `<otp_app>-<version>-linux-<arch>.tar.gz` into
  `output_dir`, or neither. The release itself isn't changed.

  In the result, `glibc` is the oldest glibc the packages run with, `depends` the Debian packages
  that the shipped programs and libraries need, and `warnings` what couldn't be checked or looks
  wrong, and what the licence notices lack.

  Options:

    * `:maintainer` - the `.deb`'s maintainer, `"Name <address>"`. The app's publisher by default.
    * `:max_glibc` - fail if a file needs a newer glibc than this, such as `"2.35"`.
  """
  @spec package(App.t(), Path.t(), keyword()) :: {:ok, result()} | {:error, String.t()}
  def package(%App{} = app, output_dir, opts \\ []) do
    opts = Keyword.validate!(opts, maintainer: app.publisher, max_glibc: nil)
    output_dir = Path.expand(output_dir)

    with :ok <- Files.check(app),
         {:ok, maintainer_warnings} <- check_maintainer(opts[:maintainer]),
         :ok <- check_limit(opts[:max_glibc]),
         :ok <- check_tools(),
         {:ok, erts} <- check_release(app),
         {:ok, arch} <- architecture(Path.join([app.release_dir, erts, "bin/beam.smp"])),
         {:ok, icons} <- find_icons(app),
         {:ok, notices} <- Notices.collect(app.release_dir),
         :ok <- make_folder(output_dir, app.release_dir),
         found = %{erts: erts, arch: arch, icons: icons, notices: notices.text},
         {:ok, result} <- build(app, found, output_dir, opts) do
      {:ok, update_in(result.warnings, &(maintainer_warnings ++ notices.warnings ++ &1))}
    end
  rescue
    # A full disk, a folder that may not be read, a release with files missing.
    error in [File.Error, File.CopyError, File.RenameError, File.LinkError] ->
      {:error, Exception.message(error)}
  end

  # -- What is checked first ------------------------------------------------------------------

  @doc "What is wrong with the options of `package/3`, as sentences."
  @spec option_problems(keyword()) :: [String.t()]
  def option_problems(opts) do
    maintainer = if opts[:maintainer], do: check_maintainer(opts[:maintainer]), else: :ok
    for {:error, sentence} <- [maintainer, check_limit(opts[:max_glibc])], do: sentence
  end

  @doc "The programs that `package/3` needs and doesn't find, as sentences that say how to get them."
  @spec tool_problems() :: [String.t()]
  def tool_problems, do: for({:error, sentence} <- [check_tools()], do: sentence)

  @doc "What `package/3` would warn of and can be known before there is a release."
  @spec early_warnings(App.t(), keyword()) :: [String.t()]
  def early_warnings(%App{} = app, opts) do
    unchecked =
      for {tool, _package} <- Enum.sort(@checkers),
          System.find_executable(tool) == nil,
          do: "Part of the package won't be checked: " <> checker_missing(tool)

    case check_maintainer(opts[:maintainer] || app.publisher) do
      {:ok, warnings} -> warnings ++ unchecked
      {:error, _sentence} -> unchecked
    end
  end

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
             ~s(Debian expects "Name <address>": give the publisher one, or set maintainer.)
         ]}
    end
  end

  defp check_limit(limit) do
    if limit == nil or limit =~ ~r/\A\d+(\.\d+)+\z/,
      do: :ok,
      else: {:error, "max_glibc must be a version such as 2.35, not #{inspect(limit)}"}
  end

  defp make_folder(output_dir, release_dir) do
    if String.starts_with?(output_dir <> "/", Path.expand(release_dir) <> "/") do
      {:error, "#{output_dir} is inside the release. Choose another folder for the packages."}
    else
      File.mkdir_p!(output_dir)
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
         "Make them with mix hob.icon --platforms."}
    else
      {:ok, icons}
    end
  end

  # -- Building -------------------------------------------------------------------------------

  defp build(app, found, output_dir, opts) do
    # Beside the results, so that putting them in place is a rename.
    unique = "#{System.pid()}-#{System.unique_integer([:positive])}"
    staging = Path.join(output_dir, ".#{app.otp_app}-#{unique}")
    {debian_arch, tarball_arch, _triplet} = found.arch
    stem = "#{app.otp_app}-#{app.version}-linux-#{tarball_arch}"

    deb =
      "#{Files.package_name(app)}_#{Files.debian_version(app.version)}_#{debian_arch}.deb"

    packages = [deb, stem <> ".tar.gz"]

    # A folder by one of these names would only be noticed at the end, with the other one made.
    case Enum.find(packages, &File.dir?(Path.join(output_dir, &1))) do
      nil ->
        try do
          File.mkdir!(staging)

          with {:ok, result} <- fill(app, found, staging, packages, opts) do
            [deb, tarball] =
              for name <- packages do
                File.rename!(Path.join(staging, name), Path.join(output_dir, name))
                Path.join(output_dir, name)
              end

            {:ok, Map.merge(result, %{deb: deb, tarball: tarball})}
          end
        after
          File.rm_rf!(staging)
        end

      folder ->
        {:error, "#{Path.join(output_dir, folder)} is a folder. Remove it first."}
    end
  end

  # Makes both packages in `staging`.
  defp fill(app, found, staging, [deb, tarball], opts) do
    {arch, _tarball_arch, triplet} = found.arch
    deb_root = Path.join(staging, "deb")
    release = Path.join([deb_root, "opt", app.otp_app])
    beam = Path.join([release, found.erts, "bin/beam.smp"])

    with :ok <- copy_release(app, found.erts, release),
         {:ok, share_warnings} <- write_share(app, found.icons, Path.join(deb_root, "usr")),
         write!(Path.join(deb_root, copyright(app)), found.notices, 0o644),
         plain_modes!(deb_root),
         :ok <- check_start(Path.join([release, found.erts, "bin"]), release, staging),
         programs = elf_files(release),
         strip_warnings = strip(programs, release),
         {:ok, headers} <- headers(programs, beam),
         {:ok, glibc} <- check_glibc(headers, release, opts[:max_glibc]),
         :ok <- check_libraries(headers, deb_root, triplet),
         {:ok, depends} <- shared_library_packages(app, arch, programs, deb_root),
         control = %{arch: arch, depends: depends, maintainer: opts[:maintainer]},
         {:ok, _output} <- build_deb(app, control, deb_root, Path.join(staging, deb)),
         root = Path.join(staging, Path.basename(tarball, ".tar.gz")),
         {:ok, _output} <- build_tarball(app, deb_root, root) do
      {:ok, %{depends: depends, glibc: glibc, warnings: share_warnings ++ strip_warnings}}
    end
  end

  # Starts the packaged copy as a person would, up to where Erlang would start. Reading env.sh and
  # vm.args instead can't tell what they come to.
  defp check_start(bin, release, staging) do
    reached = "Erlang would start here, without distribution."
    home = Path.join(staging, "home")
    File.mkdir!(home)
    File.rename!(Path.join(bin, "erl"), Path.join(bin, "erl-start"))
    write!(Path.join(bin, "erl"), Files.erl_script("echo '#{reached}'"), 0o755)

    # Nothing goes to the folders of whoever is packaging.
    xdg = for {"XDG_" <> _rest = name, _value} <- System.get_env(), do: {name, nil}
    env = [{"HOME", home} | xdg]
    result = run("timeout", ["60", Path.join(release, "launch")], env: env)
    write!(Path.join(bin, "erl"), Files.erl_script(), 0o755)

    case result do
      {:ok, output} ->
        if output =~ reached,
          do: :ok,
          else: {:error, "The release's start command doesn't start its Erlang:\n" <> output}

      {:error, message} ->
        {:error, "The packaged release doesn't start. " <> message}
    end
  end

  defp copy_release(app, erts, target) do
    File.mkdir_p!(target)

    # What starting the release in place leaves behind. tmp also holds its evaluated
    # configuration, with whatever secrets this machine's environment put there.
    for name <- File.ls!(app.release_dir), name not in ["tmp", "erl_crash.dump"] do
      File.cp_r!(Path.join(app.release_dir, name), Path.join(target, name))
    end

    File.rm_rf!(Path.join(target, "bin/erl_crash.dump"))

    # epmd listens for the whole computer, and is only of use to an app with a node name.
    for name <- File.ls!(Path.join([target, erts, "bin"])),
        name == "epmd" or name =~ ~r/\.(debug|valgrind|asan|lcnt)\./ do
      File.rm!(Path.join([target, erts, "bin", name]))
    end

    write!(Path.join(target, "launch"), Files.launch_script(app), 0o755)

    NativeLibrary.drop_spare(target)

    target
    |> Path.join("lib")
    |> File.ls!()
    |> Enum.filter(&(&1 =~ ~r/\Ahob_native-/))
    |> Enum.map(&Path.join([target, "lib", &1, "priv/native"]))
    |> Enum.filter(&File.dir?/1)
    |> Enum.find_value(:ok, &drop_unused_nifs/1)
  end

  # A production build loads hob_nif_<variant>.so, or a precompiled libhob_nif-v<version>-*.so.
  # Only that one is left if the release could say which it is. If not, there may be Rustler's plain
  # copy of the same library, and the inspector's builds, which are for development and large.
  # Returns nothing unless something is wrong.
  defp drop_unused_nifs(dir) do
    {development, others} = dir |> File.ls!() |> Enum.split_with(&(&1 =~ "inspect"))
    loaded? = Enum.any?(others, &(&1 =~ ~r/hob_nif[_-].+\.so\z/))
    plain = if loaded?, do: Enum.filter(others, &(&1 == "hob_nif.so")), else: []
    Enum.each(development ++ plain, &File.rm!(Path.join(dir, &1)))

    if development != [] and not loaded? do
      {:error,
       "This release has only hob's development library. Build it with MIX_ENV=prod mix release."}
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
           validate("desktop-file-validate", [entry]),
         {:ok, metainfo_warnings} <-
           "appstreamcli"
           |> validate(["validate", "--no-net", metainfo])
           |> warnings_pass() do
      {:ok, entry_warnings ++ metainfo_warnings}
    end
  end

  defp validate(tool, args) do
    if System.find_executable(tool) do
      with {:ok, _output} <- run(tool, args), do: {:ok, []}
    else
      {:ok, ["#{Path.basename(List.last(args))} wasn't checked: " <> checker_missing(tool)]}
    end
  end

  # appstreamcli also fails for what it only warns about, and newer versions warn about more, such
  # as a missing homepage. Only an error says that the file is wrong.
  defp warnings_pass({:error, message}) do
    lines = String.split(message, "\n")
    warnings = Enum.filter(lines, &String.starts_with?(&1, "W: "))

    if warnings == [] or Enum.any?(lines, &String.starts_with?(&1, "E: ")),
      do: {:error, message},
      else: {:ok, Enum.map(warnings, &"appstreamcli: #{&1}")}
  end

  defp warnings_pass(passed), do: passed

  defp checker_missing(tool),
    do: "#{tool} not found. On Debian and Ubuntu: sudo apt install #{@checkers[tool]}"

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

  # Libraries and Erlang's own programs. Not other programs: some carry their data behind the ELF
  # file, and strip would drop it. A library that strip doesn't know still ships, whole.
  defp strip(programs, release) do
    for path <- programs,
        path =~ ~r/\.so(\.\d+)*\z/ or String.starts_with?(path, release <> "/erts-"),
        {:error, message} <- [run("strip", ["--strip-unneeded", path])],
        do: message
  end

  # What readelf says of each file: the libraries it needs, where it looks for them, and which
  # glibc. Erlang's own program needs both, so silence about it means that the answer has changed
  # and can't be trusted for the others.
  defp headers(programs, beam) do
    read =
      Enum.reduce_while(programs, {:ok, %{}}, fn path, {:ok, headers} ->
        case run("readelf", ["--dynamic", "--version-info", "--wide", path]) do
          {:ok, output} -> {:cont, {:ok, Map.put(headers, path, output)}}
          error -> {:halt, error}
        end
      end)

    with {:ok, headers} <- read do
      if needed(headers[beam]) == [] or glibc_needed(headers[beam]) == nil,
        do: {:error, "Can't read what beam.smp needs from readelf's answer:\n" <> headers[beam]},
        else: {:ok, headers}
    end
  end

  defp needed(header),
    do: ~r/\(NEEDED\).*\[(.+)\]/ |> Regex.scan(header) |> Enum.map(&List.last/1)

  defp check_glibc(headers, release, limit) do
    needs =
      for {path, header} <- headers,
          version = glibc_needed(header),
          do: {version, Path.relative_to(path, release)}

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

  # Each library that a file needs, looked for where the loader would: along the file's own path
  # and then in the system's folders. What is found has to be in the release or in a Debian
  # package. dpkg-shlibdeps fails for some of the others, and only mentions the rest.
  defp check_libraries(headers, deb_root, triplet) do
    found =
      for {path, header} <- headers,
          library <- needed(header),
          folders = search_path(header, path) ++ system_folders(triplet),
          folder = Enum.find(folders, "", &File.exists?(Path.join(&1, library))),
          do: {Path.join(folder, library), Path.relative_to(path, deb_root)}

    libraries = found |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    with {:ok, provided} <- provided(libraries, deb_root) do
      foreign =
        for {library, file} <- found,
            library not in provided,
            do: "#{library}, which #{file} needs\n"

      if foreign == [] do
        :ok
      else
        {:error,
         "Other computers don't have these libraries, which are neither where the release looks " <>
           "for them nor in a Debian package:\n#{Enum.sort(foreign)}Ship each beside the file " <>
           "that needs it, and link that file with -Wl,-rpath,'$ORIGIN'."}
      end
    end
  end

  defp search_path(header, path) do
    for [_line, folders] <- Regex.scan(~r/\((?:RPATH|RUNPATH)\).*\[(.+)\]/, header),
        folder <- String.split(folders, ":"),
        folder = String.replace(folder, ["$ORIGIN", "${ORIGIN}"], Path.dirname(path)),
        String.starts_with?(folder, "/"),
        do: folder
  end

  defp system_folders(triplet) do
    for folder <- ["/usr/local/lib", "/lib", "/usr/lib"],
        sub <- [triplet, ""],
        do: Path.join(folder, sub)
  end

  # Those of `libraries` that are in the release or in a Debian package, links followed.
  defp provided(libraries, deb_root) do
    libraries = Enum.filter(libraries, &String.starts_with?(&1, "/"))

    with {:ok, output} <- run("realpath", [deb_root | libraries]) do
      [root | files] = String.split(output, "\n", trim: true)
      # /lib is a link to /usr/lib on newer systems, and packages list either.
      names = &[&1, String.replace_prefix(&1, "/usr/", "/")]
      own? = &String.starts_with?(&1, root <> "/")
      asked = files |> Enum.reject(own?) |> Enum.flat_map(names) |> Enum.uniq()
      packaged = packaged(asked)

      {:ok,
       for {library, file} <- Enum.zip(libraries, files),
           own?.(file) or Enum.any?(names.(file), &(&1 in packaged)) do
         library
       end}
    end
  end

  # It fails when it doesn't know one of the files, and lists the others all the same, as
  # `libc6:amd64: /lib/x86_64-linux-gnu/libc.so.6`.
  defp packaged([]), do: MapSet.new()

  defp packaged(files) do
    {_result, output} = run("dpkg-query", ["--search" | files])

    for line <- String.split(output, "\n"),
        not String.starts_with?(line, "diversion "),
        [_package, file] <- [String.split(line, ": ", parts: 2)],
        into: MapSet.new(),
        do: file
  end

  # What goes in Depends. dpkg-shlibdeps wants to run beside a source package's debian/control,
  # and takes the folder with DEBIAN in it for the package: only then does it follow $ORIGIN, and
  # know which libraries the package brings itself.
  defp shared_library_packages(app, arch, programs, deb_root) do
    package = Files.package_name(app)
    work = Path.join(Path.dirname(deb_root), "shlibdeps")
    File.mkdir_p!(Path.join(deb_root, "DEBIAN"))

    write!(
      Path.join(work, "debian/control"),
      "Source: #{package}\n\nPackage: #{package}\nArchitecture: #{arch}\n",
      0o644
    )

    with {:ok, output} <- run("dpkg-shlibdeps", ["-O" | programs], cd: work) do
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

    # As dpkg-gencontrol counts: whole kilobytes for a file, one for anything else.
    installed_kb =
      root
      |> walk()
      |> Enum.sum_by(fn
        {_path, %File.Stat{type: :regular, size: size}} -> div(size + 1023, 1024)
        _other -> 1
      end)

    control = Files.control(app, Map.put(control, :installed_kb, installed_kb))
    write!(Path.join(root, "DEBIAN/control"), control, 0o644)
    plain_modes!(root)

    run("dpkg-deb", ["--root-owner-group", "--build", root, deb])
  end

  # Where Debian wants a package's licences.
  defp copyright(app), do: Path.join(["usr/share/doc", Files.package_name(app), "copyright"])

  # Takes the release and the shared files over from the .deb's folder, which is done with them.
  defp build_tarball(app, deb_root, root) do
    release = Path.join(root, app.otp_app)

    File.mkdir!(root)
    File.rename!(Path.join([deb_root, "opt", app.otp_app]), release)
    # In the app's own folder, as what is in install/share goes to the person's.
    File.rename!(Path.join(deb_root, copyright(app)), Path.join(release, Notices.file_name()))
    File.rm_rf!(Path.join(deb_root, "usr/share/doc"))
    File.mkdir!(Path.join(release, "install"))
    File.rename!(Path.join(deb_root, "usr/share"), Path.join(release, "install/share"))
    write!(Path.join(root, "install.sh"), Files.install_script(app), 0o755)
    write!(Path.join(release, "uninstall.sh"), Files.uninstall_script(app), 0o755)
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
    {env, opts} = Keyword.pop(opts, :env, [])
    opts = [stderr_to_stdout: true, env: [{"LC_ALL", "C"} | env]] ++ opts

    # Looked up each time, as a tool can go while a large app is being packaged.
    with path when is_binary(path) <- System.find_executable(tool),
         {output, 0} <- System.cmd(path, args, opts) do
      {:ok, output}
    else
      nil ->
        package = @required_tools[tool] || @checkers[tool] || "coreutils"
        {:error, "#{tool} not found. On Debian and Ubuntu: sudo apt install #{package}"}

      {output, status} ->
        {:error, "#{tool} failed (exit #{status}):\n#{String.trim(output)}"}
    end
  end
end
