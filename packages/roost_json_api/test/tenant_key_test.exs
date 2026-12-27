defmodule Roost.JsonApiTest.TenantKey.Settings do
  use Roost.Schema, id: :id, tenant: :id

  schema "reps" do
    field(:name, :string)
  end

  permit :read, true
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.JsonApiTest.TenantKey.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.JsonApiTest.TenantKey.Settings

    read :settings, Settings
  end

  defmodule Module.concat(Roost.JsonApiTest.TenantKey.Api, name) do
    use Roost.JsonApi,
      domain: Module.concat(Roost.JsonApiTest.TenantKey.Domain, name),
      scope: & &1.scope

    index :settings, fields: [:name], filter: [:id]
  end

  defmodule Module.concat(Roost.JsonApiTest.TenantKey, name) do
    use ExUnit.Case, async: false
    alias Roost.JsonApiTest.TenantKey.Settings

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.JsonApiTest.TenantKey.Domain, name)
    @api Module.concat(Roost.JsonApiTest.TenantKey.Api, name)

    test "a tenant's settings use its own key for pages and JSON:API resources" do
      {:error, :checked} =
        @repo.transact(fn ->
          own = @repo.insert!(%Settings{name: "ours"}, trusted: true)
          other = @repo.insert!(%Settings{name: "theirs"}, trusted: true)
          scope = %{tenant: own.id}

          assert %Roost.Page{entries: [%Settings{id: id}], after: nil} = @domain.settings(scope, page: [limit: 1])
          assert id == own.id

          resource = Roost.manifest(@domain).schemas[Settings]
          assert resource.primary_key == [:id]
          assert resource.tenant == :id
          assert Enum.any?(resource.fields, &(&1.name == :id and &1.type == :id))
          assert Roost.Manifest.pageable?(resource, :id, :sort)

          request = %{method: "GET", path: "/reps", scope: scope}
          assert {200, %{"data" => [row], "links" => %{"next" => nil}}} = @api.handle(request)
          assert row == %{"id" => to_string(own.id), "type" => "reps", "attributes" => %{"name" => "ours"}}

          query = %{"filter" => %{"id" => to_string(other.id)}}
          assert {200, %{"data" => []}} = @api.handle(Map.put(request, :query, query))

          @repo.rollback(:checked)
        end)
    end
  end
end
