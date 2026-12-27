defmodule Roost.MixProject do
  use Mix.Project

  @version "0.4.1"
  @source_url "https://hex.pm/packages/roost/#{@version}/files"
  @docs_url "https://hexdocs.pm/roost/#{@version}"

  def project do
    [
      app: :roost,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      # The mutation runner starts its own copies of the property suite.
      test_ignore_filters: ["test/breaks.exs"],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "Declare a domain on Ecto and derive its functions, forms, SQL, access rules, APIs and migrations.",
      package: package(),
      docs: &docs/0,
      source_url: @source_url,
      homepage_url: @docs_url
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ecto_sql, "~> 3.15"},
      {:ecto_sqlite3, "~> 0.24", only: :test},
      {:postgrex, ">= 0.0.0", only: :test},
      {:stream_data, "~> 1.4", only: :test},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "Tutorial" => "#{@docs_url}/guides/tutorial.html",
        "Compare Ash and Ecto" => "#{@docs_url}/guides/comparison.html",
        "GitHub" => "https://github.com/vkryukov/roost",
        "Source" => @source_url
      },
      files: ~w(
        lib .formatter.exs mix.exs README.md ARCHITECTURE.md CHANGELOG.md LICENSE usage-rules.md
        docs/*.html docs/*.md
        examples/helpdesk/mix.exs examples/helpdesk/mix.lock examples/helpdesk/README.md
        examples/helpdesk/.formatter.exs examples/helpdesk/config examples/helpdesk/lib
        examples/helpdesk/priv/repo/migrations examples/helpdesk/test
      )
    ]
  end

  defp docs do
    guides = for page <- ~w(tutorial.html comparison.html), do: {page, File.read!("docs/#{page}")}

    [
      main: "readme",
      assets: %{guides => "guides"},
      source_url_pattern: "#{@source_url}/%{path}#L%{line}",
      extras: ~w(
          README.md usage-rules.md docs/expressions.md
          ARCHITECTURE.md docs/DECISIONS.md docs/open-work.md docs/aggregate-performance.md
          CHANGELOG.md LICENSE
        ),
      groups_for_extras: [
        Guides: ~r{README|usage-rules|expressions},
        Contributing: ~r{ARCHITECTURE|DECISIONS|open-work|aggregate-performance}
      ],
      groups_for_modules: [
        Schemas: [Roost.Schema, Roost.Scope, Roost.NotLoaded],
        Expressions: [Roost.Expr, Roost.Query],
        Operations: [
          Roost.Domain,
          Roost.Operation,
          Roost.NotVisible,
          Roost.Target,
          Roost.Changeset,
          Roost.Args,
          Roost.Page,
          Roost.Event,
          Roost.Transaction
        ],
        Surfaces: [
          Roost.Migration,
          Roost.Surface,
          Roost.Manifest,
          Roost.Json,
          Roost.Rules,
          Roost.Strict,
          Roost.Explanation
        ],
        Internals: [Roost.Compiler, Roost.Options]
      ]
    ]
  end
end
