# Writing
defmodule Helpdesk.WritingTest do
  use Helpdesk.DataCase, async: true

  test "create, and handle invalid input", c do
    assert {:ok, ticket} = Support.open_ticket(c.admin, %{subject: "Printer on fire"})
    assert ticket.tenant_id == c.tenant
    assert {:error, %Ecto.Changeset{}} = Support.open_ticket(c.admin, %{subject: "x"})
  end

  test "the tenant is stamped from the scope and cannot be accepted", c do
    {:ok, ticket} = Support.open_ticket(c.admin, %{"subject" => "Sneaky", "tenant_id" => c.other_tenant})
    assert ticket.tenant_id == c.tenant
  end

  test "an import can tell a retry from a new ticket", c do
    id = Ecto.UUID.generate()
    params = %{"source_id" => id, "subject" => "A broken hinge"}
    assert {:ok, {:written, %Ticket{id: ^id} = ticket}} = Support.import_ticket(c.admin, params)
    assert {:ok, {:kept, ^ticket}} = Support.import_ticket(c.admin, %{params | "subject" => "Never overwrite"})
    assert {:error, :not_allowed} = Support.import_ticket(c.ann_scope, params)
    assert {:error, %Ecto.Changeset{}} = Support.import_ticket(c.admin, Map.delete(params, "source_id"))
  end

  test "close one ticket: one guarded statement", c do
    assert {:ok, %Ticket{status: :closed, version: 2, closed_at: closed_at}} = Support.close_ticket(c.ann_scope, c.t1)
    assert closed_at == c.now
  end

  test "the statement holds the tenant, the rule, the precondition and the target", c do
    op = Support.__roost__(:operation, :close_ticket)
    query = Roost.update_query(c.ann_scope, Ticket, :close_ticket, c.t1.id, where: op.where, set: op.set)
    {sql, _params} = Ecto.Adapters.SQL.to_sql(:update_all, Repo, query)
    # PostgreSQL writes a parameter as $1, SQLite as ? or CAST(? AS TEXT).
    sql = String.replace(sql, ~r/\$\d+|CAST\(\? AS \w+\)/, "?")

    assert sql =~ ~s(UPDATE "tickets" AS t0 SET)
    assert sql =~ ~s(t0."tenant_id" = ?)
    assert sql =~ ~s(t0."representative_id" = ?)
    assert sql =~ ~s(t0."status" = ?)
    assert sql =~ ~s(t0."deleted_at" IS NULL)
    assert sql =~ ~s(t0."id" = ?)
    assert sql =~ ~r/RETURNING (t0\.)?"id"/
  end

  test "close a list of ids, all or nothing", c do
    assert Support.close_ticket(c.ann_scope, [c.t1, c.t3]) == {:error, :not_found}
    assert Repo.get!(Ticket, c.t1.id, trusted: true).status == :open
    assert {:ok, [%{status: :closed}, %{status: :closed}]} = Support.close_ticket(c.ann_scope, [c.t1.id, c.t2.id])
  end

  test "close everything that matches a filter", c do
    assert Support.close_ticket(c.admin, where: expr(priority == :low and overdue?)) == {:ok, 1}
    assert Repo.get!(Ticket, c.t7.id, trusted: true).status == :closed
  end

  test "a filter cannot reach rows the actor cannot read", c do
    assert Support.close_ticket(c.bob_scope, where: expr(priority == :low)) == {:ok, 0}
  end

  test "the same state change as a transition, whose legal moves are data" do
    moves = Roost.Manifest.operation(Roost.manifest(Support), :close_ticket).transition
    assert moves == %{field: :status, from: [:open], to: :closed}
  end

  describe "errors say only what the actor could have read" do
    test "readable but not writable now: :not_allowed", c do
      {:ok, _} = Support.close_ticket(c.ann_scope, c.t1)
      assert Support.close_ticket(c.ann_scope, c.t1) == {:error, :not_allowed}
    end

    test "not readable: :not_found", c do
      assert Support.close_ticket(c.bob_scope, c.t1) == {:error, :not_found}
    end

    test "a list miss is always :not_found", c do
      {:ok, _} = Support.close_ticket(c.ann_scope, c.t1)
      assert Support.close_ticket(c.ann_scope, [c.t1, c.t2]) == {:error, :not_found}
    end
  end
end
