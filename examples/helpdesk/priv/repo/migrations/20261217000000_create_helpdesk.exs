defmodule Helpdesk.Repo.Migrations.CreateHelpdesk do
  use Ecto.Migration

  def change do
    create table(:representatives, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :tenant_id, :uuid, null: false
      add :name, :string, null: false
      add :team, :string
      add :active, :boolean, null: false, default: true
      timestamps(type: :utc_datetime)
    end

    create index(:representatives, [:tenant_id])

    create table(:tickets, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :tenant_id, :uuid, null: false
      add :subject, :string, null: false
      add :status, :string, null: false
      add :priority, :string, null: false
      add :sla_hours, :integer, null: false
      add :version, :integer, null: false
      add :internal_notes, :text
      add :closed_at, :utc_datetime
      add :escalated_at, :utc_datetime
      add :deleted_at, :utc_datetime
      add :representative_id, references(:representatives, type: :uuid, on_delete: :nilify_all)
      timestamps(type: :utc_datetime)
    end

    create index(:tickets, [:tenant_id, :status])
    create index(:tickets, [:representative_id])

    create table(:audit_entries, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :tenant_id, :uuid, null: false
      add :ticket_id, references(:tickets, type: :uuid, on_delete: :delete_all)
      add :actor_id, :uuid
      add :event, :string, null: false
      timestamps(type: :utc_datetime, updated_at: false)
    end
  end
end
