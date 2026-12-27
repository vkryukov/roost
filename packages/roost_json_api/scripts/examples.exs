# Load the same declarations as the HTTP tests, without running ExUnit or starting PostgreSQL.
ExUnit.start(autorun: false)
{:ok, modules, _} = Kernel.ParallelCompiler.compile(Path.wildcard("test/*_test.exs"), return_diagnostics: true)
apis = Enum.filter(modules, &function_exported?(&1, :__roost_api__, 1))
documents = Map.new(apis, &{inspect(&1), &1.openapi()})
inputs = for api <- apis, route <- Roost.JsonApi.routes(api), do: Roost.Json.input(route.op)

alias Roost.Test.{Agg.Bin, DeskSeed, Migration, SqliteRepo}
alias Roost.JsonApiTest.{Actions, Desk, Expressions, SearchPath}
{:ok, _} = SqliteRepo.start_link(database: ":memory:", pool_size: 1, log: false)
Ecto.Migrator.up(SqliteRepo, 1, Migration, log: false)
c = DeskSeed.seed(SqliteRepo)
SqliteRepo.insert!(%Bin{tenant_id: 1, name: "empty"})

check = fn api, path, scope, attrs, expected ->
  method = if attrs, do: "post", else: "get"

  search = String.contains?(path, "/search") and expected == 200
  uri = String.replace(path, "{id}", to_string(c.c1.id)) <> if(search, do: "?filter[text]=re", else: "")
  action = String.starts_with?(path, "/actions")
  type = if action, do: "application/json", else: "application/vnd.api+json"
  data = if action, do: attrs, else: %{"attributes" => attrs}

  conn =
    Plug.Test.conn(method, uri, attrs && JSON.encode!(%{"data" => data}))
    |> Plug.Conn.put_req_header("content-type", type)
    |> Plug.Conn.assign(:scope, scope)
    |> api.call([])

  ^expected = conn.status
  [media] = Plug.Conn.get_resp_header(conn, "content-type")
  response = if expected >= 400, do: "default", else: to_string(expected)
  [inspect(api), path, method, response, media, JSON.decode!(conn.resp_body)]
end

owner = %{actor: %{admin: true, level: 1, parent_id: nil}, tenant: 1}
attrs = %{"code" => 7, "n" => 3, "k" => 1}

cases =
  [
    check.(SearchPath, "/model_items", owner, attrs, 201),
    check.(SearchPath, "/model_items", owner, attrs, 200),
    check.(SearchPath, "/model_items/less", owner, %{"code" => 7, "n" => 2}, 200),
    check.(SearchPath, "/model_items/less", put_in(owner.actor.admin, false), %{"code" => 7, "n" => 4}, 200),
    check.(SearchPath, "/model_items/keep", put_in(owner.actor.admin, false), %{"code" => 7, "n" => 4}, 200),
    check.(Desk.Api, "/desk_cases", c.admin, nil, 200),
    check.(Desk.Api, "/desk_cases/search", c.agent, nil, 200),
    check.(Desk.Api, "/desk_cases/search", c.agent, nil, 422),
    check.(Desk.Api, "/desk_cases/search/{id}", c.agent, nil, 200),
    check.(Desk.Api, "/desk_cases/{id}", c.agent, nil, 200),
    check.(Desk.Api, "/desk_cases", c.agent, %{"subject" => "New case"}, 201),
    check.(Desk.Api, "/desk_cases", c.agent, %{"subject" => "x"}, 422),
    check.(Expressions.Api.Sqlite, "/agg_bins", c.admin, nil, 200),
    check.(Actions.Api.Sqlite, "/actions/price", nil, [], 400)
  ] ++
    for name <- ~w(price today stamp day_counts total ready),
        do: check.(Actions.Api.Sqlite, "/actions/#{name}", nil, %{}, 201)

[file] = System.argv()
File.write!(file, JSON.encode!(%{documents: documents, inputs: inputs, cases: cases}))
