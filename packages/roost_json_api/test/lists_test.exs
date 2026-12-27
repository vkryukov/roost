# A list's own order, its links, and exposures that could not work.
defmodule Roost.JsonApiTest.Lists.Ranged do
  use Roost.Schema

  schema "x" do
    field(:n, :integer, in: 1..3)
  end

  permit [:read, :open], true
end

defmodule Roost.JsonApiTest.Lists.RangeDomain do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  create :open, Roost.JsonApiTest.Lists.Ranged, accept: [:n]
end

defmodule Roost.JsonApiTest.Lists.Domain do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  alias Roost.Test.Desk.Case

  read :cases, Case, order_by: [desc: :id], limit: 3
  read :by_agent, Case, order_by: [asc: agent.name]

  defoperation agents_only(_scope, _args), allow: actor.role == :agent, returns: :ok do
    {:ok, :ok}
  end
end

defmodule Roost.JsonApiTest.Lists.Api do
  use Roost.JsonApi, domain: Roost.JsonApiTest.Lists.Domain, scope: & &1.scope
  index :cases, fields: [:id, :subject], filter: [:status], sort: [:subject], max_page_size: 2
end

defmodule Roost.JsonApiTest.Lists.ListsTest do
  use ExUnit.Case, async: false
  alias Roost.JsonApiTest.Refused

  describe "JSON:API" do
    setup do
      c = Roost.Test.DeskSeed.seed(Roost.Test.SqliteRepo)
      get = &Roost.JsonApiTest.Lists.Api.handle(%{method: "GET", path: "/desk_cases", query: &1, scope: c.admin})
      Map.put(c, :get, get)
    end

    test "an unsorted list keeps the read's own order", c do
      assert {200, %{"data" => [%{"id" => first} | _]}} = c.get.(%{})
      assert first == to_string(c.c4.id)
    end

    test "the next link repeats only the parameters that were checked", c do
      query = %{
        "utm" => %{"a" => %{"b" => "1"}},
        "fields" => %{"other" => %{"x" => "1"}, "desk_cases" => "subject"},
        "filter" => %{"status" => "open"},
        "sort" => "-subject"
      }

      assert {200, %{"links" => %{"next" => next}}} = c.get.(query)
      params = next |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert Map.keys(params) |> Enum.sort() ==
               ["fields[desk_cases]", "filter[status]", "page[after]", "page[limit]", "sort"]
    end

    test "a filter is one value as it is written, or a list of them", c do
      subjects = fn query ->
        with {200, %{"data" => rows}} <- c.get.(query), do: Enum.map(rows, & &1["attributes"]["subject"])
      end

      assert subjects.(%{"filter" => %{"status" => %{"in" => ["open", "closed"]}}, "sort" => "subject"}) == [
               "crash",
               "invoice"
             ]

      assert subjects.(%{"filter" => %{"status" => %{"eq" => "closed"}}}) == []
      assert {400, _} = c.get.(%{"filter" => %{"status" => "open,closed"}})
      assert {400, _} = c.get.(%{"filter" => %{"status" => %{"in" => "open"}}})

      # A list survives in the link to the next page.
      {200, %{"links" => %{"next" => next}}} = c.get.(%{"filter" => %{"status" => %{"in" => ["open", "closed"]}}})
      "/desk_cases?" <> query = next
      assert %{"filter" => %{"status" => %{"in" => ["open", "closed"]}}} = Plug.Conn.Query.decode(query)
      assert {200, %{"data" => [_ | _]}} = c.get.(Plug.Conn.Query.decode(query))
    end

    test "include is refused, and not ignored", c do
      assert {400, %{"errors" => [%{"detail" => "include is not supported"}]}} = c.get.(%{"include" => "agent"})
    end

    test "one minus sign sorts downwards, and no more", c do
      assert {200, _} = c.get.(%{"sort" => "-subject"})
      assert {400, _} = c.get.(%{"sort" => "---subject"})
    end

    test "an in: range is an enum in the document" do
      [{api, _}] =
        Code.compile_string("""
        defmodule Roost.JsonApiTest.Lists.RangeApi do
          use Roost.JsonApi, domain: Roost.JsonApiTest.Lists.RangeDomain, scope: &Function.identity/1
          post :open, fields: [:id]
        end
        """)

      assert JSON.encode!(api.openapi()) =~ ~s("enum":[1,2,3])
    end

    test "an exposure that could not work is refused" do
      api = &Refused.api(Roost.JsonApiTest.Lists.Domain, &1)
      assert api.("post :agents_only, fields: [:id]") =~ "it returns no row of a schema; serve it with route"
      assert api.("index :cases, fields: [:can]") =~ "has no field :can"
      assert Refused.api(Does.Not.Exist, "index :cases") =~ "is not a Roost domain"
      assert Refused.api(Roost.Test.Desk.Case, "index :cases") =~ "is not a Roost domain"
    end
  end

  test "a list whose own order is an expression is not exposed" do
    assert Refused.api(Roost.JsonApiTest.Lists.Domain, "index :by_agent") =~ "a page sorts by field names"
  end
end
