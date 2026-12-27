# Reading
defmodule Helpdesk.ReadingTest do
  use Helpdesk.DataCase, async: true
  alias Helpdesk.Reports

  test "declare the reads: a list and a fetch by id", c do
    assert length(Support.list_tickets(c.admin)) == 6
    assert {:ok, %Ticket{subject: "Printer on fire"}} = Support.get_ticket(c.admin, c.t1.id)
    assert Support.get_ticket(c.bob_scope, c.t1.id) == {:error, :not_found}
    assert Support.get_ticket(c.admin, Ecto.UUID.generate()) == {:error, :not_found}
    assert Support.get_ticket(c.admin, "not-a-uuid") == {:error, :not_found}
  end

  test "a child query restricts the collection independently of the parent's totals", c do
    assert Support.get_ticket(c.admin, c.t1.id, only: :id) == {:ok, c.t1.id}
    assert Support.get_ticket(c.bob_scope, c.t1.id, only: :id) == {:error, :not_found}
    open = Helpdesk.Support.Queries.open_by_subject()
    [ann | _] = Support.list_representatives(c.admin, order_by: [:name], load: [:open_subjects, tickets: open])
    assert ann.open_subjects == 3
    assert Enum.map(ann.tickets, & &1.subject) == ["Invoice is wrong", "Low and late", "Printer on fire"]
  end

  test "list with a filter, a sort and related data", c do
    assert {0, :ok} = Helpdesk.QueryCount.count(Repo, fn -> :ok end)

    assert {2, [ticket]} =
             Helpdesk.QueryCount.count(Repo, fn ->
               Support.list_tickets(c.admin,
                 where: expr(priority == :high and overdue?),
                 order_by: [desc: :inserted_at],
                 load: [:assignee_label, representative: [:open_tickets]],
                 limit: 50
               )
             end)

    assert ticket.id == c.t1.id
    assert ticket.assignee_label == "Ann [high]"
    assert ticket.representative.name == "Ann"
    assert ticket.representative.open_tickets == 3
  end

  test "sum a related field over the tickets the caller may read", c do
    hours = fn scope ->
      Support.list_representatives(scope, load: [:open_sla_hours], order_by: [asc: :name])
      |> Enum.map(&{&1.name, &1.open_sla_hours})
    end

    assert hours.(c.admin) == [{"Ann", 72}, {"Bob", 24}, {"Cy", 0}, {"Dee", 0}]
    # Bob reads only the tech team's tickets, so Ann's open hours are not his to add up.
    assert hours.(c.bob_scope) == [{"Ann", 0}, {"Bob", 24}, {"Cy", 0}, {"Dee", 0}]
  end

  test "a page uses the same open count for selection and display", c do
    page = fn scope ->
      Support.list_representatives(scope,
        where: expr(open_tickets > 0),
        order_by: [:name],
        load: [:open_tickets, :open_sla_hours],
        page: [limit: 20]
      )
    end

    assert {1, %{entries: rows}} = Helpdesk.QueryCount.count(Repo, fn -> page.(c.admin) end)
    assert Enum.map(rows, &{&1.name, &1.open_tickets, &1.open_sla_hours}) == [{"Ann", 3, 72}, {"Bob", 1, 24}]
    assert %{entries: [%{name: "Bob", open_tickets: 1, open_sla_hours: 24}]} = page.(c.bob_scope)
  end

  test "the same list, as a pipeline: a reusable value until a domain runs it", c do
    urgent_and_late = Helpdesk.Support.Queries.urgent_and_late()
    assert %Roost.Query{schema: Ticket, limit: 50} = urgent_and_late

    assert [%Ticket{assignee_label: "Ann [high]", representative: %{open_tickets: 3}}] =
             Support.list_tickets(c.admin, urgent_and_late)

    assert Support.list_tickets(c.bob_scope, urgent_and_late) == []
  end

  test "use derived fields from ordinary Ecto", c do
    assert Reports.overdue_labels(c.admin) == [{"Low and late", "Ann [low]"}, {"Printer on fire", "Ann [high]"}]
    assert Reports.busy_representatives(c.admin) == [{"Ann", 3}]
    assert Reports.busy_representatives(c.bob_scope) == []
  end

  test "a report starts with the same search, with the caller's permissions and form errors", c do
    assert {:ok, %{open: 3, closed: 1}} == Reports.matches_by_status(c.ann_scope, text: "o")
    assert {:ok, %{}} == Reports.matches_by_status(c.bob_scope, text: "o")
    assert {:error, %Ecto.Changeset{}} = Reports.matches_by_status(c.ann_scope, %{})
  end

  test "a grouped report the options cannot express", c do
    assert [%{team: "billing", tickets: 4} = billing, %{team: "tech", tickets: 1} = tech] = Reports.by_team(c.admin)
    assert Decimal.equal?(billing.average_sla_hours, 24)
    assert [^tech] = Reports.by_team(c.bob_scope)
    assert {:ok, [^billing, ^tech]} = Support.team_report(c.admin)
  end

  test "what you add in Ecto cannot widen the scoped query", c do
    import Ecto.Query
    widened = from(t in Roost.query(c.bob_scope, Ticket), or_where: true)
    assert ids(Repo.all(widened)) == [c.t3.id]
  end

  test "keyset pages", c do
    first = Support.list_tickets(c.admin, order_by: [asc: :subject], page: [limit: 4])

    assert Enum.map(first.entries, & &1.subject) == [
             "App crashes",
             "Invoice is wrong",
             "Low and late",
             "Old and closed"
           ]

    rest = Support.list_tickets(c.admin, order_by: [asc: :subject], page: [limit: 4, after: first.after])
    assert {Enum.map(rest.entries, & &1.subject), rest.more?} == {["Orphan", "Printer on fire"], false}
  end
end
