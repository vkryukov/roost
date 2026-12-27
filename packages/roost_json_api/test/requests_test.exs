# Bad requests, links, bodies and the document, and what an API may expose.
defmodule Roost.JsonApiTest.Requests.Item do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:subject, :string, required: true, min_length: 3)
    field(:status, Ecto.Enum, values: [:open, :closed], default: :open)
    field(:version, :integer, default: 1)
    field(:notes, :string)
    field(:due_on, :date)
    timestamps()

    derive :rank, :integer, if(status == :closed, do: 1, else: nil)
    derive :shout, :string, subject <> "!"
    derive :from_elixir, :integer, from: [:version], with: &Roost.JsonApiTest.Requests.Fun.twice/2
  end

  permit [:read, :touch, :check, :blank, :custom, :erase, :quiet], actor.role in [:admin, :agent]
  permit :many, actor.role == :admin
  hide :notes, unless: actor.role == :admin
end

defmodule Roost.JsonApiTest.Requests.Fun do
  import Ecto.Changeset
  def twice(row, _scope), do: row.version * 2
  def subject(data, params), do: cast(data, params, [:subject])

  def no_bad_reason(cs) do
    validate_change(cs, :reason, fn :reason, r -> if r == "bad", do: [reason: "is %{weird_key_9f3a}"], else: [] end)
  end
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.JsonApiTest.Requests.Domain, name) do
    use Roost.Domain, repo: repo, notify: [Roost.Test.Desk.Events]
    alias Roost.JsonApiTest.Requests.{Fun, Item}

    read :list, Item
    read :get, Item, by: :id
    create :blank, Item, accept: []
    update :touch, Item, changeset: &Fun.subject/2
    update :many, Item, accept: [:subject], target: :many

    update :check, Item,
      args: [reason: :string],
      validate: &Fun.no_bad_reason/1,
      set: [version: version + 1]

    defoperation custom(_scope, item, _args), on: Item, allow: true, returns: :ok do
      with {:ok, _} <- Roost.update(item, set: [version: expr(version + 1)]),
           {:ok, _} <- Roost.update(item, set: [version: expr(version + 1)]),
           do: {:ok, :ok}
    end

    defoperation erase(_scope, item, _args), on: Item, allow: true, kind: :delete, returns: Item do
      Roost.delete(item)
    end

    defoperation quiet(_scope, item, _args), on: Item, allow: true, returns: Item do
      {:ok, %Roost.NotVisible{id: item.target}}
    end

    defoperation broken(_scope, _args), allow: true, returns: :ok do
      {:error, {:internal, %{secret: 1}}}
    end
  end

  defmodule Module.concat(Roost.JsonApiTest.Requests.Api, name) do
    use Roost.JsonApi,
      domain: Module.concat(Roost.JsonApiTest.Requests.Domain, name),
      scope: fn request -> request.assigns.scope end

    index :list, fields: [:id, :subject, :inserted_at, :due_on], filter: [:status], sort: [:due_on]
    post :blank, fields: [:id]
    patch :touch, fields: [:id, :subject]
    patch :check, fields: [:id], route: "/:id/check"
    delete :erase
    route :post, "/actions/broken", :broken
  end

  defmodule Module.concat(Roost.JsonApiTest.Requests, name) do
    use ExUnit.Case, async: false

    @moduletag tags
    @repo repo
    @api Module.concat(Roost.JsonApiTest.Requests.Api, name)

    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    describe "JSON:API" do
      defp call(c, method, path, extra \\ %{}),
        do: @api.handle(Map.merge(%{method: method, path: path, assigns: %{scope: c.admin}}, extra))

      test "malformed parameters are the client's error", c do
        for query <- [
              %{"filter" => "x"},
              %{"filter" => %{"status" => %{"a" => "b"}}},
              %{"sort" => ["due_on"]},
              %{"page" => "2"},
              %{"page" => %{"limit" => ["1"]}},
              %{"page" => %{"after" => %{"a" => "b"}}},
              %{"fields" => "subject"},
              %{"fields" => %{"desk_cases" => ["subject"]}}
            ] do
          assert {400, %{"errors" => [_]}} = call(c, "GET", "/desk_cases", %{query: query})
        end
      end

      test "an unknown placeholder and an internal reason render", c do
        body = %{"data" => %{"attributes" => %{"reason" => "bad"}}}
        assert {422, %{"errors" => [e]}} = call(c, "PATCH", "/desk_cases/#{c.c1.id}/check", %{body: body})
        assert e["detail"] == "is weird_key_9f3a"
        assert {422, %{"errors" => [e]}} = call(c, "POST", "/actions/broken")
        assert e["detail"] == "the operation failed"
      end

      test "a next link keeps the prefix the API is mounted under, and pages past nil", c do
        conn =
          Plug.Test.conn(:get, "/api/desk_cases?sort=due_on&page[limit]=3")
          |> Plug.Conn.assign(:scope, c.admin)
          |> Map.merge(%{script_name: ["api"], path_info: ["desk_cases"]})
          |> @api.call([])

        assert %{"data" => [_, _, _], "links" => %{"next" => "/api/desk_cases?" <> query}} =
                 JSON.decode!(conn.resp_body)

        assert {200, %{"data" => [_], "links" => links}} =
                 call(c, "GET", "/desk_cases", %{query: Plug.Conn.Query.decode(query)})

        assert links == %{"next" => nil}
      end

      test "a body that is not JSON is 400", c do
        conn = Plug.Test.conn(:post, "/desk_cases", "{nope") |> Plug.Conn.assign(:scope, c.admin) |> @api.call([])
        assert conn.status == 400
        assert %{"errors" => [%{"status" => "400"}]} = JSON.decode!(conn.resp_body)
      end

      test "the OpenAPI document says what the API does" do
        doc = @api.openapi()
        assert Map.keys(doc["paths"]["/desk_cases"]["post"]["responses"]) == ["201", "default"]
        assert Map.keys(doc["paths"]["/desk_cases/{id}"]["patch"]["responses"]) == ["200", "default"]
        touch = doc["components"]["schemas"]["Touch"]["properties"]
        assert Map.keys(touch["attributes"]["properties"]) == ["subject"]
        assert Map.keys(touch["meta"]["properties"]) == ["visible"]

        assert Map.keys(doc["components"]["schemas"]["Erase"]["properties"]["meta"]["properties"]) == [
                 "deleted",
                 "visible"
               ]
      end
    end
  end
end

defmodule Roost.JsonApiTest.Requests.Declarations do
  use ExUnit.Case, async: false

  @roost_domain Roost.JsonApiTest.Requests.Domain.Sqlite

  test "a partial update documents no accepted field as required" do
    [{api, _}] =
      Code.compile_string("""
      defmodule Roost.JsonApiTest.Requests.PartialApi do
        use Roost.JsonApi, domain: Roost.Test.QuietDesk.Sqlite, scope: &Function.identity/1
        patch :retitle_case, fields: [:id]
      end
      """)

    schemas = api.openapi()["paths"]["/desk_cases/{id}"]["patch"]["requestBody"]["content"]
    data = schemas["application/vnd.api+json"]["schema"]["properties"]["data"]
    assert data["properties"]["attributes"]["required"] == []
  end

  test "a base puts routes under a path, one in another, and names the resources" do
    [{api, _}] =
      Code.compile_string("""
      defmodule Roost.JsonApiTest.Requests.BaseApi do
        use Roost.JsonApi, domain: Roost.JsonApiTest.Requests.Domain.Sqlite, scope: & &1.scope

        base "/support", type: "ticket" do
          index :list

          base "/tickets" do
            get :get, fields: [:id, :subject]
            patch :check, route: "/:id/check"
          end

          route :post, "/broken", :broken
        end

        post :blank
      end
      """)

    assert Map.keys(api.openapi()["paths"]) |> Enum.sort() ==
             ["/desk_cases", "/support", "/support/broken", "/support/tickets/{id}", "/support/tickets/{id}/check"]

    c = Roost.Test.DeskSeed.seed(Roost.Test.SqliteRepo)
    request = %{method: "GET", path: "/support/tickets/#{c.c1.id}", scope: c.admin}
    assert {200, %{"data" => %{"type" => "ticket"}}} = api.handle(request)
    query = %{"fields" => %{"ticket" => "id"}}
    assert {200, %{"data" => %{"attributes" => attributes}}} = api.handle(Map.put(request, :query, query))
    assert attributes == %{}
  end

  describe "an API is refused when" do
    for {label, body, message} <- [
          {"the operation does not exist", "index :nothing", "no operation nothing"},
          {"the operation takes many rows", "patch :many", "a route names one row"},
          {"two operations share a route", "patch :touch\npatch :check", "share the route PATCH /desk_cases/:"},
          {"two paths differ only by escaping",
           ~s(patch :touch, route: "/:id/edit"\npatch :check, route: "/:id/%65dit"),
           "share the route PATCH /desk_cases/:/edit"},
          {"two routes differ in a parameter's name", "get :get\ndelete :erase\nbase \"/desk_cases\" do\nget :get\nend",
           "get and get share the route GET /desk_cases/:"},
          {"an operation is served twice", "index :list\nindex :list, route: \"/again\"", "list is served twice"},
          {"the word is another operation's", "post :list", "serve this operation with index"},
          {"route serves a declared operation", "route :get, \"/x\", :list",
           "serves custom operations; index serves this one"},
          {"a path does not start with /", "index :list, route: \"x\"", "a route starts with /"},
          {"a path does not name the row", "patch :touch, route: \"/touch\"", "its path needs :id"},
          {"a path has a parameter nothing takes", "index :list, route: \"/:team\"", "takes no such argument"},
          {"a path has a parameter twice", "patch :touch, route: \"/:id/:id\"", "names a parameter twice"},
          {"a method does not exist", "route :fetch, \"/x\", :broken", "takes a method, one of"},
          {"a field does not exist", "index :list, fields: [:nope]", "has no field :nope"},
          {"a write omits a response calculation", "patch :touch, fields: [:id, :from_elixir]", "load: [:from_elixir]"},
          {"a sort is computed in Elixir", "index :list, sort: [:from_elixir]", "computed in Elixir"},
          {"an option is misspelled", "index :list, filters: [:status]", "[:filters] are not options"},
          {"a filter is given to a write", "patch :touch, filter: [:status]", "[:filter] are not options"}
        ] do
      test label do
        assert Roost.JsonApiTest.Refused.api(@roost_domain, unquote(body)) =~ unquote(message)
      end
    end
  end
end
