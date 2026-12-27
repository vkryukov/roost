alias Roost.Test.{Migration, PgRepo, SqliteRepo}

{:ok, _} = SqliteRepo.start_link(database: ":memory:", pool_size: 1, log: false)
Ecto.Migrator.up(SqliteRepo, 1, Migration, log: false)

# ROOST_PG=1 also runs every test against a local PostgreSQL, in a throwaway database that is
# created here and dropped when the suite ends.
if System.get_env("ROOST_PG") do
  pg = [
    database: "roost_test_#{System.pid()}",
    socket_dir: System.get_env("ROOST_PG_SOCKET_DIR", "/tmp"),
    username: System.get_env("ROOST_PG_USER", System.get_env("USER")),
    log: false
  ]

  :ok = Ecto.Adapters.Postgres.storage_up(pg)
  {:ok, _} = PgRepo.start_link(pg)
  Ecto.Migrator.up(PgRepo, 1, Migration, log: false)

  ExUnit.after_suite(fn _ ->
    PgRepo.stop()
    Ecto.Adapters.Postgres.storage_down(pg)
  end)

  ExUnit.start()
else
  ExUnit.start(exclude: [:postgres])
end
