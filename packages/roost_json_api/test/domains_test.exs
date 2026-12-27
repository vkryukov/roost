# One API over the operations of several domains.
defmodule Roost.JsonApiTest.Domains do
  defmodule Billing do
    use Roost.Domain, repo: Roost.Test.SqliteRepo

    defoperation close_month(_scope, args), allow: true, args: [month: :date], returns: :date do
      {:ok, args.month}
    end

    defoperation refuse(_scope, _args), allow: true, returns: :ok do
      {:error, :too_early}
    end
  end

  defmodule Reports do
    use Roost.Domain, repo: Roost.Test.SqliteRepo

    defoperation totals(_scope, _args), allow: actor.role == :admin, returns: {:array, :integer} do
      {:ok, [1, 2]}
    end
  end

  defmodule Api do
    use Roost.JsonApi, domain: Roost.Test.Desk.Sqlite, scope: &Function.identity/1, errors: &error/2

    index :list_cases, fields: [:id, :subject]

    base "/billing", domain: Billing do
      route :post, "/close", :close_month
      base "/odd", do: route(:post, "/refuse", :refuse)
      # A line of its own names another domain still.
      route :get, "/totals", :totals, domain: Reports
    end

    get :get_case, fields: [:id, :subject]

    defp error(:too_early, _scope), do: %{status: 409, code: :too_early}
    defp error(_, _scope), do: nil
  end
end

defmodule Roost.JsonApiTest.DomainsTest do
  use ExUnit.Case, async: false
  alias Roost.JsonApiTest.Domains.{Api, Reports}
  alias Roost.JsonApiTest.Refused

  defmodule Current do
    def __roost__(:operation, name) do
      op = Reports.__roost__(:operation, name)
      %{op | returns: Process.get(__MODULE__, op.returns)}
    end

    def totals(_, _) do
      send(self(), :ran)
      {:ok, [1, 2]}
    end
  end

  defmodule Live do
    use Roost.JsonApi, domain: Current, scope: &Function.identity/1
    route :get, "/totals", :totals
  end

  test "a reloaded operation must still have a publishable answer before the request runs" do
    assert {200, [1, 2]} = Live.handle(%{path: "/totals"})
    assert_received :ran
    Process.put(Current, :any)
    assert_raise ArgumentError, ~r/needs returns:/, fn -> Live.handle(%{path: "/totals"}) end
    refute_received :ran
  end

  setup do
    Map.put(Roost.Test.DeskSeed.seed(Roost.Test.SqliteRepo), :scope, %{tenant: 1, actor: %{id: 1, role: :admin}})
  end

  defp ask(method, path, scope, body \\ nil), do: Api.handle(%{method: method, path: path, body: body, conn: scope})

  test "each route runs in its own domain, with the scope and the errors of the API", c do
    assert {200, %{"data" => [_ | _]}} = ask("GET", "/desk_cases", c.scope)
    assert {201, "2026-12-01"} = ask("POST", "/billing/close", c.scope, %{"data" => %{"month" => "2026-12-01"}})
    assert {200, [1, 2]} = ask("GET", "/billing/totals", c.scope)
    assert {403, _} = ask("GET", "/billing/totals", put_in(c.scope, [:actor, :role], :agent))
    assert {409, %{"errors" => [%{"code" => "too_early"}]}} = ask("POST", "/billing/odd/refuse", c.scope)
    assert Api.operation("GET", "/billing/totals") == :totals
  end

  test "one document describes them all" do
    assert Map.keys(Api.openapi()["paths"]) == [
             "/billing/close",
             "/billing/odd/refuse",
             "/billing/totals",
             "/desk_cases",
             "/desk_cases/{id}"
           ]
  end

  test "what could not work is refused" do
    assert Refused.api(Roost.Test.Desk.Sqlite, "index :list_cases, fields: [:id]\nindex :list_cases, route: \"/again\"") =~
             "names of their own"

    assert Refused.api(Roost.Test.Desk.Sqlite, "route :get, \"/x\", :totals") =~ "has no operation totals"
    assert Refused.api(Roost.Test.Desk.Sqlite, "route :get, \"/x\", :totals, domain: Enum") =~ "not a Roost domain"
    assert Refused.api(nil, "route :get, \"/x\", :totals") =~ "totals needs a domain:"
    assert Refused.api(nil, "route :get, \"/x\", :totals, domain: #{inspect(Reports)}") == "compiled"
  end
end
