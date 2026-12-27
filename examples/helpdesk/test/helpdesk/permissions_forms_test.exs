# Permissions and forms
defmodule Helpdesk.PermissionsFormsTest do
  use Helpdesk.DataCase, async: true

  test "should this row show a Close button? One query, the rule and the precondition", c do
    tickets = Support.list_tickets(c.ann_scope, load: [can: [:close_ticket]])
    can = Map.new(tickets, &{&1.id, &1.can.close_ticket})

    assert can[c.t1.id]
    assert can[c.t2.id]
    refute can[c.t6.id], "already closed: the precondition says no"
  end

  test "a teammate's ticket is readable but not closable", c do
    teammate = %{c.ann_scope | actor: %{id: c.dee.id, role: :rep, team: "billing"}}
    assert [%{can: %{close_ticket: false}} | _] = Support.list_tickets(teammate, load: [can: [:close_ticket]])
  end

  test "can? for one record", c do
    assert Support.can?(c.ann_scope, :close_ticket, c.t1)
    refute Support.can?(c.ann_scope, :close_ticket, c.t6)
    refute Support.can?(c.bob_scope, :close_ticket, c.t1)
  end

  test "a New Ticket form is a changeset, which Phoenix already understands", c do
    form = Phoenix.HTML.FormData.to_form(Support.changeset(:open_ticket, c.admin), [])
    assert %Phoenix.HTML.Form{} = form
    assert form[:subject].value == nil

    {:error, changeset} = Support.open_ticket(c.admin, %{"subject" => "x"})
    form = Phoenix.HTML.FormData.to_form(changeset, [])
    assert [{"should be at least %{count} character(s)", _}] = form[:subject].errors
    assert form[:subject].value == "x"
  end

  test "one import form holds both the source id and the ticket fields", c do
    params = %{"source_id" => "oops", "subject" => "x", "priority" => "high"}
    preview = Support.changeset(:import_ticket, c.admin, params)
    assert {:error, submitted} = Support.import_ticket(c.admin, params)

    for cs <- [preview, submitted] do
      form = Phoenix.HTML.FormData.to_form(cs, action: :validate)
      assert form.name == "ticket"
      assert form[:source_id].value == "oops"
      assert form[:source_id].errors != []
      assert form[:subject].value == "x"
      assert form[:subject].errors != []
      assert form[:priority].value == :high
    end
  end
end
