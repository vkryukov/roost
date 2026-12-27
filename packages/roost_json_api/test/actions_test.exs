# A defoperation without on:, as an action: typed results and arguments on the wire.
for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.JsonApiTest.Actions.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.Test.Desk.Case

    defoperation stats(_scope, args),
      allow: scope.reporting?,
      args: [number: [type: :integer, min: 1, required: true]],
      returns: {:map, [numbers: {:array, :integer}, available: :boolean]} do
      {:ok, %{numbers: [args.number], available: true}}
    end

    defoperation import_data(_scope, args), allow: scope.reporting?, args: [rows: {:array, :map}], returns: :integer do
      {:ok, length(args.rows)}
    end

    defoperation aliased(_scope, _args), allow: actor.operator?, returns: :ok do
      {:ok, :ok}
    end

    defoperation report(_scope, _args), allow: actor.operator?, returns: {:one_of, [:ready, :waiting]} do
      {:ok, :ready}
    end

    defoperation internal(_scope, _args), allow: true, returns: {:array, Case} do
      {:ok, repo().all(Case, trusted: true)}
    end

    defoperation price(_scope, _args), allow: true, returns: :decimal do
      {:ok, Decimal.new("12.50")}
    end

    defoperation today(_scope, _args), allow: true, returns: :date do
      {:ok, ~D[2026-12-18]}
    end

    defoperation stamp(_scope, _args), allow: true, returns: :utc_datetime do
      {:ok, DateTime.utc_now() |> DateTime.truncate(:second)}
    end

    defoperation people(_scope, args),
      allow: true,
      description: "Finds people.",
      args: [
        team: [type: :string, required: true],
        limit: [type: :integer, max: 5, description: "At most."],
        ids: {:array, :integer}
      ],
      returns: {:map, [team: :string, limit: [type: :integer, null: true], ids: [type: {:array, :integer}, null: true]]} do
      if args.team == "gone", do: {:error, :disbanded}, else: {:ok, args}
    end

    defoperation rename(_scope, args),
      allow: true,
      args: [team: :string, name: [type: :string, max_length: 3]],
      returns: :string do
      if args.name == "bad", do: raise("bad name"), else: {:ok, args.team <> "/" <> to_string(args.name)}
    end

    defoperation newest(scope, _args), allow: true, returns: Case, load: [:label] do
      {:ok, repo() |> Roost.all(scope, Case, order_by: [desc: :id], limit: 1) |> hd()}
    end

    defoperation day_counts(_scope, _args), allow: true, returns: {:map, [day: :date, count: :integer]} do
      {:ok, %{day: ~D[2026-12-18], count: 3}}
    end

    defoperation day__counts(_scope, _args), allow: true, returns: :integer, do: {:ok, 4}

    defoperation search(_scope, args),
      allow: true,
      args: [options: [type: {:map, [name: [type: :string, required: true]]}, required: true]],
      returns: :string do
      {:ok, args.options.name}
    end

    defoperation ready?(_scope, _args), allow: true, returns: {:map, [status: [type: :ok, null: true]]} do
      {:ok, %{status: nil}}
    end
  end

  defmodule Module.concat(Roost.JsonApiTest.Actions.Api, name) do
    use Roost.JsonApi,
      domain: Module.concat(Roost.JsonApiTest.Actions.Domain, name),
      scope: &Function.identity/1,
      errors: &__MODULE__.error/2

    def error(%RuntimeError{message: "bad name"}, _scope),
      do: %{status: 429, code: :slow_down, meta: %{retry_after: 5}}

    def error(:not_allowed, %{error_status: status}), do: %{status: status, code: :refused}
    # A refusal of someone who is not signed in.
    def error(:not_allowed, %{actor: nil}), do: %{status: 401, code: :signed_out}
    def error(_, _scope), do: nil

    route :post, "/actions/report", :report
    route :post, "/actions/aliased", :aliased
    route :post, "/actions/stats", :stats
    route :post, "/actions/import_data", :import_data
    route :post, "/actions/price", :price
    route :post, "/actions/today", :today
    route :post, "/actions/stamp", :stamp
    route :post, "/actions/day_counts", :day_counts
    route :post, "/actions/total", :day__counts
    route :post, "/actions/ready", :ready?
    route :get, "/teams/:team/people", :people
    route :get, "/caf%c3%a9/search", :search
    route :put, "/teams/:team", :rename
    post :newest, route: "/newest", fields: [:id, :subject, :label]
  end

  defmodule Module.concat(Roost.JsonApiTest.Actions, name) do
    use ExUnit.Case, async: false

    @moduletag tags
    @domain Module.concat(Roost.JsonApiTest.Actions.Domain, name)
    @api Module.concat(Roost.JsonApiTest.Actions.Api, name)

    setup do
      Roost.Test.DeskSeed.seed(unquote(repo))
    end

    test "distinct operations have distinct, valid OpenAPI components" do
      doc = @api.openapi()

      [per_day, total, ready] =
        for path <- ~w(day_counts total ready) do
          response = doc["paths"]["/actions/#{path}"]["post"]["responses"]["201"]["content"]
          %{"$ref" => "#/components/schemas/" <> name} = response["application/json"]["schema"]
          assert name =~ ~r/\A[a-zA-Z0-9._-]+\z/
          Map.fetch!(doc["components"]["schemas"], name)
        end

      assert per_day["type"] == "object"
      assert total == %{"type" => "integer"}
      assert ready["properties"]["status"] == %{"enum" => ["ok", nil]}
    end

    test "public enums match the wire response" do
      schemas = @api.openapi()["components"]["schemas"]
      assert schemas["Report"] == %{"enum" => ["ready", "waiting"]}
      assert schemas["Aliased"]["properties"] == %{"success" => %{"const" => true}}
      req = %{path: "/actions/aliased", method: "POST", conn: %{actor: %{operator?: true}}}
      assert {201, %{"success" => true}} = @api.handle(req)

      req = %{
        path: "/actions/report",
        method: "POST",
        conn: %{actor: %{operator?: true}},
        body: %{"data" => %{}}
      }

      assert {201, "ready"} = @api.handle(req)

      # errors: is given the scope, so a refusal can say who was refused.
      assert {403, _} = @api.handle(%{req | conn: %{actor: %{operator?: false}}})
      assert {401, %{"errors" => [%{"code" => "signed_out"}]}} = @api.handle(%{req | conn: %{actor: nil}})
    end

    test "an error override cannot turn a refusal into a success document" do
      for status <- [200, 302, 600, "403"] do
        scope = %{actor: %{operator?: false}, error_status: status}

        assert_raise ArgumentError, ~r/errors:.*400/, fn ->
          @api.handle(%{path: "/actions/report", method: "POST", conn: scope})
        end
      end
    end

    test "array inputs are taken and documented" do
      req = %{
        path: "/actions/import_data",
        method: "POST",
        conn: %{reporting?: true},
        body: %{"data" => %{"rows" => [%{}, %{}]}}
      }

      assert {201, 2} = @api.handle(req)
      body = @api.openapi()["paths"]["/actions/import_data"]["post"]["requestBody"]
      data = body["content"]["application/json"]["schema"]["properties"]["data"]

      assert %{"type" => "array", "items" => %{"type" => "object"}} =
               data["properties"]["rows"]
    end

    test "one typed declaration drives the public result and its OpenAPI schema" do
      req = %{
        path: "/actions/stats",
        method: "POST",
        conn: %{reporting?: true},
        body: %{"data" => %{"number" => 7}}
      }

      assert {201, %{"numbers" => [7], "available" => true}} = @api.handle(req)
      assert {403, _} = @api.handle(%{req | conn: %{reporting?: false}})
      shape = @api.openapi()["components"]["schemas"]["Stats"]
      refute shape["additionalProperties"]
      assert shape["properties"]["numbers"]["items"] == %{"type" => "integer"}
      assert Roost.JsonApiTest.Refused.api(@domain, ~s|route :get, "/x", :internal|) =~ "explicit JSON"
    end

    test "dates, timestamps and decimals reach the wire as their OpenAPI schema says" do
      schemas = @api.openapi()["components"]["schemas"]
      assert schemas["Today"] == %{"type" => "string", "format" => "date"}

      assert schemas["DayCounts"] == %{
               "type" => "object",
               "properties" => %{"day" => %{"type" => "string", "format" => "date"}, "count" => %{"type" => "integer"}},
               "required" => ["count", "day"],
               "additionalProperties" => false
             }

      for {path, schema} <- [{"price", "Price"}, {"today", "Today"}, {"stamp", "Stamp"}, {"day_counts", "DayCounts"}] do
        req = %{path: "/actions/#{path}", method: "POST", conn: %{}, body: %{"data" => %{}}}
        assert {201, result} = @api.handle(req)
        assert valid?(schemas[schema], result), "#{path}: #{inspect(result)} vs #{inspect(schemas[schema])}"
      end

      req = %{path: "/actions/price", method: "POST", conn: %{}, body: %{"data" => %{}}}
      assert {201, "12.50"} = @api.handle(req)
    end

    test "a route takes arguments from its path, a query or a body, and says where one is wrong" do
      ask = fn method, path, more -> @api.handle(Map.merge(%{method: method, path: path, conn: %{}}, more)) end

      assert {200, %{"team" => "a", "limit" => 2, "ids" => [1, 2]}} =
               ask.("GET", "/teams/a/people", %{query: %{"limit" => "2", "ids" => ["1", "2"], "utm" => "x"}})

      assert {422, %{"errors" => [error]}} = ask.("GET", "/teams/a/people", %{query: %{"limit" => "9"}})
      assert %{"code" => "invalid", "source" => %{"parameter" => "limit"}} = error
      assert {422, %{"errors" => [%{"code" => "disbanded"}]}} = ask.("GET", "/teams/gone/people", %{})

      assert {200, "a/new"} = ask.("PUT", "/teams/a", %{body: %{"data" => %{"name" => "new"}}})
      assert {422, %{"errors" => [error]}} = ask.("PUT", "/teams/a", %{body: %{"data" => %{"name" => "long"}}})
      assert error["source"] == %{"pointer" => "/data/name"}

      # The path has the team, so a body cannot give another; and a misspelled argument is not ignored.
      for given <- [%{"team" => "b"}, %{"nmae" => "new"}] do
        assert {422, %{"errors" => [%{"detail" => "is not accepted here"}]}} =
                 ask.("PUT", "/teams/a", %{body: %{"data" => given}})
      end

      assert {429, %{"errors" => [error]}} = ask.("PUT", "/teams/a", %{body: %{"data" => %{"name" => "bad"}}})

      assert error == %{
               "status" => "429",
               "code" => "slow_down",
               "detail" => "slow_down",
               "meta" => %{"retry_after" => 5}
             }
    end

    test "the document has a route's parameters where they are taken from" do
      paths = @api.openapi()["paths"]
      assert %{"description" => "Finds people.", "parameters" => parameters} = paths["/teams/{team}/people"]["get"]

      assert [
               %{"name" => "team", "in" => "path", "required" => true, "schema" => %{"type" => "string"}},
               %{"name" => "ids[]", "in" => "query", "required" => false},
               %{"name" => "limit", "in" => "query", "description" => "At most.", "schema" => %{"type" => "integer"}}
             ] = parameters

      refute Map.has_key?(paths["/teams/{team}/people"]["get"], "requestBody")
      put = paths["/teams/{team}"]["put"]["requestBody"]["content"]["application/json"]["schema"]
      assert Map.keys(put["properties"]["data"]["properties"]) == ["name"]
    end

    test "a custom operation returns its loaded resource without an adapter read", c do
      alias Roost.Test.QueryCount
      {direct, {:ok, row}} = QueryCount.count(@domain.repo(), fn -> @domain.newest(c.admin, %{}) end)
      request = %{method: "POST", path: "/desk_cases/newest", conn: c.admin}

      assert {^direct, {201, %{"data" => %{"type" => "desk_cases", "id" => _, "attributes" => attributes}}}} =
               QueryCount.count(@domain.repo(), fn -> @api.handle(request) end)

      assert attributes["label"] == row.label
      assert attributes == %{"subject" => "orphan", "label" => "Unassigned [urgent]"}
    end

    test "path segments must decode to valid UTF-8 before a body can run" do
      path = "/teams/%FF/people"
      assert @api.operation(:get, path) == nil
      assert {400, %{"errors" => [%{"code" => "bad_request"}]}} = @api.handle(%{path: path})
      assert %Plug.Conn{status: 400} = @api.call(Plug.Test.conn(:get, path), [])
      assert {200, %{"team" => "%FF"}} = @api.handle(%{path: "/teams/%25FF/people"})
      assert {400, _} = @api.handle(%{path: "/unknown/" <> <<195>> <> "%A9"})
      assert_raise ArgumentError, ~r/valid UTF-8/, fn -> Roost.JsonApi.segments!("/raw/%FF") end
    end

    test "an operation is named for a request before it runs" do
      assert @api.operation("get", "/teams/a/people") == :people
      assert @api.operation(:post, ["actions", "stats"]) == :stats
      assert @api.operation("GET", "/actions/stats") == nil
    end

    test "a query object uses the parameter name and path advertised by OpenAPI" do
      path = "/caf%C3%A9/search"
      assert @api.operation(:get, path) == :search
      assert @api.operation(:get, "/café/search") == :search
      assert @api.operation(:get, "/caf%25C3%25A9/search") == nil
      assert [param] = @api.openapi()["paths"][path]["get"]["parameters"]
      assert %{"name" => "options", "style" => "deepObject", "explode" => true, "required" => true} = param
      assert param["schema"]["properties"]["name"]["type"] == "string"

      conn = Plug.Test.conn(:get, path <> "?options[name]=Ada") |> @api.call([])
      assert conn.status == 200
      assert JSON.decode!(conn.resp_body) == "Ada"
    end

    test "a path segment can supply a scalar, not a whole object or array" do
      for {name, op} <- [options: :search, ids: :people] do
        route = ~s(route :get, "/find/:#{name}", :#{op})
        assert Roost.JsonApiTest.Refused.api(@domain, route) =~ ":#{name} must be a scalar"
      end
    end

    # Just enough JSON Schema for the result shapes above.
    defp valid?(%{"type" => "object"} = s, v) when is_map(v) do
      props = s["properties"] || %{}

      Enum.all?(s["required"] || [], &Map.has_key?(v, &1)) and
        Enum.all?(v, fn {k, x} ->
          case props do
            %{^k => sub} -> valid?(sub, x)
            _ -> s["additionalProperties"] != false
          end
        end)
    end

    defp valid?(%{"type" => "integer"}, v), do: is_integer(v)
    defp valid?(%{"type" => "string", "format" => "date"}, v), do: match?({:ok, _}, Date.from_iso8601(v))
    defp valid?(%{"type" => "string", "format" => "date-time"}, v), do: match?({:ok, _, _}, DateTime.from_iso8601(v))
    defp valid?(%{"type" => "string", "format" => "decimal"}, v), do: match?({_, ""}, Decimal.parse(v))
    defp valid?(_, _), do: false
  end
end
