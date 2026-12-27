import Config

# Roost's application-wide defaults: UUID v7 keys and foreign keys, UTC timestamps.
config :roost, id: :uuid_v7

config :helpdesk, ecto_repos: [Helpdesk.Repo]

config :helpdesk, Oban,
  repo: Helpdesk.Repo,
  queues: [default: 10]

# SQLite needs no server. ROOST_PG=1 runs the same application on PostgreSQL.
if System.get_env("ROOST_PG") do
  config :helpdesk, adapter: Ecto.Adapters.Postgres
  config :helpdesk, Oban, engine: Oban.Engines.Basic, notifier: Oban.Notifiers.Postgres
else
  config :helpdesk, adapter: Ecto.Adapters.SQLite3
  config :helpdesk, Oban, engine: Oban.Engines.Lite, notifier: Oban.Notifiers.PG
end

import_config "#{config_env()}.exs"
