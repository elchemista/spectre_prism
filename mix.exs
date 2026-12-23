defmodule SpectrePrism.MixProject do
  use Mix.Project

  @version "0.1.3"
  @source_url "https://github.com/elchemista/spectre_prism"

  def project do
    [
      app: :spectre_prism,
      name: "Spectre Prism",
      version: @version,
      package: package(),
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "Constraint-aware provider adapters and model selection for Spectre agents.",
      dialyzer: [plt_add_apps: [:mix]],
      docs: docs(),
      source_url: @source_url,
      homepage_url: @source_url
    ]
  end

  def application do
    [
      extra_applications: [:logger, :inets, :ssl]
    ]
  end

  defp deps do
    [
      spectre_dep(),
      {:req_llm, "~> 1.20"},
      {:mint, "~> 1.12.1"},
      {:bumblebee, "~> 0.7", optional: true},
      {:jason, "~> 1.4"},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp spectre_dep do
    case System.get_env("SPECTRE_PATH") do
      path when is_binary(path) and path != "" ->
        {:spectre, path: Path.expand(path, __DIR__), override: true}

      _unset ->
        {:spectre, "~> 0.4.2 or ~> 0.5.0"}
    end
  end

  defp docs do
    [
      assets: %{"docs/assets" => "docs/assets"},
      main: "readme",
      source_ref: @version,
      extras: [
        "README.md",
        "docs/INDEX.md",
        "docs/MIGRATING_TO_SPECTRE_0_4.md",
        "docs/LEGACY_0_3.md",
        "docs/PROVIDERS.md",
        "docs/PUBLIC_API.md",
        "CHANGELOG.md",
        "LICENSE"
      ]
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "Documentation" => "https://hexdocs.pm/spectre_prism/#{@version}",
        "Changelog" => "#{@source_url}/blob/#{@version}/CHANGELOG.md"
      },
      files: ~w(lib docs mix.exs .formatter.exs README.md CHANGELOG.md LICENSE)
    ]
  end
end
