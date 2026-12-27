# Rules, and the cases of the tutorial's reference.
defmodule Helpdesk.RulesTest do
  use Helpdesk.DataCase, async: true

  describe "who reads what" do
    test "admins read their whole tenant", c do
      assert ids(Support.list_tickets(c.admin)) == ids([c.t1, c.t2, c.t3, c.t4, c.t6, c.t7])
    end

    test "reps read their team's tickets", c do
      assert ids(Support.list_tickets(c.ann_scope)) == ids([c.t1, c.t2, c.t6, c.t7])
      assert ids(Support.list_tickets(c.bob_scope)) == ids([c.t3])
    end

    test "reps close tickets assigned to them, and nobody else's", c do
      assert {:ok, %Ticket{status: :closed}} = Support.close_ticket(c.ann_scope, c.t1)
      assert Support.close_ticket(c.bob_scope, c.t2) == {:error, :not_found}
      assert Support.close_ticket(c.ann_scope, c.t3) == {:error, :not_found}
    end

    test "a rep may not open a ticket: the rule is checked against the new row", c do
      assert Support.open_ticket(c.ann_scope, %{subject: "Let me in"}) == {:error, :not_allowed}
    end
  end

  describe "hide" do
    test "a hidden field reads as nil, and filtering on it matches nothing", c do
      {:ok, mine} = Support.get_ticket(c.ann_scope, c.t1.id)
      assert mine.internal_notes == nil
      assert Support.list_tickets(c.ann_scope, where: expr(internal_notes == "vip customer")) == []
    end

    test "admins see it and filter on it", c do
      assert [%{internal_notes: "vip customer"}] =
               Support.list_tickets(c.admin, where: expr(internal_notes == "vip customer"))
    end
  end

  describe "soft delete" do
    test "a rule and an operation", c do
      id = c.t2.id
      # The marker identifies the removed ticket without returning its data.
      assert {:ok, %Roost.NotVisible{id: ^id} = result} = Support.remove_ticket(c.admin, c.t2)
      assert Map.from_struct(result) == %{id: id}
      refute id in ids(Support.list_tickets(c.admin))
      assert Support.get_ticket(c.admin, id) == {:error, :not_found}
      assert Repo.get!(Ticket, id, trusted: true).deleted_at == c.now
      assert Support.close_ticket(c.admin, c.t2) == {:error, :not_found}
    end
  end

  describe "mix roost.rules" do
    test "prints the rules against abilities" do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
      Mix.Tasks.Roost.Rules.run(["Helpdesk.Support.Ticket"])
      assert_received {:mix_shell, :info, [printed]}

      assert printed == """
             Helpdesk.Support.Ticket
             read              actor.role == :admin or representative.team == actor.team
             close_ticket      actor.role == :admin or mine?
             raise_priority    actor.role == :admin or mine?
             all               actor.role == :admin
             forbid :all       not is_nil(deleted_at)
             hide              internal_notes unless actor.role == :admin
             predicate         mine? = representative_id == actor.id
             predicate         overdue? = status == :open and inserted_at < ago(sla_hours, :hour)\
             """
    end

    test "lists the domain's operations with their preconditions" do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
      Mix.Tasks.Roost.Rules.run(["Helpdesk.Support"])
      assert_received {:mix_shell, :info, [printed]}

      assert printed == """
             Helpdesk.Support.list_tickets  read Helpdesk.Support.Ticket
             Helpdesk.Support.get_ticket  read Helpdesk.Support.Ticket  by :id
             Helpdesk.Support.search_tickets  read Helpdesk.Support.Ticket  where contains(lower(subject), lower(arg.text))
             Helpdesk.Support.list_representatives  read Helpdesk.Support.Representative
             Helpdesk.Support.ticket_card  read Helpdesk.Support.Ticket  by :id  load [:overdue?, :assignee_label]
             Helpdesk.Support.open_ticket  create Helpdesk.Support.Ticket  ability :open_ticket  load [:overdue?, :assignee_label]  accept: [:subject, :priority]
             Helpdesk.Support.import_ticket  create Helpdesk.Support.Ticket  ability :import_ticket  accept: [:subject, :priority]  set: [id: arg.source_id]  conflict: [:id]  returns: :outcome
             Helpdesk.Support.close_ticket  update Helpdesk.Support.Ticket  ability :close_ticket  target :any  where status in [:open]  transition %{field: :status, to: :closed, from: [:open]}  set: [status: :closed, closed_at: now(), version: version + 1]
             Helpdesk.Support.remove_ticket  delete Helpdesk.Support.Ticket  ability :remove_ticket  target :one  set: [deleted_at: now()]
             Helpdesk.Support.bump_ticket  update Helpdesk.Support.Ticket  ability :raise_priority  target :one  where priority != :urgent  set: [priority: if(priority == :low, do: :normal, else: if(priority == :normal, do: :high, else: :urgent))]
             Helpdesk.Support.escalate_ticket  update Helpdesk.Support.Ticket  ability :raise_priority  allow true  where priority != :urgent  check callback
             Helpdesk.Support.hold_representative  update Helpdesk.Support.Representative  ability :hold_representative  target :one  where active?  set: [updated_at: now()]
             Helpdesk.Support.assign_ticket  update Helpdesk.Support.Ticket  ability :assign_ticket  allow true  check callback
             Helpdesk.Support.team_report  allow true  returns {:array, {:map, [team: [type: :string, null: true], tickets: :integer, average_sla_hours: [type: :decimal, null: true]]}}  transaction: false\
             """
    end
  end

  describe "ability names" do
    test "every ability a rule names is an operation's, and every write is permitted" do
      assert Roost.Rules.check([Helpdesk.Support]) == []
    end
  end

  describe "truth cases" do
    test "1. the tenant holds for an admin", c do
      assert Support.get_ticket(c.admin, c.t5.id) == {:error, :not_found}
      assert Support.close_ticket(c.admin, c.t5) == {:error, :not_found}
    end

    test "2. a required scope fact that is nil raises instead of guessing", c do
      assert_raise ArgumentError, ~r/required fact tenant/, fn -> Support.list_tickets(%{c.admin | tenant: nil}) end

      assert_raise ArgumentError, ~r/required fact actor.role/, fn ->
        Support.list_tickets(Scope.new(%{id: c.ann.id, role: nil}, c.tenant))
      end
    end

    test "3. nil never equals nil: a rep with no team reads no unassigned ticket", c do
      assert Support.list_tickets(c.cy_scope) == []
    end

    test "5. != needs both sides, not == includes missing data", c do
      found = Support.list_tickets(c.admin, where: expr(representative.team != "billing"))
      assert ids(found) == [c.t3.id]
      found = Support.list_tickets(c.admin, where: expr(not (representative.team == "billing")))
      assert ids(found) == ids([c.t3, c.t4])
    end

    test "7. a rule's join never crosses tenants", c do
      smuggled = ticket!(c.tenant, "Smuggled", c.zed)
      refute smuggled.id in ids(Support.list_tickets(c.ann_scope))
    end

    test "8. a rule that reads a fact the actor lacks raises", c do
      assert_raise ArgumentError, ~r/missing/, fn ->
        Support.list_tickets(%{c.ann_scope | actor: %{id: c.ann.id, role: :rep}})
      end
    end
  end
end
