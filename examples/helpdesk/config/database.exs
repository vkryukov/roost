# Connection settings shared by dev and test.
fn database ->
  if System.get_env("ROOST_PG") do
    base = [
      database: database,
      username: System.get_env("PGUSER", System.get_env("USER")),
      password: System.get_env("PGPASSWORD")
    ]

    # PGHOST may be a host name or a socket directory.
    case System.get_env("PGHOST", "localhost") do
      "/" <> _ = dir -> base ++ [socket_dir: dir]
      host -> base ++ [hostname: host]
    end
  else
    # SQLite has one writer at a time. An immediate transaction waits for its turn when it begins,
    # so what it reads first is still true when it writes.
    [
      database: Path.expand("../#{database}.db", __DIR__),
      default_transaction_mode: :immediate,
      busy_timeout: 10_000
    ]
  end
end
