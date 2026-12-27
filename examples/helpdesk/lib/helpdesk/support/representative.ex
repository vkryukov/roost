defmodule Helpdesk.Support.Representative do
  use Roost.Schema, tenant: :tenant_id

  schema "representatives" do
    field :name, :string, required: true
    field :team, :string
    field :active?, :boolean, default: true, source: :active
    has_many :tickets, Helpdesk.Support.Ticket
    timestamps()

    # Count related rows, with a filter
    derive :open_tickets, :integer, count(tickets, status == :open)

    derive :open_subjects, :integer, count_distinct(tickets.subject, status == :open)

    # This ratio can order a page. With no tickets the quotient is nil.
    derive :percent_open, :float, coalesce(open_tickets / count(tickets) * 100, 0)

    # Sum a related field, with a filter: also min, max and avg
    derive :open_sla_hours, :integer, sum(tickets.sla_hours, status == :open)

    # A derived value that takes an argument
    derive :overloaded?, :boolean, open_tickets >= arg.max_open, args: [max_open: [type: :integer, default: 10]]
  end

  permit :read, true
  permit :hold_representative, actor.role == :admin
end
