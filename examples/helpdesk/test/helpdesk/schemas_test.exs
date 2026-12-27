# Schemas
defmodule Helpdesk.SchemasTest do
  use Helpdesk.DataCase, async: true

  test "a tenant-scoped table with UUID v7 keys, from the application-wide default", c do
    assert Ticket.__schema__(:type, :id) == Ecto.UUID
    assert Ticket.__schema__(:type, :tenant_id) == Ecto.UUID
    assert Ticket.__schema__(:type, :representative_id) == Ecto.UUID
    assert Ticket.__schema__(:type, :inserted_at) == :utc_datetime
    assert String.at(c.t1.id, 14) == "7"
  end

  test "it is still an ordinary Ecto schema", c do
    assert %Ticket{subject: "Printer on fire"} = Repo.get!(Ticket, c.t1.id, trusted: true)
  end

  test "a required field with a length limit is validated by every operation that accepts it", c do
    assert {:error, %Ecto.Changeset{} = cs} = Support.open_ticket(c.admin, %{subject: "x"})
    assert {"should be at least %{count} character(s)", _} = cs.errors[:subject]
    assert {:error, %Ecto.Changeset{errors: [subject: {"can't be blank", _}]}} = Support.open_ticket(c.admin, %{})
  end

  test "an enum with a default", c do
    assert {:ok, %Ticket{status: :open, priority: :normal}} = Support.open_ticket(c.admin, %{subject: "Defaults"})
  end

  test "count related rows, with a filter", c do
    reps = Support.list_representatives(c.admin, load: [:open_tickets, :percent_open], order_by: [asc: :name])
    assert Enum.map(reps, & &1.percent_open) == [75.0, 100.0, 0.0, 0.0]
    assert Enum.map(reps, &{&1.name, &1.open_tickets}) == [{"Ann", 3}, {"Bob", 1}, {"Cy", 0}, {"Dee", 0}]
  end

  test "an aggregate counts only the rows the actor may read", c do
    reps = Support.list_representatives(c.ann_scope, load: [:open_tickets], order_by: [asc: :name])
    assert Enum.map(reps, &{&1.name, &1.open_tickets}) == [{"Ann", 3}, {"Bob", 0}, {"Cy", 0}, {"Dee", 0}]
  end

  test "a value computed from the row, and one through a relationship", c do
    rows = Support.list_tickets(c.admin, load: [:overdue?, :assignee_label], order_by: [asc: :subject])

    assert Enum.map(rows, &{&1.subject, &1.overdue?, &1.assignee_label}) == [
             {"App crashes", false, "Bob [normal]"},
             {"Invoice is wrong", false, "Ann [low]"},
             {"Low and late", true, "Ann [low]"},
             {"Old and closed", false, "Ann [low]"},
             {"Orphan", false, "Unassigned [urgent]"},
             {"Printer on fire", true, "Ann [high]"}
           ]
  end

  test "a derived field that was not loaded says so", c do
    {:ok, ticket} = Support.get_ticket(c.admin, c.t1.id)
    assert %Roost.NotLoaded{field: :assignee_label} = ticket.assignee_label

    assert ticket.representative == %Ecto.Association.NotLoaded{
             __field__: :representative,
             __owner__: Ticket,
             __cardinality__: :one
           }
  end
end
