# Ordinary Ecto composed around scoped, sealed queries.
defmodule Helpdesk.Reports do
  import Ecto.Query
  alias Helpdesk.{Repo, Support}
  alias Helpdesk.Support.{Representative, Ticket}

  @doc "Use derived fields from ordinary Ecto: they are columns of the scoped query."
  def overdue_labels(scope) do
    from(t in Roost.query(scope, Ticket, load: [:overdue?, :assignee_label]),
      where: t.overdue? and t.sla_hours > 1,
      order_by: [desc: t.assignee_label],
      select: {t.subject, t.assignee_label}
    )
    |> Repo.all()
  end

  @doc "So are authorized aggregates."
  def busy_representatives(scope) do
    from(r in Roost.query(scope, Representative, load: [:open_tickets]),
      where: r.open_tickets >= 2,
      select: {r.name, r.open_tickets}
    )
    |> Repo.all()
  end

  @doc "Group the same search that the form, API and tool call."
  def matches_by_status(scope, params) do
    with {:ok, query} <- Support.search_tickets(scope, params, only: :query) do
      totals = from(t in query, group_by: t.status, select: {t.status, count(t.id)})
      {:ok, Map.new(Repo.all(totals))}
    end
  end

  @doc "One row per team, computed entirely by Ecto from two scoped reads."
  def by_team(scope) do
    from(t in Roost.query(scope, Ticket),
      join: r in subquery(Roost.query(scope, Representative)),
      on: r.id == t.representative_id,
      group_by: r.team,
      order_by: r.team,
      select: %{team: r.team, tickets: count(t.id), average_sla_hours: type(avg(t.sla_hours), :decimal)}
    )
    |> Repo.all()
  end
end
