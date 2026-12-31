defmodule HobDev.MixProject do
  use Mix.Project

  @version "0.1.0-dev"
  @source_url "https://github.com/GenericJam/hob_dev"

  # hob isn't on Hex yet. To move to a newer one: change the commit, `mix deps.update hob`.
  @hob_ref "c70a476a75462fd5b55ce9b8640f72dba98e04c1"

  def project do
    [
      app: :hob_dev,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description: "Development tools for hob, the desktop UI framework for Elixir",
      source_url: @source_url,
      package: package(),
      docs: docs()
    ]
  end

  def application, do: [extra_applications: [:logger, :ssl]]

  # `mix ci` ends in `mix test`, which refuses to run in :dev from an alias.
  def cli, do: [preferred_envs: [ci: :test]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp aliases do
    [
      setup: ["deps.get", "cmd git config core.hooksPath .githooks"],
      ci: [
        "compile --warnings-as-errors",
        "format --check-formatted",
        "credo --strict",
        "ex_dna --max-clones 0",
        "test"
      ]
    ]
  end

  # mix_unused is left out on purpose: 0.4.1 crashes on OTP 28 and later.
  defp deps do
    [
      hob(),
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.2.8"},
      # The HTTP server for `mix hob.server` only: the other tasks need none, so an app
      # that runs the server adds Bandit itself.
      {:bandit, "~> 1.5", optional: true},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_slop, "~> 0.4", only: [:dev, :test], runtime: false},
      {:jump_credo_checks, "~> 0.1.0", only: [:dev, :test], runtime: false},
      {:ex_dna, "~> 1.5", only: [:dev, :test], runtime: false},
      {:reach, "~> 2.7", only: [:dev, :test], runtime: false},
      # Run as `mix do app.start + deps.audit`: alone it can fail because
      # yaml_elixir isn't started.
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:stream_data, "~> 1.4", only: [:dev, :test]},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  # HOB_CHECKOUT names a checkout of the hob repository, for work on both at once.
  defp hob do
    case System.get_env("HOB_CHECKOUT") do
      unset when unset in [nil, ""] ->
        {:hob, git: "https://github.com/GenericJam/hob.git", ref: @hob_ref, sparse: "apps/hob"}

      checkout ->
        {:hob, path: Path.join(Path.expand(checkout), "apps/hob")}
    end
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"
      },
      # The launcher file by file: cargo's target/ may be beside its source.
      files:
        ~w(lib docs priv/notices .formatter.exs mix.exs README.md CHANGELOG.md LICENSE) ++
          ~w(priv/windows_launcher/src priv/windows_launcher/build.rs) ++
          ~w(priv/windows_launcher/Cargo.toml priv/windows_launcher/Cargo.lock)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_url_pattern: @source_url <> "/blob/main/%{path}#L%{line}",
      extras: [
        "README.md": [title: "hob_dev"],
        "docs/dev-server.md": [title: "Server, smoke, monkey and recorder"],
        "docs/release.md": [title: "Making packages"],
        "docs/release-linux.md": [title: "Packaging for Linux"],
        "docs/release-macos.md": [title: "Packaging for macOS"],
        "docs/release-windows.md": [title: "Packaging for Windows"],
        "CHANGELOG.md": [title: "Changelog"]
      ]
    ]
  end
end
