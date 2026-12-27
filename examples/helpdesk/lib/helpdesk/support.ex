# The domain. A domain is your Repo with a scope.
defmodule Helpdesk.Support do
  use Roost.Domain, repo: Helpdesk.Repo, notify: [Helpdesk.Broadcasts]

  # Only from/2: Ecto.Query's update/3 would clash with the domain's update.
  import Ecto.Query, only: [from: 2]

  alias Helpdesk.Repo
  alias Helpdesk.Support.{AuditEntry, Priority, Representative, Ticket}
  alias Helpdesk.Workers.NotifyAssignee

  # Reading
  read :list_tickets, Ticket, description: "Lists the tickets you may see."
  read :get_ticket, Ticket, by: :id

  read :search_tickets, Ticket,
    args: [text: [type: :string, required: true, max_length: 80, description: "Part of the subject."]],
    where: contains(lower(subject), lower(arg.text)),
    order_by: [:subject],
    description: "Finds tickets by subject."

  read :list_representatives, Representative

  # Opening or escalating a ticket returns the same card as fetching it by id.
  @card [:overdue?, :assignee_label]
  read :ticket_card, Ticket, by: :id, load: @card

  # Writing
  create :open_ticket, Ticket, accept: [:subject, :priority], load: @card, description: "Opens a ticket."

  # Retrying the import leaves the first ticket alone, including any edits since.
  create :import_ticket, Ticket,
    accept: [:subject, :priority],
    args: [source_id: [type: :uuid, required: true]],
    set: [id: arg.source_id],
    conflict: [:id],
    returns: :outcome

  # One ticket, a list of tickets or a filter: target: :any. Without it, one ticket.
  transition :close_ticket, Ticket, :status,
    from: :open,
    to: :closed,
    set: [closed_at: now(), version: version + 1],
    target: :any,
    description: "Closes an open ticket."

  delete :remove_ticket, Ticket, set: [deleted_at: now()]

  # Reusable and more complex logic
  update :bump_ticket, Ticket,
    ability: :raise_priority,
    where: priority != :urgent,
    set: [priority: Priority.one_step_up()]

  # A custom write on Ticket. `tickets` is the target: the tenant, the :raise_priority rule
  # and the declared where: apply to every write through it. `args.reason` is already cast.
  defoperation escalate_ticket(scope, tickets, args),
    on: Ticket,
    ability: :raise_priority,
    allow: true,
    description: "Raises a ticket's priority one step and records why.",
    where: priority != :urgent,
    args: [reason: [type: :string, required: true, min_length: 10]],
    returns: Ticket,
    load: @card do
    with {:ok, ticket} <-
           Roost.update(tickets, set: [priority: Priority.one_step_up(), escalated_at: expr(now())]),
         {:ok, _entry} <-
           Repo.insert(%AuditEntry{
             tenant_id: ticket.tenant_id,
             ticket_id: ticket.id,
             actor_id: scope.actor.id,
             event: "escalated: " <> args.reason
           }) do
      {:ok, ticket}
    end
  end

  # A multi-table operation. Writing to the representative first makes a second assignment to them
  # wait until this one commits: PostgreSQL locks the row, SQLite has one writer at a time.
  update :hold_representative, Representative, where: active?, set: [updated_at: now()]

  defoperation assign_ticket(scope, tickets, args),
    on: Ticket,
    allow: true,
    args: [representative_id: :uuid, expected_version: :integer] do
    with {:ok, rep} <- hold_representative(scope, args.representative_id),
         :ok <- below_capacity(rep),
         {:ok, ticket} <-
           Roost.update(tickets,
             where: expr(status == :open and is_nil(representative_id) and version == ^args.expected_version),
             set: [representative_id: rep.id, version: expr(version + 1)]
           ),
         {:ok, _} <-
           Repo.insert(%AuditEntry{
             tenant_id: ticket.tenant_id,
             ticket_id: ticket.id,
             actor_id: scope.actor.id,
             event: "assigned"
           }),
         {:ok, _} <- Oban.insert(NotifyAssignee.new(%{ticket_id: ticket.id, tenant_id: ticket.tenant_id})) do
      {:ok, ticket}
    end
  end

  # The report is one SELECT. Its result type supplies the API document and the tool.
  @team [
    team: [type: :string, null: true],
    tickets: :integer,
    average_sla_hours: [type: :decimal, null: true]
  ]
  defoperation team_report(scope, _args),
    allow: true,
    transaction: false,
    description: "Counts visible tickets and averages their service targets by team.",
    returns: {:array, {:map, @team}} do
    {:ok, Helpdesk.Reports.by_team(scope)}
  end

  # Trusted: every live open ticket of this rep, seen or not.
  defp below_capacity(rep) do
    open =
      from t in Ticket,
        where: t.tenant_id == ^rep.tenant_id and t.representative_id == ^rep.id,
        where: t.status == :open and is_nil(t.deleted_at)

    if Repo.aggregate(open, :count, trusted: true) < 10, do: :ok, else: {:error, :representative_overloaded}
  end
end
