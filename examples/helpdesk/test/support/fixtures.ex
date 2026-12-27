defmodule Helpdesk.Fixtures do
  @moduledoc """
  One Helpdesk per test, written with the trusted Repo.

  Tenant: Ann (billing), Bob (tech), Cy (no team), Dee (billing, inactive).
  Another tenant: Zed (billing).

    t1 "Printer on fire"  Ann  high    48h old, overdue, internal notes
    t2 "Invoice is wrong"  Ann  low     1h old
    t3 "App crashes"       Bob  normal
    t4 "Orphan"            -    urgent
    t5 "Elsewhere"         Zed  high    other tenant, overdue
    t6 "Old and closed"    Ann  low     closed
    t7 "Low and late"      Ann  low     48h old, overdue
  """
  alias Helpdesk.{Repo, Scope}
  alias Helpdesk.Support.{Representative, Ticket}

  def helpdesk do
    tenant = Ecto.UUID.generate()
    other = Ecto.UUID.generate()
    now = DateTime.utc_now(:second)
    old = DateTime.add(now, -48, :hour)

    ann = rep!(tenant, "Ann", "billing")
    bob = rep!(tenant, "Bob", "tech")
    cy = rep!(tenant, "Cy", nil)
    dee = rep!(tenant, "Dee", "billing", active?: false)
    zed = rep!(other, "Zed", "billing")

    %{
      tenant: tenant,
      other_tenant: other,
      now: now,
      ann: ann,
      bob: bob,
      cy: cy,
      dee: dee,
      zed: zed,
      t1: ticket!(tenant, "Printer on fire", ann, priority: :high, inserted_at: old, internal_notes: "vip customer"),
      t2: ticket!(tenant, "Invoice is wrong", ann, priority: :low, inserted_at: DateTime.add(now, -1, :hour)),
      t3: ticket!(tenant, "App crashes", bob, priority: :normal),
      t4: ticket!(tenant, "Orphan", nil, priority: :urgent),
      t5: ticket!(other, "Elsewhere", zed, priority: :high, inserted_at: old),
      t6: ticket!(tenant, "Old and closed", ann, priority: :low, status: :closed),
      t7: ticket!(tenant, "Low and late", ann, priority: :low, inserted_at: old),
      admin: scope(%{id: Ecto.UUID.generate(), role: :admin}, tenant, now),
      ann_scope: scope(%{id: ann.id, role: :rep, team: "billing"}, tenant, now),
      bob_scope: scope(%{id: bob.id, role: :rep, team: "tech"}, tenant, now),
      cy_scope: scope(%{id: cy.id, role: :rep, team: nil}, tenant, now)
    }
  end

  def scope(actor, tenant, now), do: %{Scope.new(actor, tenant) | now: now}

  def rep!(tenant, name, team, attrs \\ []) do
    Repo.insert!(struct(%Representative{tenant_id: tenant, name: name, team: team}, attrs))
  end

  def ticket!(tenant, subject, rep, attrs \\ []) do
    Repo.insert!(struct(%Ticket{tenant_id: tenant, subject: subject, representative_id: rep && rep.id}, attrs))
  end

  def ids(rows), do: rows |> Enum.map(& &1.id) |> Enum.sort()
end
