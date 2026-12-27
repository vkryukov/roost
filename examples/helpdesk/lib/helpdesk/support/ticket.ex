# An ordinary Ecto schema: UUID v7 keys, UTC timestamps and the
# tenant_id column are defaults (config :roost, id: :uuid_v7).
defmodule Helpdesk.Support.Ticket do
  use Roost.Schema, tenant: :tenant_id

  schema "tickets" do
    field :subject, :string, required: true, min_length: 3, description: "What is wrong, in a few words."
    field :status, Ecto.Enum, values: [:open, :closed], default: :open
    field :priority, Ecto.Enum, values: [:low, :normal, :high, :urgent], default: :normal
    field :sla_hours, :integer, default: 24
    field :version, :integer, default: 1
    field :internal_notes, :string
    field :closed_at, :utc_datetime
    field :escalated_at, :utc_datetime
    field :deleted_at, :utc_datetime
    belongs_to :representative, Helpdesk.Support.Representative
    timestamps()

    predicate :mine?, representative_id == actor.id

    # A value computed from the row.
    derive :overdue?, :boolean, status == :open and inserted_at < ago(sla_hours, :hour)

    # A value computed through a relationship.
    derive :assignee_label, :string, coalesce(representative.name, "Unassigned") <> " [" <> priority <> "]"

    # A value computed in Elixir, not in SQL.
    derive :hours_to_breach, :integer,
      from: [:sla_hours, :inserted_at],
      with: &Helpdesk.Support.Sla.hours_to_breach/2
  end

  # A permit names abilities. A write's ability is its operation's name unless the operation
  # declares ability:, so bump_ticket and escalate_ticket share :raise_priority.
  permit :all, actor.role == :admin

  permit :read, representative.team == actor.team
  permit [:close_ticket, :raise_priority], mine?

  # Soft delete: a rule and an operation (remove_ticket in the domain).
  forbid :all, not is_nil(deleted_at)

  hide :internal_notes, unless: actor.role == :admin

  # For the list the front page shows. A foreign key gets an index of its own.
  index :status
end
