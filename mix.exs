defmodule SootCore.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/soot-iot/soot_core"

  def project do
    [
      app: :soot_core,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      # Scripts run by test/integration/generated_app.sh, not by `mix test`.
      test_ignore_filters: [&String.starts_with?(&1, "test/integration/")],
      start_permanent: Mix.env() == :prod,
      consolidate_protocols: Mix.env() != :test,
      deps: deps(),
      description: description(),
      package: package(),
      source_url: @source_url,
      docs: docs(),
      aliases: aliases(),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit, :plug, :public_key, :crypto, :ssl],
        plt_core_path: "priv/plts",
        plt_local_path: "priv/plts",
        list_unused_filters?: true
      ],
      usage_rules: [
        file: "AGENTS.md",
        usage_rules: [:ash, :igniter, :usage_rules]
      ]
    ]
  end

  defp aliases do
    [
      format: "format --migrate",
      credo: "credo --strict"
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :public_key, :ssl]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "Tenants, devices, batches, enrollment, and state machine for the Soot IoT framework."
  end

  defp package do
    [
      licenses: ["MIT"],
      files: ~w(lib .formatter.exs mix.exs README* LICENSE* CHANGELOG*),
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md", "CHANGELOG.md"]
    ]
  end

  defp deps do
    [
      {:ash, "~> 3.39"},
      {:ash_state_machine, "~> 0.3"},
      {:ash_pki, github: "soot-iot/ash_pki", branch: "main"},
      {:plug, "~> 1.20"},
      {:jason, "~> 1.4"},
      {:nimble_csv, "~> 1.3"},
      {:x509, "~> 0.9"},
      # The resources have policies, and Ash needs a SAT solver to
      # evaluate them but depends on none itself. ash_pki requires it too.
      {:simple_sat, "~> 0.1"},
      {:igniter, "~> 0.9", optional: true},

      # Dev / test
      {:bandit, "~> 1.8", only: [:test]},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.19", only: [:dev, :test], runtime: false},
      {:usage_rules, "~> 1.3", only: [:dev], runtime: false}
    ]
  end
end
