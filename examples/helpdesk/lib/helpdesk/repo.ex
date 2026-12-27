defmodule Helpdesk.Repo do
  # SQLite, or PostgreSQL with ROOST_PG=1: see config/config.exs.
  use Ecto.Repo,
    otp_app: :helpdesk,
    adapter: Application.compile_env!(:helpdesk, :adapter)

  use Roost.Transaction
  use Roost.Strict, enabled: Mix.env() == :test
end
