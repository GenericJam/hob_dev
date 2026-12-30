defmodule HobDev.Release.Notices do
  @moduledoc """
  One text with the licences of what a finished `mix release` contains: Erlang/OTP, Elixir and
  the app's packages. The packagers put it into every app.

  `decisions/2026-12-30-licence-notices.md` says where the texts come from and what they don't
  cover.
  """

  require Logger

  alias HobDev.Release.Notices.{Package, Runtime, Text}

  # The notices that hob's own build makes for its native library, below that package's folder.
  @hob_notices "priv/THIRD_PARTY_NOTICES.md"

  @doc "What the file with the notices is called, wherever the system has no name for it."
  @spec file_name() :: String.t()
  def file_name, do: "THIRD-PARTY-NOTICES.txt"

  @doc """
  The notices for the release in `release_dir`, and in `warnings` what they lack, a sentence each.

  The text depends on the release and on its packages' sources, which `mix release` leaves in the
  project: they are looked for in the project that Mix is running. Without one, the text names the
  packages all the same, and a warning says that their licences weren't found.
  """
  @spec collect(Path.t()) ::
          {:ok, %{text: String.t(), warnings: [String.t()]}} | {:error, String.t()}
  def collect(release_dir) do
    with {:ok, name, version} <- release(release_dir) do
      project = project()
      {applications, others} = applications(release_dir)
      groups = Enum.group_by(applications, &group(&1, name, project))
      {packages, private} = groups |> Map.get(:package, []) |> packages(release_dir, project)
      {erlang, erlang_warnings} = Runtime.erlang(release_dir, Map.get(groups, :erlang, []))
      {elixir, elixir_warnings} = Runtime.elixir(Map.get(groups, :elixir, []))

      text =
        Text.compose("#{name} #{version}", Map.get(groups, :own, []) ++ private, [
          {"Erlang/OTP", erlang},
          {"Elixir", elixir},
          {"Packages", for({item, _warnings} <- packages, item, do: item)}
        ])

      warnings =
        erlang_warnings ++
          elixir_warnings ++
          without_mix(project, packages) ++
          Enum.flat_map(packages, &elem(&1, 1)) ++
          taken_for_own(private) ++
          for(other <- others, do: "lib/#{other} in the release isn't named in the notices.")

      {:ok, %{text: text, warnings: warnings}}
    end
  rescue
    # A folder or a licence file that may not be read.
    error in File.Error -> {:error, Exception.message(error)}
  end

  @doc """
  Writes the notices for the release in `release_dir` to `file`. What they lack goes to the log,
  for the packagers whose result has no place for it.
  """
  @spec write(Path.t(), Path.t()) :: :ok | {:error, String.t()}
  def write(release_dir, file) do
    with {:ok, notices} <- collect(release_dir),
         :ok <- write_file(file, notices.text) do
      Enum.each(notices.warnings, &Logger.warning/1)
    end
  end

  defp write_file(file, text) do
    with {:error, reason} <- File.write(file, text),
         do: {:error, "Can't write #{file}: #{:file.format_error(reason)}."}
  end

  # The release's own name and version, from the file that lists what is in it.
  defp release(dir) do
    with {:ok, start} <- File.read(Path.join(dir, "releases/start_erl.data")),
         [_erts, version] <- String.split(start),
         folder = Path.join([dir, "releases", version]),
         {:ok, files} <- File.ls(folder),
         [_ | _] = names <-
           for(file <- files, Path.extname(file) == ".rel", do: Path.rootname(file)),
         true <- File.dir?(Path.join(dir, "lib")) do
      case own_name(names, dir) do
        [name] ->
          {:ok, name, version}

        _none_or_several ->
          {:error,
           "Can't tell which release is in #{dir}: #{folder} has " <>
             "#{names |> Enum.sort() |> Enum.map_join(", ", &(&1 <> ".rel"))}. " <>
             "Delete the folder and run mix release again."}
      end
    else
      _missing -> {:error, "There is no release in #{dir}. Run mix release first."}
    end
  end

  # Of several, the one that the release has a start script for.
  defp own_name([name], _dir), do: [name]

  defp own_name(names, dir) do
    Enum.filter(names, fn name ->
      Enum.any?([name, name <> ".bat"], &File.regular?(Path.join([dir, "bin", &1])))
    end)
  end

  # `lib/` rather than the release's list: it is what gets shipped.
  defp applications(dir) do
    lib = Path.join(dir, "lib")

    {applications, others} =
      lib
      |> File.ls!()
      |> Enum.sort()
      |> Enum.map(&(application(lib, &1) || &1))
      |> Enum.split_with(&is_tuple/1)

    {applications, others}
  end

  # The .app file has the name; where the version starts can't be seen in `my-app-1.0-rc.1`.
  # Without one, only a folder that can be read in one way counts.
  defp application(lib, folder) do
    named =
      for file <- list_files(Path.join([lib, folder, "ebin"])),
          Path.extname(file) == ".app",
          name = Path.rootname(file),
          String.starts_with?(folder, name <> "-"),
          do: {name, String.replace_prefix(folder, name <> "-", "")}

    case {named, Regex.run(~r/\A([a-z]\w*)-(\d.*)\z/, folder)} do
      {[application | _], _match} -> application
      {[], [_all, name, version]} -> if File.dir?(Path.join(lib, folder)), do: {name, version}
      {[], nil} -> nil
    end
  end

  defp list_files(folder) do
    case File.ls(folder) do
      {:ok, files} -> Enum.sort(files)
      {:error, _reason} -> []
    end
  end

  # The project is asked first: a package can have the name of an Erlang application, or of the
  # release.
  defp group({application, _version}, release, project) do
    cond do
      application in project.own -> :own
      Map.has_key?(project.dependencies, application) -> :package
      application == release -> :own
      Runtime.erlang?(application) -> :erlang
      Runtime.elixir?(application) -> :elixir
      true -> :package
    end
  end

  # What Mix knows of the project whose release this is: its own applications, where the source of
  # each dependency is, and which of them are folders that somebody named with `path:`.
  defp project do
    if mix?() do
      scms = Mix.Project.deps_scms()
      umbrella = Map.keys(Mix.Project.apps_paths() || %{})

      %{
        own: for(app <- [Mix.Project.config()[:app] | umbrella], app, do: Atom.to_string(app)),
        dependencies:
          for {app, folder} <- Mix.Project.deps_paths(), into: %{} do
            {Atom.to_string(app), %{folder: folder, path?: scms[app] == Mix.SCM.Path}}
          end,
        deps: Mix.Project.deps_path()
      }
    else
      %{own: [], dependencies: %{}, deps: nil}
    end
  end

  defp mix? do
    List.keymember?(Application.started_applications(), :mix, 0) and Mix.Project.get() != nil
  end

  # Dependencies of another Mix environment than the one that runs are only found by their folder.
  defp source(application, project) do
    case project.dependencies do
      %{^application => source} ->
        source

      %{} ->
        folder = project.deps && Path.join(project.deps, application)
        %{folder: folder, path?: false}
    end
  end

  # The packages with the warnings about each, and apart from them the path dependencies that have
  # no licence. What others made inside one of those is still listed.
  defp packages(applications, release_dir, project) do
    {private, packages} =
      applications
      |> Enum.map(fn {name, version} = application ->
        source = source(name, project)
        shipped = Path.join([release_dir, "lib", "#{name}-#{version}"])
        above = above(source, name, project)
        found = Package.read(source.folder, above, shipped, depth(name))
        {application, source.path?, Map.put(found, :above?, above != [])}
      end)
      |> Enum.split_with(fn {{name, _version}, path?, found} ->
        path? and not found.licence? and found.declared == nil and name != "hob_native"
      end)

    described =
      for {application, _path?, found} <- packages, do: describe(application, found, release_dir)

    inside =
      for {{name, version}, _path?, found} <- private do
        others = %{found | declared: "the app's own, with others' work inside", licence?: true}

        {if(found.texts != [], do: item(name, version, others, [])),
         left_out("#{name} #{version}", found)}
      end

    {described ++ inside, Enum.map(private, &elem(&1, 0))}
  end

  # A git dependency can be a folder of its repository, with the licence at the top of that.
  defp above(%{path?: false, folder: folder}, name, %{deps: deps}) when folder != nil do
    top = Path.join(deps, name)

    folder
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.take_while(&String.starts_with?(&1, top <> "/"))
    |> Enum.map(&Path.dirname/1)
  end

  defp above(_source, _name, _project), do: []

  # hob's notices have the licences of what is compiled into its library, which are also among its
  # sources.
  defp depth("hob_native"), do: :top
  defp depth(_name), do: :all

  defp describe({name, version}, found, release_dir) do
    label = "#{name} #{version}"
    {joined, joined_warnings} = hob_notices(name, version, release_dir)

    {item(name, version, found, joined),
     package_warnings(label, version, found) ++ joined_warnings}
  end

  defp item(name, version, found, more_texts) do
    %{
      name: name,
      version: version,
      licence: found.declared,
      complete?: found.licence?,
      texts:
        for {file, text} <- found.texts ++ more_texts do
          {"#{name} #{version}: #{file}", text}
        end,
      parts: []
    }
  end

  defp left_out(label, found) do
    for {file, reason} <- found.left_out do
      case reason do
        :not_text ->
          "#{label}: #{file} isn't plain text and was left out."

        :too_large ->
          "#{label}: #{file} is larger than #{div(Package.largest(), 1_000_000)} MB and was left out."

        :link ->
          "#{label}: #{file} is a link, and not a relative one to a file in the package, " <>
            "so it was left out."
      end
    end
  end

  defp hob_notices("hob_native", version, release_dir) do
    case Package.read_text(Path.join([release_dir, "lib", "hob_native-#{version}"]), @hob_notices) do
      {:ok, text} ->
        {[{@hob_notices, text}], []}

      {:error, _reason} ->
        {[],
         [
           "hob_native #{version} has no readable #{@hob_notices} in the release, so the notices " <>
             "don't name what is compiled into hob's library."
         ]}
    end
  end

  defp hob_notices(_name, _version, _release_dir), do: {[], []}

  defp package_warnings(label, version, found) do
    Enum.concat([
      if(found.licence?, do: [], else: [missing_licence(label, found)]),
      if(found.version in [nil, version],
        do: [],
        else: ["#{label}: the licence is from version #{found.version}, which is in deps."]
      ),
      left_out(label, found)
    ])
  end

  defp missing_licence(label, %{source?: false}),
    do: "#{label}: its source wasn't found, so its licence isn't in the notices."

  defp missing_licence(label, %{declared: nil, above?: true}),
    do:
      "#{label} comes without a licence file. It is a folder of a git repository, and what was " <>
        "fetched of that has none above it either."

  defp missing_licence(label, %{declared: nil}),
    do: "#{label} comes without a licence file, and without metadata that names a licence."

  defp missing_licence(label, %{declared: declared}),
    do: "#{label} comes without a licence file. Its metadata says #{declared}."

  defp without_mix(%{deps: nil}, [_ | _]) do
    [
      "No Mix project is running, so the packages' sources with their licences weren't looked for."
    ]
  end

  defp without_mix(_project, _packages), do: []

  defp taken_for_own([]), do: []

  defp taken_for_own(private) do
    names = Enum.map_join(private, ", ", fn {name, version} -> "#{name} #{version}" end)

    [
      "Taken for your own code, as path dependencies without a licence file: #{names}. " <>
        "If one is somebody else's, put its licence in its folder."
    ]
  end
end
