# Serve operations over an API. Outside the resource: changing what an API serves does
# not touch Ticket. Outputs, filters and sorts are allowlists; nothing is served by default.
defmodule HelpdeskWeb.Api do
  use Roost.JsonApi, domain: Helpdesk.Support, scope: fn conn -> conn.assigns.current_scope end

  index :list_tickets,
    fields: [:id, :subject, :status, :priority, :overdue?],
    filter: [:status, :priority, :overdue?],
    sort: [:priority, :subject],
    max_page_size: 100

  index :search_tickets, route: "/search", fields: [:id, :subject, :status], filter: [:status]
  patch :close_ticket, route: "/:id/close", fields: [:id, :status, :closed_at]
  post :open_ticket, fields: [:id, :subject, :status, :priority, :assignee_label]
  route :get, "/reports/teams", :team_report
  get :get_ticket, fields: [:id, :subject, :status, :internal_notes, :hours_to_breach]
end
