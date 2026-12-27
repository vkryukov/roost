import Config

{database, _} = Code.eval_file("database.exs", __DIR__)

config :helpdesk,
       Helpdesk.Repo,
       database.("helpdesk_test#{System.get_env("MIX_TEST_PARTITION")}") ++
         [pool: Ecto.Adapters.SQL.Sandbox, pool_size: 10]

# Jobs are inserted (in the caller's transaction) but not run.
config :helpdesk, Oban, testing: :manual

config :logger, level: :warning
