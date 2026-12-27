defmodule Helpdesk.Repo.Migrations.AddIndexes do
  use Ecto.Migration

  def change do
    create index(:audit_entries, [:tenant_id, :ticket_id])
  end
end
