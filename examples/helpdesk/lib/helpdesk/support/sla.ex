defmodule Helpdesk.Support.Sla do
  @moduledoc "The Elixir side of the derived field hours_to_breach."

  def hours_to_breach(ticket, scope),
    do: ticket.sla_hours - DateTime.diff(scope.now, ticket.inserted_at, :hour)
end
