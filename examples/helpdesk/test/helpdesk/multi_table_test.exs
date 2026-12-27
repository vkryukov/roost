# A multi-table operation: hold the representative, count their load, assign under a
# version check, write an audit row, enqueue a job. All or nothing.
defmodule Helpdesk.MultiTableTest do
  use Helpdesk.DataCase, async: true

  @oban Application.compile_env!(:helpdesk, Oban)
  use Oban.Testing, repo: Helpdesk.Repo, engine: @oban[:engine], notifier: @oban[:notifier]

  alias Helpdesk.Workers.NotifyAssignee

  defp assign(c, ticket, rep, version \\ 1),
    do: Support.assign_ticket(c.admin, ticket, %{representative_id: rep.id, expected_version: version})

  test "assign, audit and enqueue in one transaction", c do
    assert {:ok, %Ticket{representative_id: rep_id, version: 2}} = assign(c, c.t4, c.bob)
    assert rep_id == c.bob.id
    assert [%AuditEntry{event: "assigned", tenant_id: tenant}] = Repo.all(AuditEntry, trusted: true)
    assert tenant == c.tenant
    assert_enqueued(worker: NotifyAssignee, args: %{ticket_id: c.t4.id, tenant_id: c.tenant})
  end

  test "a stale version writes nothing: no audit row, no job", c do
    assert assign(c, c.t4, c.bob, 7) == {:error, :not_allowed}
    assert Repo.all(AuditEntry, trusted: true) == []
    refute_enqueued(worker: NotifyAssignee)
  end

  test "an assigned ticket cannot be assigned again", c do
    assert {:ok, _} = assign(c, c.t4, c.bob)
    assert assign(c, c.t4, c.cy, 2) == {:error, :not_allowed}
  end

  test "the representative must be active and in the tenant", c do
    assert assign(c, c.t4, c.dee) == {:error, :not_allowed}
    assert assign(c, c.t4, c.zed) == {:error, :not_found}
  end

  test "a representative with ten open tickets gets no more", c do
    for i <- 1..10, do: ticket!(c.tenant, "Load #{i}", c.cy)
    assert assign(c, c.t4, c.cy) == {:error, :representative_overloaded}
    assert Repo.get!(Ticket, c.t4.id, trusted: true).representative_id == nil
  end

  test "an update takes a single ticket unless it declares target:", c do
    assert_raise ArgumentError, ~r/target: :one/, fn ->
      Support.assign_ticket(c.admin, [c.t4], %{representative_id: c.bob.id, expected_version: 1})
    end
  end

  test "invalid arguments are a changeset", c do
    assert {:error, %Ecto.Changeset{errors: errors}} =
             Support.assign_ticket(c.admin, c.t4, %{representative_id: "nope", expected_version: 1})

    assert Keyword.has_key?(errors, :representative_id)
  end

  test "the job rolls back with the data when the outer transaction does", c do
    assert {:error, :changed_my_mind} =
             Support.transact(fn ->
               {:ok, _} = assign(c, c.t4, c.bob)
               {:error, :changed_my_mind}
             end)

    refute_enqueued(worker: NotifyAssignee)
    assert Repo.get!(Ticket, c.t4.id, trusted: true).representative_id == nil
  end

  test "the worker is idempotent trusted code", c do
    assert :ok = perform_job(NotifyAssignee, %{ticket_id: c.t4.id, tenant_id: c.tenant})
    assert {:cancel, :ticket_gone} = perform_job(NotifyAssignee, %{ticket_id: c.t4.id, tenant_id: c.other_tenant})
  end
end
