import Config

{database, _} = Code.eval_file("database.exs", __DIR__)
config :helpdesk, Helpdesk.Repo, database.("helpdesk_dev")
