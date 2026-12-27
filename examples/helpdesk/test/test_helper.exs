# SQLite has one writer at a time, so there the tests run one by one.
sqlite? = Helpdesk.Repo.__adapter__() == Ecto.Adapters.SQLite3
ExUnit.start(if sqlite?, do: [max_cases: 1], else: [])
Ecto.Adapters.SQL.Sandbox.mode(Helpdesk.Repo, :manual)
