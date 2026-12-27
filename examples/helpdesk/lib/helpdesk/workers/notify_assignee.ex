defmodule Helpdesk.Workers.NotifyAssignee do
  @moduledoc """
  Enqueued by assign_ticket in the same transaction as the write, so it rolls back with it.
  Delivery is at-least-once, so the work must be idempotent.
  """
  use Oban.Worker, queue: :default, max_attempts: 5

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"ticket_id" => ticket_id, "tenant_id" => tenant_id}}) do
    # Trusted code: a plain Repo read that says so, with the tenant written by hand.
    case Helpdesk.Repo.get_by(Helpdesk.Support.Ticket, [id: ticket_id, tenant_id: tenant_id], trusted: true) do
      nil -> {:cancel, :ticket_gone}
      ticket -> Logger.info("notify the assignee of ticket #{ticket.id}") && :ok
    end
  end
end
