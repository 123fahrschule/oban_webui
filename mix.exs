defmodule ObanWebUI.MixProject do
  use Mix.Project

  def project do
    [
      app: :oban_webui,
      version: "0.1.0",
      elixir: "~> 1.18",
      description: "Open-source LiveView dashboard for Oban",
      source_url: "https://github.com/123fahrschule/oban_webui",
      package: package(),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger],
      mod: {ObanWebUI.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ecto_sql, "~> 3.11"},
      {:oban, "~> 2.17"},
      {:phoenix, "~> 1.7"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_view, "~> 1.0"},
      {:cognit, github: "123fahrschule/cognit", tag: "0.2.18"}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => "https://github.com/123fahrschule/oban_webui"}
    ]
  end
end
