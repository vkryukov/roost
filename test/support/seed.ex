defmodule Roost.Test.Seed do
  @moduledoc """
  One small Helpdesk, rebuilt before every test.

  Tenant 1: Ann (billing), Bob (tech), Cy (no team). Tenant 2: Zed (billing).
  Tickets t1..t6; t1 is overdue, t4 has no representative, t5 is in tenant 2, t6 is closed.
  """
  alias Roost.Test.Helpdesk.{Rep, Ticket}

  @now ~U[2026-12-17 12:00:00Z]

  def now, do: @now

  def seed(repo) do
    repo.delete_all(Ticket, trusted: true)
    repo.delete_all(Rep, trusted: true)
    old = DateTime.add(@now, -48, :hour)

    [ann, bob, cy, zed] =
      for {tenant, name, team} <- [{1, "Ann", "billing"}, {1, "Bob", "tech"}, {1, "Cy", nil}, {2, "Zed", "billing"}],
          do: repo.insert!(%Rep{tenant_id: tenant, name: name, team: team})

    %{
      ann: ann,
      bob: bob,
      cy: cy,
      zed: zed,
      t1: ticket(repo, 1, "refund", ann, inserted_at: old),
      t2: ticket(repo, 1, "invoice", ann),
      t3: ticket(repo, 1, "crash", bob),
      t4: ticket(repo, 1, "orphan", nil),
      t5: ticket(repo, 2, "other tenant", zed, inserted_at: old),
      t6: ticket(repo, 1, "done", ann, status: :closed),
      admin: scope(%{id: 0, role: :admin}, 1),
      rep: scope(%{id: ann.id, role: :rep, team: "billing"}, 1),
      # Bob's id with the billing team: may close Bob's tickets, cannot read them.
      writer: scope(%{id: bob.id, role: :rep, team: "billing"}, 1)
    }
  end

  def ticket(repo, tenant, subject, rep, attrs \\ []) do
    base = %Ticket{
      tenant_id: tenant,
      subject: subject,
      rep_id: rep && rep.id,
      inserted_at: @now,
      internal_notes: "secret"
    }

    repo.insert!(struct(base, attrs))
  end

  def scope(actor, tenant),
    do: %{actor: Map.merge(%{suspended: false, team: nil, expires_at: nil}, actor), tenant: tenant, now: @now}

  def ids(rows), do: rows |> Enum.map(& &1.id) |> Enum.sort()
end
