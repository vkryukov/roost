defmodule Helpdesk.MixProject do
  use Mix.Project

  def project do
    [
      app: :helpdesk,
      version: "0.1.0",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      # The Repo is compiled for one database, so each has a build of its own.
      build_path: if(System.get_env("ROOST_PG"), do: "_build/postgres", else: "_build"),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases()
    ]
  end

  def application do
    [mod: {Helpdesk.Application, []}, extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # The published example has no sibling adapter checkouts.
  defp roost_deps do
    if File.dir?(Path.expand("../../packages/roost_json_api", __DIR__)) do
      [
        {:roost, path: "../..", override: true},
        {:roost_json_api, path: "../../packages/roost_json_api"},
        {:roost_mcp, path: "../../packages/roost_mcp"}
      ]
    else
      [{:roost, "~> 0.4.0"}, {:roost_json_api, "~> 0.1.0"}, {:roost_mcp, "~> 0.1.0"}]
    end
  end

  defp deps do
    roost_deps() ++
      [
        {:ecto_sql, "~> 3.15"},
        {:ecto_sqlite3, "~> 0.24"},
        {:postgrex, ">= 0.0.0"},
        {:oban, "~> 2.24"},
        {:jason, "~> 1.4"},
        {:phoenix_pubsub, "~> 2.1"},
        {:plug, "~> 1.18"},
        {:phoenix_html, "~> 4.2"},
        {:phoenix_ecto, "~> 4.6"}
      ]
  end

  defp aliases do
    [
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
