defmodule Helpdesk.DataCase do
  @moduledoc "Each test runs in its own sandboxed transaction, with a fresh Helpdesk in it."
  use ExUnit.CaseTemplate

  using do
    quote do
      import Roost.Expr
      import Helpdesk.Fixtures
      alias Helpdesk.{Repo, Scope, Support}
      alias Helpdesk.Support.{AuditEntry, Representative, Ticket}
    end
  end

  setup tags do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Helpdesk.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    {:ok, Helpdesk.Fixtures.helpdesk()}
  end
end
