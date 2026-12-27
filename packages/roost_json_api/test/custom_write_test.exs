# A defoperation with on: over HTTP.
defmodule Roost.JsonApiTest.CustomWrite.Case do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:subject, :string)
    field(:status, Ecto.Enum, values: [:open, :closed], default: :open)
    field(:priority, Ecto.Enum, values: [:low, :normal, :high, :urgent], default: :normal)
    field(:version, :integer, default: 1)
    field(:agent_id, :integer)
    timestamps()
  end

  permit [:read, :adjust, :discard, :renumber, :hand_off], actor.role == :admin
  permit [:read, :hand_off], actor.role == :agent and agent_id == actor.id
end

defmodule Roost.JsonApiTest.CustomWrite.Exposed do
  use Roost.Domain, repo: Roost.Test.SqliteRepo

  defoperation untyped(_scope, t, _args), on: Roost.JsonApiTest.CustomWrite.Case, allow: true, ability: :adjust do
    Roost.update(t, [])
  end

  defoperation typed(_scope, _t, _args),
    on: Roost.JsonApiTest.CustomWrite.Case,
    allow: true,
    ability: :adjust,
    returns: :integer do
    {:ok, 1}
  end
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.JsonApiTest.CustomWrite.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.JsonApiTest.CustomWrite.Case

    defoperation adjust(_scope, t, _args),
      on: Case,
      allow: true,
      where: priority != :urgent and version >= arg.min_version,
      args: [min_version: [type: :integer, default: 0]],
      returns: Case do
      Roost.update(t, where: expr(status == :open), set: [version: expr(version + 1)])
    end

    defoperation discard(_scope, t, _args),
      on: Case,
      kind: :delete,
      allow: true,
      where: priority != :urgent,
      returns: Case do
      Roost.delete(t, where: expr(status == :open))
    end

    defoperation hand_off(_scope, t, args), on: Case, allow: true, args: [to: :integer], returns: Case do
      Roost.update(t, set: [agent_id: args.to])
    end

    defoperation renumber(_scope, t, _args), on: Case, allow: true, returns: :integer do
      with {:ok, row} <- Roost.update(t, set: [version: expr(version + 1)]), do: {:ok, row.version}
    end
  end

  defmodule Module.concat(Roost.JsonApiTest.CustomWrite.Api, name) do
    use Roost.JsonApi, domain: Module.concat(Roost.JsonApiTest.CustomWrite.Domain, name), scope: &Function.identity/1
    patch :adjust, fields: [:id, :version], route: "/:id/adjust"
    patch :hand_off, fields: [:id, :agent_id], route: "/:id/hand_off"
    delete :discard
    route :patch, "/desk_cases/:id/renumber", :renumber
  end

  defmodule Module.concat(Roost.JsonApiTest.CustomWrite, name) do
    use ExUnit.Case, async: false

    @moduletag tags
    @repo repo
    @api Module.concat(Roost.JsonApiTest.CustomWrite.Api, name)

    setup do
      c = Roost.Test.DeskSeed.seed(@repo)
      scope = fn id, role -> %{actor: %{id: id, role: role}, tenant: 1} end
      Map.merge(c, %{admin: scope.(0, :admin), ada_scope: scope.(c.ada.id, :agent)})
    end

    test "over HTTP: a resource, the marker, the acknowledgement and a plain value", c do
      patch = fn path, scope, attrs ->
        @api.handle(%{method: "PATCH", path: path, conn: scope, body: %{"data" => %{"attributes" => attrs}}})
      end

      plain = fn path -> @api.handle(%{method: "PATCH", path: path, conn: c.admin}) end

      doc = @api.openapi()
      schemas = doc["components"]["schemas"]

      assert {200, %{"data" => %{"type" => "desk_cases", "attributes" => %{"version" => 2}}}} =
               patch.("/desk_cases/#{c.c1.id}/adjust", c.admin, %{})

      assert schemas["Adjust"]["properties"]["attributes"]["properties"]["version"] == %{"type" => ["integer", "null"]}
      assert doc["paths"]["/desk_cases/{id}/adjust"]["patch"]

      # Ada hands her case to Ben and can no longer read it.
      assert {200, %{"data" => data}} = patch.("/desk_cases/#{c.c1.id}/hand_off", c.ada_scope, %{"to" => c.ben.id})
      assert data == %{"type" => "desk_cases", "id" => to_string(c.c1.id), "meta" => %{"visible" => false}}

      assert {200, %{"data" => %{"meta" => %{"deleted" => true}}}} =
               @api.handle(%{method: "DELETE", path: "/desk_cases/#{c.c2.id}", conn: c.admin})

      assert {200, 2} = plain.("/desk_cases/#{c.c3.id}/renumber")
      assert schemas["Renumber"] == %{"type" => "integer"}
      envelope = doc["paths"]["/desk_cases/{id}/renumber"]["patch"]["responses"]["200"]["content"]
      assert envelope["application/json"]["schema"] == %{"$ref" => "#/components/schemas/Renumber"}
      assert [%{"name" => "id", "in" => "path"}] = doc["paths"]["/desk_cases/{id}/renumber"]["patch"]["parameters"]

      assert {404, _} = plain.("/desk_cases/#{c.c5.id}/renumber")
    end

    test "a nonportable guard argument returns a field error", c do
      request = %{
        method: "PATCH",
        path: "/desk_cases/#{c.c1.id}/adjust",
        conn: c.admin,
        body: %{"data" => %{"attributes" => %{"min_version" => 9_223_372_036_854_775_808}}}
      }

      assert {422,
              %{
                "errors" => [
                  %{
                    "status" => "422",
                    "source" => %{"pointer" => "/data/attributes/min_version"},
                    "detail" => "is invalid"
                  }
                ]
              }} = @api.handle(request)

      request = put_in(request.body["data"]["attributes"]["min_version"], 1)
      assert {200, %{"data" => %{"attributes" => %{"version" => 2}}}} = @api.handle(request)
    end
  end
end

defmodule Roost.JsonApiTest.CustomWrite.Declarations do
  use ExUnit.Case, async: true
  alias Roost.JsonApiTest.Refused

  test "the word has to fit what the operation returns" do
    refused = &Refused.api(Roost.JsonApiTest.CustomWrite.Exposed, &1)
    assert refused.("patch :untyped, fields: [:id]") =~ "patch untyped: needs returns:"
    assert refused.(~s|route :patch, "/x/:id", :untyped|) =~ "route untyped: needs returns:"
    assert refused.("patch :typed") =~ "it returns no row of a schema; serve it with route"
    assert refused.(~s|route :patch, "/x", :typed|) =~ "its path needs :id"

    refused = &Refused.api(Roost.JsonApiTest.CustomWrite.Domain.Sqlite, &1)
    assert refused.(~s|route :patch, "/x/:id", :adjust|) =~ "it returns a row; serve it with patch"
    assert refused.("patch :discard") =~ "serve this operation with delete"
  end
end
