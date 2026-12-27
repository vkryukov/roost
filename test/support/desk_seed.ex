defmodule Roost.Test.DeskSeed do
  @moduledoc """
  Tenant 1: Ada (billing), Ben (tech), Ivy (billing, inactive). Tenant 2: Zoe (billing).
  Cases c1..c5: c1 Ada low, c2 Ada high, c3 Ben normal, c4 unassigned urgent, c5 tenant 2.
  """
  alias Roost.Test.Desk.{Agent, Case, Note, Tag}

  @now ~U[2026-12-17 12:00:00Z]
  def now, do: @now

  def seed(repo) do
    for s <- [Note, Case, Agent, Tag], do: repo.delete_all(s, trusted: true)

    [ada, ben, ivy, zoe] =
      for {t, name, team, active} <- [
            {1, "Ada", "billing", true},
            {1, "Ben", "tech", true},
            {1, "Ivy", "billing", false},
            {2, "Zoe", "billing", true}
          ],
          do: repo.insert!(%Agent{tenant_id: t, name: name, team: team, active?: active})

    at = DateTime.add(@now, -10, :hour)

    c = fn t, subject, agent, prio ->
      repo.insert!(%Case{
        tenant_id: t,
        subject: subject,
        agent_id: agent && agent.id,
        priority: prio,
        notes: "secret",
        inserted_at: at,
        updated_at: at
      })
    end

    %{
      ada: ada,
      ben: ben,
      ivy: ivy,
      zoe: zoe,
      c1: c.(1, "refund", ada, :low),
      c2: c.(1, "invoice", ada, :high),
      c3: c.(1, "crash", ben, :normal),
      c4: c.(1, "orphan", nil, :urgent),
      c5: c.(2, "elsewhere", zoe, :low),
      admin: scope(%{id: 0, role: :admin}),
      agent: scope(%{id: ada.id, role: :agent, team: "billing"}),
      ben_scope: scope(%{id: ben.id, role: :agent, team: "tech"}),
      viewer: scope(%{id: 0, role: :viewer})
    }
  end

  def scope(user, org \\ 1), do: %Roost.Test.Desk.Scope{user: Map.put_new(user, :team, nil), org: org, now: @now}
end
