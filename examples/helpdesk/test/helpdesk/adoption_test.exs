defmodule Helpdesk.AdoptionTest do
  use Helpdesk.DataCase, async: true

  test "the ticket card keeps both the row rule and the notes mask", c do
    assert {:ok, %{overdue?: true, internal_notes: nil, assignee_label: "Ann [high]"}} =
             Support.ticket_card(c.ann_scope, c.t1.id)

    assert {:ok, %{internal_notes: "vip customer"}} = Support.ticket_card(c.admin, c.t1.id)
    assert {:error, :not_found} = Support.ticket_card(c.bob_scope, c.t1.id)
    assert {:error, :not_found} = Support.ticket_card(c.admin, c.t5.id)
  end

  test "a key that does not cast is a miss", c do
    assert {:error, :not_found} = Support.ticket_card(c.admin, "not-a-uuid")
    assert {:error, :not_found} = Support.ticket_card(c.admin, nil)
    assert {:error, :not_found} = Support.get_ticket(c.admin, "not-a-uuid")
  end

  test "opening returns the same card as a later read", c do
    assert {:ok, %{overdue?: false} = card} = Support.open_ticket(c.admin, %{subject: "Cannot print"})
    assert {:ok, ^card} = Support.ticket_card(c.admin, card.id)
    assert card.assignee_label == "Unassigned [normal]"
  end

  test "invalid input and a refused create leave the ticket count unchanged", c do
    before = Repo.aggregate(Ticket, :count, trusted: true)
    assert {:error, %Ecto.Changeset{}} = Support.open_ticket(c.admin, %{subject: "x"})
    assert {:error, :not_allowed} = Support.open_ticket(c.ann_scope, %{subject: "Cannot print"})
    assert Repo.aggregate(Ticket, :count, trusted: true) == before
  end

  test "tools can read what the card loads" do
    assert %{kind: :read, by: :id, schema: Ticket, load: [:overdue?, :assignee_label]} =
             Roost.Manifest.operation(Roost.manifest(Support), :ticket_card)

    assert %{kind: :create, load: [:overdue?, :assignee_label]} = Roost.Manifest.operation!(Support, :open_ticket)
  end
end
