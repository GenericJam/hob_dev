defmodule HobDev.Release.Build do
  @moduledoc """
  Builds an app's production release from a task that runs in `:dev`: hob_dev exists only there,
  and must not be in the release.
  """

  alias Hob.DevServer.Launcher.WindowsElixir

  @doc """
  Runs `mix release` in a new VM with `MIX_ENV=prod`, for the project in the current folder.
  `project` is its `Mix.Project.config/0`. The release goes to `release_dir`, which must not exist
  yet; its output goes to the terminal.

  Dependencies that are compiled for production stay so. The app itself is compiled again: where
  Mix can't link to `priv` it copies it, and never takes out what has been deleted since.
  """
  @spec run(keyword(), Path.t()) :: :ok | {:error, String.t()}
  def run(project, release_dir) do
    app = Atom.to_string(project[:app])
    build_path = project |> Mix.Project.build_path() |> Path.dirname() |> Path.join("prod")
    File.rm_rf!(Path.join([build_path, "lib", app]))

    # Mix wants the name if mix.exs has releases, and refuses it if not.
    name = if project[:releases] in [nil, []], do: [], else: [app]
    # Quiet, or it ends by saying how to start a release that is gone when the packages are made.
    options = ["--quiet", "--version", project[:version], "--path", release_dir]
    {program, args} = command(["release"] ++ name ++ options)
    # Named here, as one in the environment would be this VM's too.
    env = [{"MIX_ENV", "prod"}, {"MIX_BUILD_PATH", build_path}]

    case System.cmd(program, args, env: env, use_stdio: false) do
      {_output, 0} ->
        # From a release with the step :tar, which writes it into the folder it packs.
        File.rm(Path.join(release_dir, "#{app}-#{project[:version]}.tar.gz"))

        if File.dir?(release_dir),
          do: :ok,
          else: {:error, "mix release reported success, but made no #{release_dir}."}

      {_output, status} ->
        {:error, "The release doesn't build: mix release failed (exit #{status}). See above."}
    end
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
