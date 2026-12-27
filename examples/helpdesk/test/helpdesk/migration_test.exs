# 6. Migrating incrementally: the call sites after the port.
defmodule Helpdesk.MigrationTest do
  use Helpdesk.DataCase, async: true

  test "list, fetch, create, update: the scope is the first argument", c do
    assert [_ | _] = Support.list_tickets(c.admin)

    assert [_] =
             Support.list_tickets(c.admin,
               where: expr(status == :open and priority == :high),
               order_by: [desc: :inserted_at],
               load: [:assignee_label, representative: [:open_tickets]]
             )

    {:ok, ticket} = Support.get_ticket(c.admin, c.t1.id)
    {:ok, _} = Support.open_ticket(c.admin, %{subject: "Printer on fire"})
    {:ok, _} = Support.close_ticket(c.admin, ticket)
  end

  test "load more onto records you already have", c do
    tickets = Support.list_tickets(c.admin, where: expr(priority == :high))
    assert [%{assignee_label: "Ann [high]"}] = Support.load(c.admin, tickets, [:assignee_label])
  end

  test "reading the result: fields, derived values and relationships", c do
    {:ok, ticket} = Support.get_ticket(c.admin, c.t1.id, load: [:assignee_label, :representative])

    assert {ticket.subject, ticket.assignee_label, ticket.representative.name} ==
             {"Printer on fire", "Ann [high]", "Ann"}
  end

  test "handling an invalid create: errors are a changeset", c do
    result =
      case Support.open_ticket(c.admin, %{subject: "x"}) do
        {:ok, ticket} -> ticket
        {:error, %Ecto.Changeset{errors: errors}} -> errors
      end

    assert [subject: {_, [count: 3, validation: :length, kind: :min, type: :string]}] = result
  end

  test "a plain Repo call still does exactly what Ecto does, once it says it is trusted", c do
    assert Repo.aggregate(Ticket, :count, trusted: true) >= 7
    assert Repo.get!(Ticket, c.t5.id, trusted: true).subject == "Elsewhere"
    assert_raise ArgumentError, ~r/strict mode/, fn -> Repo.get!(Ticket, c.t5.id) end
  end
end
