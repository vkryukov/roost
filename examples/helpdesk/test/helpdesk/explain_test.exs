# Permissions: why can't this user close that ticket? Roost.explain answers as data.
defmodule Helpdesk.ExplainTest do
  use Helpdesk.DataCase, async: true

  @tickets [:t1, :t2, :t3, :t4, :t5, :t6, :t7]
  @scopes [:admin, :ann_scope, :bob_scope, :cy_scope]
  # Every write whose where: reads no arguments. escalate_ticket still needs a valid reason.
  @writes [
    close_ticket: %{},
    remove_ticket: %{},
    bump_ticket: %{},
    assign_ticket: %{},
    escalate_ticket: %{reason: "the customer called twice"}
  ]

  defp explain(scope, op, id, args \\ %{}) do
    {:ok, e} = Roost.explain(Support, scope, op, id, args)
    e
  end

  test "a write's allowed? is what can? answers, for every scope and ticket", c do
    for s <- @scopes, t <- @tickets, {op, args} <- @writes do
      scope = c[s]
      ticket = c[t]

      assert explain(scope, op, ticket.id, args).allowed? == Support.can?(scope, op, ticket),
             "#{s} #{op} #{t}"
    end
  end

  test "a read's allowed? is whether the read returns the ticket", c do
    for s <- @scopes, t <- @tickets do
      scope = c[s]
      ticket = c[t]
      listed? = ticket.id in ids(Support.list_tickets(scope))

      assert explain(scope, :get_ticket, ticket.id).allowed? == match?({:ok, _}, Support.get_ticket(scope, ticket.id))
      assert explain(scope, :list_tickets, ticket.id).allowed? == listed?, "#{s} list_tickets #{t}"
    end
  end

  test "Ann and Bob's ticket: it exists, she cannot read it, no permit matches", c do
    e = explain(c.ann_scope, :close_ticket, c.t3.id)

    assert %{exists?: true, readable?: false, allowed?: false} = e

    assert [
             %{source: "permit :all, actor.role == :admin", matched?: false},
             %{source: "permit [:close_ticket, :raise_priority], mine?", matched?: false}
           ] = e.permits
  end

  test "Ann's closed ticket: her permit matches, the precondition does not hold", c do
    e = explain(c.ann_scope, :close_ticket, c.t6.id)

    assert %{matched?: true} = Enum.find(e.permits, &(&1.source =~ "mine?"))
    assert e.precondition == %{source: "status in [:open]", held?: false}
    refute e.allowed?
  end

  test "a soft-deleted ticket: forbid :all fires, even for an admin", c do
    {:ok, _} = Support.remove_ticket(c.admin, c.t2)

    assert %{forbids: [%{source: "forbid :all, not is_nil(deleted_at)", matched?: true}], allowed?: false} =
             explain(c.admin, :close_ticket, c.t2.id)
  end

  test "a missing id and another tenant's ticket do not exist", c do
    for id <- [Ecto.UUID.generate(), c.t5.id] do
      e = explain(c.admin, :close_ticket, id)
      refute e.exists?
      refute Enum.any?(e.permits ++ e.forbids, & &1.matched?)
    end
  end

  test "an operation with ability: is explained by its ability's rules", c do
    e = explain(c.ann_scope, :escalate_ticket, c.t1.id, %{reason: "the customer called twice"})

    assert %{ability: :raise_priority, allowed?: true, gate: %{source: "true", result: true}} = e
    assert Enum.any?(e.permits, &(&1.source == "permit [:close_ticket, :raise_priority], mine?" and &1.matched?))
  end

  test "invalid arguments, an uncastable key and a create", c do
    assert {:error, %Ecto.Changeset{}} = Roost.explain(Support, c.ann_scope, :escalate_ticket, c.t1.id)
    assert {:ok, %{exists?: false}} = Roost.explain(Support, c.ann_scope, :close_ticket, "not a uuid")
    assert_raise ArgumentError, fn -> Roost.explain(Support, c.admin, :open_ticket, c.t1.id) end
  end

  test "explain is not an operation: not in the manifest, not on the domain" do
    refute Roost.Manifest.operation(Roost.manifest(Support), :explain)
    refute Enum.any?(Support.__info__(:functions), fn {name, _} -> name == :explain end)
  end
end
