# Reads, writes, masks and the OpenAPI document of one API, through the Plug.
defmodule Roost.JsonApiTest.Desk.Api do
  use Roost.JsonApi, domain: Roost.Test.Desk.Sqlite, scope: fn request -> request.assigns.scope end

  index :list_cases,
    fields: [:id, :subject, :status, :priority, :label, :inserted_at],
    filter: [:status, :priority],
    sort: [:subject, :inserted_at],
    max_page_size: 2

  index :search, domain: Roost.Test.Search.Sqlite, route: "/search", fields: [:subject], filter: [:priority]
  get :lookup, domain: Roost.Test.Search.Sqlite, route: "/search/:id", fields: [:subject]
  get :get_case, fields: [:id, :subject, :notes]
  post :open_case, fields: [:id, :subject, :status]
  patch :close_case, route: "/:id/close", fields: [:id, :status, :closed_at]
  delete :remove_case, fields: [:id]
end

defmodule Roost.JsonApiTest.Desk do
  use ExUnit.Case, async: false

  setup do
    Roost.Test.DeskSeed.seed(Roost.Test.SqliteRepo)
  end

  import Plug.Test
  alias Roost.JsonApiTest.Desk.Api

  defp call(method, path, scope, body \\ nil) do
    conn =
      conn(method, path, body && JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/vnd.api+json")
      |> Plug.Conn.assign(:scope, scope)
      |> Api.call([])

    {conn.status, JSON.decode!(conn.resp_body)}
  end

  test "a list with filters, sorts, sparse fields and pages", c do
    {200, doc} = call(:get, "/desk_cases?filter[priority][in][]=low&filter[priority][in][]=high&sort=-subject", c.admin)

    assert [
             %{"attributes" => %{"subject" => "refund", "label" => "Ada [low]", "priority" => "low"}},
             %{"attributes" => %{"subject" => "invoice"}}
           ] = doc["data"]

    assert doc["links"] == %{"next" => nil}

    {200, page} = call(:get, "/desk_cases?sort=subject&fields[desk_cases]=subject", c.admin)
    assert Enum.map(page["data"], & &1["attributes"]) == [%{"subject" => "crash"}, %{"subject" => "invoice"}]
    {200, next} = call(:get, page["links"]["next"], c.admin)
    assert Enum.map(next["data"], & &1["attributes"]["subject"]) == ["orphan", "refund"]
  end

  test "declared inputs and field filters have one meaning across pages and lookups", c do
    search = "/desk_cases/search?filter[text]=E&filter[ids][]=#{c.c1.id}&filter[ids][]=#{c.c2.id}"
    assert {200, %{"data" => [a], "links" => %{"next" => next}}} = call(:get, search <> "&page[limit]=1", c.agent)
    assert a["attributes"] == %{"subject" => "refund"}
    assert {200, %{"data" => [b]}} = call(:get, next, c.agent)
    assert b["attributes"] == %{"subject" => "invoice"}
    assert {200, %{"data" => [^b]}} = call(:get, search <> "&filter[priority]=high", c.agent)
    assert {200, %{"data" => ^a}} = call(:get, "/desk_cases/search/#{c.c1.id}?filter[text]=RE", c.agent)
    assert {404, _} = call(:get, "/desk_cases/search/#{c.c1.id}?filter[text]=zz", c.agent)
    assert {404, _} = call(:get, "/desk_cases/search/#{c.c3.id}?filter[text]=crash", c.agent)

    for path <- ["/desk_cases/search", "/desk_cases/search/#{c.c1.id}"] do
      assert {422, %{"errors" => [%{"source" => %{"parameter" => "filter[text]"}}]}} = call(:get, path, c.admin)
      assert {400, _} = call(:get, path <> "?filter[unknown]=foo", c.admin)
    end

    params = Api.openapi()["paths"]["/desk_cases/search"]["get"]["parameters"]
    text = Enum.find(params, &(&1["name"] == "filter[text]"))
    assert text["required"] and text["schema"]["maxLength"] == 40
    assert text["description"] == "Part of a subject."
    assert Enum.any?(params, &(&1["name"] == "filter[ids][]" and &1["schema"]["type"] == "array"))
  end

  test "everything not listed is refused", c do
    assert {400, _} = call(:get, "/desk_cases?filter[notes]=secret", c.admin)
    assert {400, _} = call(:get, "/desk_cases?sort=notes", c.admin)
    assert {400, _} = call(:get, "/desk_cases?fields[desk_cases]=notes", c.admin)
    assert {400, _} = call(:get, "/desk_cases?page[limit]=3", c.admin)
    assert {400, _} = call(:get, "/desk_cases?filter[status]=maybe", c.admin)
    assert {404, _} = call(:get, "/desk_agents", c.admin)
  end

  test "one row, masked for the scope", c do
    assert {200, %{"data" => %{"attributes" => %{"notes" => "secret"}}}} =
             call(:get, "/desk_cases/#{c.c1.id}", c.admin)

    assert {200, %{"data" => %{"attributes" => %{"notes" => nil}}}} =
             call(:get, "/desk_cases/#{c.c1.id}", c.agent)

    attrs = Api.openapi()["components"]["schemas"]["GetCase"]["properties"]["attributes"]["properties"]
    assert attrs["notes"]["type"] == ["string", "null"]
    assert {404, _} = call(:get, "/desk_cases/#{c.c3.id}", c.agent)
  end

  test "create and update, with errors as JSON:API errors", c do
    {201, %{"data" => %{"attributes" => %{"status" => "open"}}}} =
      call(:post, "/desk_cases", c.admin, %{data: %{attributes: %{subject: "Printer on fire"}}})

    # The agent may open a case it cannot read: acknowledged, not returned.
    {201, %{"data" => %{"meta" => %{"visible" => false}, "id" => _} = marker} = doc} =
      call(:post, "/desk_cases", c.agent, %{data: %{attributes: %{subject: "Printer on fire"}}})

    refute Map.has_key?(marker, "attributes")
    assert conforms?(doc, "/desk_cases", "post", "201")

    assert {422, _} = call(:post, "/desk_cases", c.admin, %{})
    assert {422, _} = call(:post, "/desk_cases", c.admin, %{"data" => %{}})
    assert {400, _} = call(:post, "/desk_cases", c.admin, %{"subject" => "Printer on fire"})
    assert {400, _} = call(:post, "/desk_cases", c.admin, %{data: %{attributes: "x"}})

    {422, %{"errors" => [error]}} =
      call(:post, "/desk_cases", c.agent, %{data: %{attributes: %{subject: "x"}}})

    assert error["source"]["pointer"] == "/data/attributes/subject"
    assert error["detail"] =~ "at least 3"
    assert error["code"] == "invalid"

    # A type or an id has to be this resource's, when it is given.
    open = fn data ->
      call(:post, "/desk_cases", c.admin, %{data: Map.put(data, :attributes, %{subject: "Printer"})})
    end

    assert {201, _} = open.(%{type: "desk_cases"})
    assert {409, %{"errors" => [%{"code" => "conflict"}]}} = open.(%{type: "desk_agents"})
    close = fn id -> call(:patch, "/desk_cases/#{c.c4.id}/close", c.admin, %{data: %{type: "desk_cases", id: id}}) end
    assert {409, _} = close.("0")
    assert {200, _} = close.(to_string(c.c4.id))

    assert {422, %{"errors" => [%{"source" => %{"pointer" => "/data/attributes/sbuject"}}]}} =
             call(:post, "/desk_cases", c.admin, %{data: %{attributes: %{subject: "Printer", sbuject: "x"}}})

    {200, %{"data" => %{"attributes" => %{"status" => "closed"}}}} =
      call(:patch, "/desk_cases/#{c.c1.id}/close", c.agent)

    # A soft delete hides the row from the admin who wrote it: the marker, not the row.
    {200, %{"data" => marker} = doc} = call(:delete, "/desk_cases/#{c.c2.id}", c.admin)
    assert marker == %{"type" => "desk_cases", "id" => Kernel.to_string(c.c2.id), "meta" => %{"visible" => false}}
    assert conforms?(doc, "/desk_cases/{id}", "delete")

    assert {403, _} = call(:patch, "/desk_cases/#{c.c1.id}/close", c.agent)
    assert {404, _} = call(:patch, "/desk_cases/#{c.c3.id}/close", c.agent)
  end

  # Just enough JSON Schema to check a 200 or 201 document against the operation's response.
  defp conforms?(doc, path, method, status \\ "200") do
    openapi = Api.openapi()
    response = openapi["paths"][path][method]["responses"][status]["content"]["application/vnd.api+json"]
    valid?(response["schema"], doc, openapi)
  end

  defp valid?(%{"$ref" => "#/components/schemas/" <> name}, v, openapi),
    do: valid?(openapi["components"]["schemas"][name], v, openapi)

  defp valid?(%{"type" => "object"} = s, v, openapi) when is_map(v) do
    Enum.all?(s["required"] || [], &Map.has_key?(v, &1)) and
      Enum.all?(v, fn {k, x} ->
        case s["properties"] || %{} do
          %{^k => sub} -> valid?(sub, x, openapi)
          _ -> s["additionalProperties"] != false
        end
      end)
  end

  defp valid?(%{"const" => is}, v, _), do: v == is
  defp valid?(%{"type" => "string"}, v, _), do: is_binary(v)
  defp valid?(%{"type" => "boolean"}, v, _), do: is_boolean(v)
  defp valid?(_, _, _), do: false

  test "the OpenAPI document" do
    doc = Api.openapi()

    assert Map.keys(doc["paths"]) |> Enum.sort() == [
             "/desk_cases",
             "/desk_cases/search",
             "/desk_cases/search/{id}",
             "/desk_cases/{id}",
             "/desk_cases/{id}/close"
           ]

    request = doc["paths"]["/desk_cases"]["post"]["requestBody"]
    assert request["required"]
    body = request["content"]["application/vnd.api+json"]["schema"]
    assert body["required"] == ["data"]
    assert body["properties"]["data"]["required"] == ["attributes"]
    refute doc["paths"]["/desk_cases/{id}/close"]["patch"]["requestBody"]["required"]
    attrs = body["properties"]["data"]["properties"]["attributes"]
    assert attrs["required"] == ["subject"]
    assert attrs["properties"]["subject"] == %{"type" => "string", "minLength" => 3, "maxLength" => 40}
    status = doc["components"]["schemas"]["ListCases"]["properties"]["attributes"]["properties"]["status"]
    assert status["type"] == ["string", "null"]
    assert nil in status["enum"]
    assert "open" in status["enum"]
    assert JSON.encode!(doc)
  end
end

defmodule Roost.JsonApiTest.SearchPath do
  use Roost.JsonApi, domain: Roost.Test.Search.Sqlite, scope: fn request -> request.assigns.scope end
  post :keep_args, domain: Roost.Test.Model.Ops.Sqlite, fields: [:id, :code, :n]
  post :put_less, domain: Roost.Test.Model.Ops.Sqlite, route: "/less", fields: [:id, :n]
  post :keep, domain: Roost.Test.Model.Ops.Sqlite, route: "/keep", fields: [:id, :n]
  index :search, route: "/containing/:text", fields: [:subject], max_page_size: 1
  get :find_agent, route: "/by-name/:name", fields: [:overloaded?, :badge]
  patch :rename_agent, fields: [:overloaded?, :badge]
end

defmodule Roost.JsonApiTest.Inputs do
  use ExUnit.Case, async: false
  alias Roost.JsonApiTest.SearchPath

  test "a sparse fieldset keeps the read or write's binding for an indirect dependency" do
    c = Roost.Test.DeskSeed.seed(Roost.Test.SqliteRepo)
    req = %{method: "GET", path: "/desk_agents/by-name/Ada", assigns: %{scope: c.admin}}

    for fields <- ["overloaded?", "badge", "overloaded?,badge"] do
      query = %{"fields" => %{"desk_agents" => fields}}
      expected = Map.take(%{"overloaded?" => false, "badge" => "Ada (free)"}, String.split(fields, ","))
      assert {200, %{"data" => %{"attributes" => ^expected}}} = SearchPath.handle(Map.put(req, :query, query))
    end

    body = %{"data" => %{"attributes" => %{"name" => "Ann"}}}
    write = Map.merge(req, %{method: "PATCH", path: "/desk_agents/#{c.ada.id}", body: body})

    assert {200, %{"data" => %{"attributes" => %{"overloaded?" => false, "badge" => "Ann (free)"}}}} =
             SearchPath.handle(write)
  end

  test "a create with an outcome reports a kept row as 200 and the first insertion as 201" do
    Roost.Test.SqliteRepo.delete_all(Roost.Test.Model.Item, trusted: true)
    scope = %{actor: %{admin: true, level: 1, parent_id: nil}, tenant: 1}
    attrs = %{"code" => 7, "n" => 3, "k" => 1}

    request = %{
      method: "POST",
      path: "/model_items",
      assigns: %{scope: scope},
      body: %{"data" => %{"attributes" => attrs}}
    }

    assert {201, %{"meta" => %{"outcome" => "written"}, "data" => %{"attributes" => %{"n" => 3}} = original}} =
             SearchPath.handle(request)

    assert {200, %{"meta" => %{"outcome" => "kept"}, "data" => ^original}} =
             SearchPath.handle(put_in(request, [:body, "data", "attributes", "n"], 2))

    responses = SearchPath.openapi()["paths"]["/model_items"]["post"]["responses"]
    assert Map.keys(responses) == ["200", "201", "default"]
    assert outcomes(responses["201"]) == ["written"]
    assert outcomes(responses["200"]) == ["kept"]
  end

  test "a conditional replacement reports writing separately from the visibility of the row" do
    Roost.Test.SqliteRepo.delete_all(Roost.Test.Model.Item, trusted: true)
    scope = %{actor: %{admin: false, level: 1, parent_id: nil}, tenant: 1}

    post = fn path, n ->
      SearchPath.handle(%{
        method: "POST",
        path: "/model_items/" <> path,
        assigns: %{scope: scope},
        body: %{"data" => %{"attributes" => %{"code" => 7, "n" => n}}}
      })
    end

    assert {200, %{"data" => %{"meta" => %{"visible" => false}} = hidden, "meta" => %{"outcome" => "written"}}} =
             post.("less", 3)

    refute Map.has_key?(hidden, "attributes")
    assert {200, %{"data" => ^hidden, "meta" => %{"outcome" => "kept"}}} = post.("less", 4)
    assert {200, %{"data" => ^hidden} = plain} = post.("keep", 4)
    refute Map.has_key?(plain, "meta")
    assert {200, %{"data" => %{"attributes" => %{"n" => 1}}, "meta" => %{"outcome" => "written"}}} = post.("less", 1)

    for path <- ~w(less keep) do
      assert Map.keys(SearchPath.openapi()["paths"]["/model_items/" <> path]["post"]["responses"]) == ["200", "default"]
    end

    assert outcomes(SearchPath.openapi()["paths"]["/model_items/less"]["post"]["responses"]["200"]) == [
             "written",
             "kept"
           ]
  end

  defp outcomes(response) do
    schema = response["content"]["application/vnd.api+json"]["schema"]
    assert "meta" in schema["required"]
    schema["properties"]["meta"]["properties"]["outcome"]["enum"]
  end

  test "the path supplies an argument only once and a link preserves it" do
    c = Roost.Test.DeskSeed.seed(Roost.Test.SqliteRepo)
    request = %{path: "/desk_cases/containing/e", assigns: %{scope: c.admin}}
    assert {200, %{"links" => %{"next" => "/desk_cases/containing/e?" <> _}}} = SearchPath.handle(request)

    assert {200, %{"links" => %{"next" => "/desk_cases/containing/e?" <> _}}} =
             SearchPath.handle(%{request | path: "/desk_cases/containing/%65"})

    assert {422, _} = SearchPath.handle(Map.put(request, :query, %{"filter" => %{"text" => "z"}}))
    params = SearchPath.openapi()["paths"]["/desk_cases/containing/{text}"]["get"]["parameters"]
    assert Enum.any?(params, &(&1["in"] == "path" and &1["name"] == "text"))
    refute Enum.any?(params, &(&1["name"] == "filter[text]"))
  end

  test "a declared input cannot also mean a field filter" do
    assert Roost.JsonApiTest.Refused.api(Roost.Test.Search.Sqlite, "index :search, fields: [:id], filter: [:text]") =~
             "both an argument and a field filter"
  end
end
