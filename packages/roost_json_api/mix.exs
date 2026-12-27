defmodule RoostJsonApi.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://hex.pm/packages/roost_json_api/#{@version}/files"

  def project do
    [
      app: :roost_json_api,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "A JSON:API surface over a Roost domain, with an OpenAPI document.",
      package: package(),
      docs: [main: "readme", extras: ["README.md"], source_url_pattern: "#{@source_url}/%{path}#L%{line}"],
      source_url: @source_url
    ]
  end

  def application, do: [extra_applications: [:logger]]

  # The tests run on the schemas, domains and repos of Roost's own.
  defp elixirc_paths(:test), do: ["lib", "test/support", Path.expand("../../test/support", __DIR__)]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      roost_dep(Mix.env()),
      {:plug, "~> 1.14"},
      {:ecto_sqlite3, "~> 0.24", only: :test},
      {:postgrex, ">= 0.0.0", only: :test},
      {:stream_data, "~> 1.4", only: :test},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false}
    ]
  end

  # Run the shared test suite against the core in this checkout.
  defp roost_dep(:test), do: {:roost, path: "../.."}
  defp roost_dep(_), do: {:roost, "~> 0.4.0"}

  defp package do
    [
      licenses: ["MIT"],
      links: %{"Source" => @source_url, "Roost tutorial" => "https://hexdocs.pm/roost/0.4.1/guides/tutorial.html"},
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE)
    ]
  end
end
