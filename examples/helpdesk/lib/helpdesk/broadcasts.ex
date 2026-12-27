# Tell subscribers a ticket was closed.
# use Roost.Domain, repo: Helpdesk.Repo, notify: [Helpdesk.Broadcasts]
defmodule Helpdesk.Broadcasts do
  # A topic is not a scope: send no ids and no fields,
  # and let each subscriber re-read through its own scope.
  def handle_event(%Roost.Event{operation: :close_ticket, tenant: tenant}) do
    Phoenix.PubSub.broadcast(Helpdesk.PubSub, "tickets:#{tenant}", :tickets_changed)
  end

  # An escalation is a custom write; its event has the kind of an update.
  def handle_event(%Roost.Event{kind: :update, operation: :escalate_ticket, tenant: tenant}) do
    Phoenix.PubSub.broadcast(Helpdesk.PubSub, "tickets:#{tenant}", :tickets_changed)
  end

  def handle_event(_event), do: :ok
end
