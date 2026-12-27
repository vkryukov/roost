# The same list, as a pipeline. Ecto's names, no bindings, no expr(...).
defmodule Helpdesk.Support.Queries do
  require Roost.Query, as: Q
  alias Helpdesk.Support.Ticket

  # Support.list_representatives(scope, load: [:open_subjects, tickets: open_by_subject()])
  def open_by_subject, do: Ticket |> Q.where(status == :open) |> Q.order_by(:subject)

  # No scope yet, so this is a reusable value.
  # It becomes authorized when a domain runs it: Support.list_tickets(scope, urgent_and_late()).
  def urgent_and_late do
    Ticket
    |> Q.where(priority == :high and overdue?)
    |> Q.order_by(desc: :inserted_at)
    |> Q.load([:assignee_label, representative: [:open_tickets]])
    |> Q.limit(50)
  end
end
