defmodule Helpdesk.Support.AuditEntry do
  use Roost.Schema, tenant: :tenant_id

  schema "audit_entries" do
    field :actor_id, Ecto.UUID
    field :event, :string, required: true
    belongs_to :ticket, Helpdesk.Support.Ticket
    timestamps(updated_at: false)
  end

  permit :read, actor.role == :admin
end
