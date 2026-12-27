# Assignments at the same time. They must commit to meet each other, so this test runs outside of the
# sandbox and cleans up after itself.
defmodule Helpdesk.RaceTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import Helpdesk.Fixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias Helpdesk.{Repo, Support}
  alias Helpdesk.Support.{AuditEntry, Representative, Ticket}

  test "one free place and eight assignments at once: one gets it" do
    Sandbox.unboxed_run(Repo, fn ->
      c = helpdesk()

      try do
        for i <- 1..9, do: ticket!(c.tenant, "Load #{i}", c.cy)
        free = for i <- 1..8, do: ticket!(c.tenant, "Free #{i}", nil)

        answers =
          free
          |> Task.async_stream(&assign(c, &1), max_concurrency: 8, timeout: 30_000)
          |> Enum.map(fn {:ok, answer} -> answer end)

        assert Enum.count(answers, &match?({:ok, %Ticket{}}, &1)) == 1
        assert Enum.count(answers, &(&1 == {:error, :representative_overloaded})) == 7
        assert Repo.aggregate(from(t in Ticket, where: t.representative_id == ^c.cy.id), :count, trusted: true) == 10
      after
        for schema <- [AuditEntry, Ticket, Representative] do
          Repo.delete_all(from(r in schema, where: r.tenant_id in ^[c.tenant, c.other_tenant]), trusted: true)
        end

        Repo.delete_all(Oban.Job)
      end
    end)
  end

  defp assign(c, ticket) do
    Sandbox.unboxed_run(Repo, fn ->
      Support.assign_ticket(c.admin, ticket, %{representative_id: c.cy.id, expected_version: 1})
    end)
  end
end
