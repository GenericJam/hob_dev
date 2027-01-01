defmodule HobDev.Release.Build do
  @moduledoc """
  Builds an app's production release from a task that runs in `:dev`: hob_dev exists only there,
  and must not be in the release.
  """

  alias Hob.DevServer.Launcher.WindowsElixir

  @remove "The production build goes there. Remove it, and it is made again."

  @doc """
  Runs `mix release` in a new VM with `MIX_ENV=prod`, for the project in the current folder.
  `project` is its `Mix.Project.config/0`. The release goes to `release_dir`, which must not exist
  yet; its output goes to the terminal.

  Dependencies that are compiled for production stay so. The app itself is compiled again, and so is
  a dependency in a folder of the author's whose `priv` Mix had to copy: it does that where it can't
  make links, and never takes out what has been deleted since.
  """
  @spec run(keyword(), Path.t()) :: :ok | {:error, String.t()}
  def run(project, release_dir) do
    app = Atom.to_string(project[:app])
    build_path = build_path(project)
    libraries = Path.join(build_path, "lib")

    with :ok <- check_parent(Path.dirname(build_path)),
         :ok <- check_folders([build_path, libraries]) do
      delete_in(libraries, [app | copied(libraries)])
      release(app, project, build_path, release_dir)
    end
  end

  defp release(app, project, build_path, release_dir) do
    # Mix wants the name if mix.exs has releases, and refuses it if not.
    name = if project[:releases] in [nil, []], do: [], else: [app]
    # Quiet, or it ends by saying how to start a release that is gone when the packages are made.
    options = ["--quiet", "--version", project[:version], "--path", release_dir]
    {program, args} = command(["release"] ++ name ++ options)
    # Named here, so that it is built where was cleaned, whatever Mix would choose.
    env = [{"MIX_ENV", "prod"}, {"MIX_BUILD_PATH", build_path}]

    case System.cmd(program, args, env: env, use_stdio: false) do
      {_output, 0} ->
        # From a release with the step :tar, which writes it into the folder it packs.
        delete_in(release_dir, ["#{app}-#{project[:version]}.tar.gz"])

      {_output, status} ->
        {:error, "The release doesn't build: mix release failed (exit #{status}). See above."}
    end
  end

  # Goes by what is in `folder`, so that a name such as "../notes" can't lead out of it.
  defp delete_in(folder, names) do
    case File.ls(folder) do
      {:ok, present} ->
        for name <- present, name in names, do: File.rm_rf!(Path.join(folder, name))

      {:error, :enoent} ->
        []
    end

    :ok
  end

  # Where production is built, which nobody else decides. As a rule it is Mix's own place for it, so
  # that dependencies compiled there are used again. MIX_BUILD_PATH is one folder for whatever the
  # environment is, so in there it gets a name of our own, and nothing outside it is touched.
  defp build_path(project) do
    case System.get_env("MIX_BUILD_PATH") do
      unset when unset in [nil, ""] -> Path.expand("prod", project[:build_path] || "_build")
      folder -> Path.expand("hob_release_prod", folder)
    end
  end

  # Asked separately, because Windows says of what is below a file that it isn't there. This one may be
  # a link, as nothing is deleted but below `build_path`.
  defp check_parent(folder) do
    case File.stat(folder) do
      {:ok, %{type: type}} when type != :directory -> not_a_folder(folder)
      _folder_or_nothing_yet -> :ok
    end
  end

  # What is behind a link isn't known to be Mix's, so nothing is deleted there.
  defp check_folders(folders) do
    Enum.find_value(folders, :ok, fn folder ->
      case File.lstat(folder) do
        {:ok, %{type: :directory}} ->
          nil

        {:error, :enoent} ->
          nil

        {:ok, %{type: :symlink}} ->
          {:error, "#{folder} is a link, and what it leads to would be deleted. #{@remove}"}

        {:ok, _file} ->
          not_a_folder(folder)

        {:error, reason} ->
          {:error, "Can't use #{folder} for the build: #{:file.format_error(reason)}."}
      end
    end)
  end

  defp not_a_folder(path), do: {:error, "#{path} isn't a folder. #{@remove}"}

  # Dependencies given as a path, siblings in an umbrella among them.
  defp copied(libraries) do
    for {name, Mix.SCM.Path} <- Mix.Project.deps_scms(),
        name = Atom.to_string(name),
        match?({:ok, %{type: :directory}}, File.lstat(Path.join([libraries, name, "priv"]))),
        do: name
  end

  # The Elixir that runs this, and not another one that PATH may have.
  defp command(args) do
    bin = Path.expand("../../bin", Application.app_dir(:elixir))
    args = [Path.join(bin, "mix") | args]

    if match?({:win32, _name}, :os.type()),
      do: WindowsElixir.command(Path.join(bin, "elixir.bat"), args, %{}),
      else: {Path.join(bin, "elixir"), args}
  end
end
