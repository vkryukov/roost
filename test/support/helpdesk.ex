defmodule Roost.Test.Helpdesk.Rep do
  use Roost.Schema, tenant: :tenant_id

  schema "reps" do
    field(:tenant_id, :integer)
    field(:name, :string)
    field(:team, :string)
    has_many(:tickets, Roost.Test.Helpdesk.Ticket, foreign_key: :rep_id)

    derive :open_tickets, :integer, count(tickets, status == :open)
    derive :total_tickets, :integer, count(tickets)
    derive :busy?, :boolean, open_tickets >= 2

    derive :percent_open, :float, coalesce(open_tickets / total_tickets * 100, 0)
  end

  permit :read, actor.role in [:admin, :rep]
end

defmodule Roost.Test.Helpdesk.Ticket do
  use Roost.Schema, tenant: :tenant_id

  schema "tickets" do
    field(:tenant_id, :integer)
    field(:subject, :string)
    field(:status, Ecto.Enum, values: [:open, :closed], default: :open)
    field(:sla_hours, :integer, default: 24)
    field(:version, :integer, default: 1)
    field(:internal_notes, :string)
    field(:closed_at, :utc_datetime)
    field(:inserted_at, :utc_datetime)
    belongs_to(:rep, Roost.Test.Helpdesk.Rep)

    derive :overdue?, :boolean, status == :open and inserted_at < ago(sla_hours, :hour)
    derive :label, :string, coalesce(rep.name, "Unassigned") <> ": " <> subject
  end

  permit [:read, :close], actor.role == :admin
  permit :read, actor.role == :rep and rep.team == actor.team
  permit :close, actor.role == :rep and rep_id == actor.id
  permit :note, actor.role == :rep and rep.team == actor.team
  forbid :all, actor.suspended
  forbid :all, actor.expires_at < now()

  hide :internal_notes, unless: actor.role == :admin
end
