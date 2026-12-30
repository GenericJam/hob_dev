defmodule HobDev.MixProject do
  use Mix.Project

  @version "0.1.0-dev"
  @source_url "https://github.com/GenericJam/hob_dev"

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

  def application, do: [extra_applications: [:logger]]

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

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"
      },
      # The launcher file by file: cargo's target/ may be beside its source.
      files:
        ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE) ++
          ~w(priv/windows_launcher/.cargo priv/windows_launcher/src) ++
          ~w(priv/windows_launcher/Cargo.toml priv/windows_launcher/Cargo.lock) ++
          ~w(priv/windows_launcher/build.rs)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_url_pattern: @source_url <> "/blob/main/%{path}#L%{line}",
      extras: [
        "README.md": [title: "hob_dev"],
        "CHANGELOG.md": [title: "Changelog"]
      ]
    ]
  end
end
