# Reusable and more complex logic
defmodule Helpdesk.ReusableTest do
  use Helpdesk.DataCase, async: true

  describe "one step up in priority, as an expression any operation can use" do
    test "bump", c do
      assert {:ok, %{priority: :normal}} = Support.bump_ticket(c.ann_scope, c.t2)
      assert {:ok, %{priority: :high}} = Support.bump_ticket(c.ann_scope, c.t2)
      assert {:ok, %{priority: :urgent}} = Support.bump_ticket(c.ann_scope, c.t2)
      assert Support.bump_ticket(c.ann_scope, c.t2) == {:error, :not_allowed}
    end

    test "the same expression in a filter and a derived field" do
      assert Helpdesk.Support.Priority.one_step_up() |> Roost.Expr.format() =~ "priority == :low"
    end
  end

  describe "escalate: argument, guard, change, audit entry" do
    test "called like every other operation", c do
      assert {:ok, ticket} = Support.escalate_ticket(c.ann_scope, c.t1, %{reason: "Customer is blocked"})
      assert {ticket.priority, ticket.escalated_at} == {:urgent, c.now}
      assert ticket.assignee_label == "Ann [urgent]"
      assert [%AuditEntry{event: "escalated: Customer is blocked", ticket_id: id}] = Repo.all(AuditEntry, trusted: true)
      assert id == c.t1.id
    end

    test "the argument is cast and validated first", c do
      assert {:error, %Ecto.Changeset{errors: [reason: _]}} =
               Support.escalate_ticket(c.ann_scope, c.t1, %{reason: "now!"})

      assert Repo.all(AuditEntry, trusted: true) == []
    end

    test "the guard: an urgent ticket is not escalated, and nothing is audited", c do
      assert Support.escalate_ticket(c.admin, c.t4, %{reason: "Customer is blocked"}) == {:error, :not_allowed}
      assert Repo.all(AuditEntry, trusted: true) == []
    end

    test "can? and load: [can: ...] agree with the call, for each actor and ticket", c do
      assert Support.can?(c.admin, :escalate_ticket, c.t4) == false

      for scope <- [c.admin, c.ann_scope, c.bob_scope, c.cy_scope],
          ticket <- [c.t1, c.t2, c.t3, c.t4, c.t5, c.t6, c.t7] do
        # Run the call and roll it back, so every pair starts from the fixtures.
        {:error, {:tried, result}} =
          Support.transact(fn ->
            {:error, {:tried, Support.escalate_ticket(scope, ticket, %{reason: "Customer is blocked"})}}
          end)

        can? = Support.can?(scope, :escalate_ticket, ticket)
        assert can? == match?({:ok, %Ticket{}}, result), "#{scope.actor.role} on #{ticket.subject}: #{inspect(result)}"

        loaded = Support.list_tickets(scope, where: expr(id == ^ticket.id), load: [can: [:escalate_ticket]])
        assert Enum.map(loaded, & &1.can.escalate_ticket) in [[], [can?]]
      end
    end
  end

  describe "a value computed in Elixir" do
    test "is loaded like any derived field", c do
      [t1] = Support.list_tickets(c.admin, where: expr(id == ^c.t1.id), load: [:hours_to_breach])
      assert t1.hours_to_breach == -24
      assert [%{hours_to_breach: -24}] = Support.load(c.admin, [t1], [:hours_to_breach])
    end

    test "cannot be used in a filter or a sort, and Roost says so", c do
      assert_raise ArgumentError, ~r/computed in Elixir/, fn ->
        Support.list_tickets(c.admin, where: expr(hours_to_breach < 0))
      end

      assert_raise ArgumentError, ~r/computed in Elixir/, fn ->
        Support.list_tickets(c.admin, order_by: [asc: :hours_to_breach])
      end
    end
  end

  describe "a derived value that takes an argument" do
    test "in a filter and a load", c do
      assert [%Representative{name: "Ann", overloaded?: true}] =
               Support.list_representatives(c.admin,
                 where: expr(overloaded?(max_open: 3)),
                 load: [overloaded?: [max_open: 3]]
               )

      assert Support.list_representatives(c.admin, where: expr(overloaded?)) == []
    end
  end
end
