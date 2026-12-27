# The same operations as tools for agents. An agent calls them as the person it works for.
defmodule HelpdeskWeb.Tools do
  use Roost.Mcp, domain: Helpdesk.Support, scope: fn conn -> conn.assigns.current_scope end, name: "Helpdesk"

  tool :list_tickets,
    fields: [:id, :subject, :status, :priority, :overdue?],
    filter: [:status, :priority],
    sort: [:subject]

  tool :search_tickets, fields: [:id, :subject, :status], filter: [:status]
  tool :team_report, read_only: true, open_world: false
  tool :open_ticket, fields: [:id, :subject, :status]
  tool :close_ticket, fields: [:id, :status, :closed_at], idempotent: true
  tool :escalate_ticket, fields: [:id, :priority, :assignee_label], open_world: false
end
