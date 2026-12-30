defmodule Hob.DevServer.MixProject do
  use Mix.Project

  @version "0.1.0-dev"
  @source_url "https://github.com/GenericJam/hob"
  @umbrella_root __DIR__ |> Path.dirname() |> Path.dirname()
  # False when the package is fetched as a dependency (parent directory is not `apps`).
  @in_umbrella Path.basename(Path.dirname(__DIR__)) == "apps" and
                 File.exists?(Path.join(@umbrella_root, "mix.exs"))
  # `hex:` on a sibling makes `mix hex.build` list it as a package requirement, but Hex
  # then reads that sibling's own dependencies from mix.lock, where it has none: a build
  # started in this directory would leave out hob's dependencies. Only the Hex tasks get it.
  @hex_task Enum.any?(System.argv(), &(&1 in ~w(hex.build hex.publish)))

  def project do
    [
      app: :hob_dev,
      version: @version,
      build_path: project_path("_build", "_build"),
      config_path: project_path("config/config.exs", "config/config.exs"),
      deps_path: project_path("deps", "deps"),
      lockfile: project_path("mix.lock", "mix.lock"),
      elixir: "~> 1.20",
      elixirc_options: [check_cwd: false],
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      package: package(),
      description:
        "Development server for Hob applications: an MCP endpoint and dashboard that let agents launch, drive and inspect running apps.",
      source_url: @source_url,
      homepage_url: @source_url,
      docs: docs()
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]

  defp project_path(umbrella_path, package_path) do
    if @in_umbrella, do: Path.join(@umbrella_root, umbrella_path), else: package_path
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp package do
    [
      name: "hob_dev",
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp deps do
    [
      hob_dependency(),
      # The HTTP server for `mix hob.server` only: the other tasks need none, so an app
      # depending on hob_dev adds Bandit itself to run the server.
      {:bandit, "~> 1.5", optional: true},
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.2.8"},
      {:ex_doc, "~> 0.40.3", only: :dev, runtime: false}
    ]
  end

  defp hob_dependency do
    case System.get_env("HOB_PACKAGE_VALIDATION_ROOT") do
      nil ->
        if @in_umbrella,
          do: {:hob, "== #{@version}", [in_umbrella: true] ++ hex(:hob)},
          else: {:hob, "== #{@version}"}

      root ->
        {:hob, path: Path.join(root, "hob"), override: true}
    end
  end

  defp hex(app), do: if(@hex_task, do: [hex: app], else: [])

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md", "CHANGELOG.md"],
      filter_modules: &documented_module?/2
    ]
  end

  defp documented_module?(module, _metadata),
    do:
      module in [
        Hob.DevServer,
        Mix.Tasks.Hob.Server,
        Mix.Tasks.Hob.Smoke,
        Mix.Tasks.Hob.Record,
        Mix.Tasks.Hob.Gen.FlowTest,
        Mix.Tasks.Hob.Monkey
      ]
end
