defmodule HobDev.Release.Notices do
  @moduledoc """
  One text with the licences of what a finished `mix release` contains: Erlang/OTP, Elixir and
  the app's packages. The packagers put it into every app.

  `decisions/2026-12-30-licence-notices.md` says where the texts come from and what they don't
  cover.
  """

  require Logger

  alias HobDev.Release.Notices.{Files, Package, Runtime, Text}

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
          for other <- others do
            "lib/#{other} isn't an application in the release, so the notices don't name it."
          end

      {:ok, %{text: text, warnings: warnings}}
    end
  rescue
    # A folder or a licence file that may not be read.
    error in File.Error -> {:error, Exception.message(error)}
  end

  @doc """
  Writes the notices for the release in `release_dir` to `file`, and calls `warn` with each sentence
  about what they lack: for the packagers whose result has no place for it.
  """
  @spec write(Path.t(), Path.t(), (String.t() -> any())) :: :ok | {:error, String.t()}
  def write(release_dir, file, warn \\ &Logger.warning/1) do
    with {:ok, notices} <- collect(release_dir),
         :ok <- write_file(file, notices.text) do
      Enum.each(notices.warnings, warn)
    end
  end

  defp write_file(file, text) do
    with {:error, reason} <- File.write(file, text),
         do: {:error, "Can't write #{file}: #{:file.format_error(reason)}."}
  end

  # The release's own name and version, from the file that lists what is in it.
  defp release(dir) do
    with {:ok, start} <- Files.open(dir, "releases/start_erl.data", &IO.binread(&1, :eof)),
         [_erts, version] <- String.split(start),
         folder = Path.join("releases", version),
         [_ | _] = names <- named(dir, folder, ".rel"),
         {:ok, :directory} <- Files.type(dir, "lib") do
      case own_name(names, dir) do
        [name] ->
          {:ok, name, version}

        _none_or_several ->
          {:error,
           "Can't tell which release is in #{dir}: #{folder} has " <>
             "#{Enum.map_join(names, ", ", &(&1 <> ".rel"))}. " <>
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
      Enum.any?(
        [name, name <> ".bat"],
        &(Files.type(dir, Path.join("bin", &1)) == {:ok, :regular})
      )
    end)
  end

  # `lib/` rather than the release's list: it is what gets shipped.
  defp applications(dir) do
    {:ok, entries} = Files.list(dir, "lib")

    {applications, others} =
      entries
      |> Enum.map(fn {folder, _type} -> application(dir, folder) || folder end)
      |> Enum.split_with(&is_tuple/1)

    {applications, others}
  end

  # By the .app file, which every application has: where the version starts can't be seen in
  # `my-app-1.0-rc.1`.
  defp application(dir, folder) do
    Enum.find_value(named(dir, Path.join(["lib", folder, "ebin"]), ".app"), fn name ->
      case String.split(folder, name <> "-", parts: 2) do
        ["", version] when version != "" -> {name, version}
        _another -> nil
      end
    end)
  end

  # The names of the files in `folder` that end in `extension`, without that.
  defp named(dir, folder, extension) do
    case Files.list(dir, folder) do
      {:ok, entries} ->
        for {file, _type} <- entries,
            Path.extname(file) == extension,
            Files.type(dir, Path.join(folder, file)) == {:ok, :regular},
            do: Path.rootname(file)

      {:error, _reason} ->
        []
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
        {place, above} = places(source, name, project)
        shipped = {release_dir, "lib/#{name}-#{version}"}
        found = Package.read(place, above, shipped, depth(name))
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

  # Where a package's source is, and the folders of the same repository above it: a git dependency
  # can be a folder of its repository, with the licence at the top of that.
  defp places(%{folder: nil}, _name, _project), do: {nil, []}

  defp places(%{path?: path?, folder: folder}, name, project) do
    root = Path.join(project.deps, name)

    if not path? and String.starts_with?(folder, root <> "/") do
      names = folder |> Path.relative_to(root) |> Path.split()
      [below | above] = for count <- length(names)..0//-1, do: {root, below(names, count)}
      {below, above}
    else
      {{folder, ""}, []}
    end
  end

  defp below(names, count), do: names |> Enum.take(count) |> Enum.join("/")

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
          "#{label}: #{file} is larger than #{div(Files.largest(), 1_000_000)} MB and was left out."

        :outside ->
          "#{label}: #{file} is a link that leads out of the package, so it was left out."

        :missing ->
          "#{label}: #{file} isn't a file that can be read, and was left out."
      end
    end
  end

  defp hob_notices("hob_native", version, release_dir) do
    case Package.read_text(release_dir, Path.join("lib/hob_native-#{version}", @hob_notices)) do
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
