for {repo, name, tags} <- [{Roost.Test.SqliteRepo, Sqlite, []}, {Roost.Test.PgRepo, Postgres, [postgres: true]}] do
  defmodule Module.concat(Roost.JsonApiTest.Expressions.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.Test.Agg.Bin
    read :bins, Bin, order_by: [:name]
    read :named, Bin, by: :name
    read :priced, Bin, load: [adjusted: [by: 5]]
    read :items, Roost.Test.Agg.Item
    read :keyless, Roost.Test.Agg.Keyless
    read :pairs, Roost.Test.Agg.Pair
    read :by_n, Roost.Test.Agg.Keyless, by: :n
    read :report, Bin, where: recommended?
    read :ranked, Bin, order_by: [desc: :avg_x]
  end

  defmodule Module.concat(Roost.JsonApiTest.Expressions.Api, name) do
    use Roost.JsonApi,
      domain: Module.concat(Roost.JsonApiTest.Expressions.Domain, name),
      scope: fn request -> request.assigns.scope end

    index :bins,
      fields: [:id, :name, :avg_x, :sum_d, :avg_d, :portion, :recommended?],
      filter: [:portion, :name, :id],
      sort: [:portion, :name]

    get :named, fields: [:id]
    index :priced, route: "/priced", fields: [:id, :adjusted], filter: [:name]
    index :items, fields: [:id, :at, :naive, :t], filter: [:at, :naive, :t], sort: [:at, :naive, :t]
  end

  defmodule Module.concat(Roost.JsonApiTest.Expressions, name) do
    use ExUnit.Case, async: false
    alias Roost.Test.Agg.{Bin, Item}
    @moduletag tags
    @repo repo
    @api Module.concat(Roost.JsonApiTest.Expressions.Api, name)
    @domain Module.concat(Roost.JsonApiTest.Expressions.Domain, name)

    setup do
      @repo.delete_all(Item, trusted: true)
      @repo.delete_all(Bin, trusted: true)
      full = @repo.insert!(%Bin{tenant_id: 1, name: "a"})
      @repo.insert!(%Bin{tenant_id: 1, name: "b"})
      @repo.insert!(%Item{tenant_id: 1, bin_id: full.id, public: true, x: 1.5, d: Decimal.new(2)})
      :ok
    end

    defp get(query, role \\ :admin, path \\ "/agg_bins") do
      @api.handle(%{method: "GET", path: path, query: query, assigns: %{scope: %{actor: %{role: role}, tenant: 1}}})
    end

    test "a ratio is a page key and filter, a report is displayable, and numeric results can be null" do
      assert {200, %{"data" => [%{"attributes" => full}]}} =
               get(%{"filter" => %{"portion" => "100"}, "sort" => "-portion"})

      assert full["avg_x"] == 1.5 and full["recommended?"]
      assert Decimal.equal?(Decimal.new(full["sum_d"]), 2)

      assert {200, %{"data" => [%{"attributes" => empty}, %{"attributes" => masked}]}} =
               get(%{"sort" => "portion"}, :user)

      assert Map.fetch!(empty, "avg_x") == nil
      assert Map.fetch!(masked, "sum_d") == nil
      assert Map.fetch!(masked, "avg_d") == nil
      types = @api.openapi()["components"]["schemas"]["Bins"]["properties"]["attributes"]["properties"]
      assert types["avg_x"]["type"] == ["number", "null"]
      assert types["sum_d"]["type"] == ["string", "null"]
      assert types["sum_d"]["format"] == "decimal"
    end

    test "a field can use the arguments supplied by the operation" do
      assert {200, %{"data" => [%{"attributes" => %{"adjusted" => 5}}]}} =
               get(%{"filter" => %{"name" => "b"}}, :admin, "/agg_bins/priced")
    end

    test "both declared and optional ordering must keep private fields out of cursors" do
      assert Roost.JsonApiTest.Refused.api(@domain, "index :bins, fields: [:id]") =~ "cursor includes name"

      assert Roost.JsonApiTest.Refused.api(@domain, "index :bins, fields: [:name], sort: [:portion]") =~
               "cursor includes portion"
    end

    test "a page cannot depend on an aggregate through a read, a default or an allowlist" do
      for {source, error} <- [
            {"index :report", "order-sensitive"},
            {"index :priced, sort: [:adjusted]", "loaded with arguments"},
            {"index :priced, filter: [:adjusted]", "loaded with arguments"},
            {"index :bins, filter: [:adjusted]", "requires arguments"},
            {"index :bins, sort: [:adjusted]", "requires arguments"},
            {"index :bins, fields: [:adjusted]", "requires arguments"},
            {"index :ranked", "sort a page by avg_x"},
            {"index :bins, sort: [:recommended?]", "sort a page by recommended?"},
            {"index :bins, filter: [:sum_x]", "filter a page by sum_x"},
            {"index :bins, filter: [:sum_d]", "filter a page by sum_d"}
          ] do
        assert Roost.JsonApiTest.Refused.api(@domain, source) =~ error
      end

      assert {400, _} = get(%{"filter" => %{"avg_x" => "1.5"}})
      assert {400, _} = get(%{"sort" => "recommended?"})
    end

    test "a resource needs one ID, even when the route looks it up by another field" do
      for {word, op} <- [index: :keyless, index: :pairs, get: :by_n] do
        assert Roost.JsonApiTest.Refused.api(@domain, "#{word} #{inspect(op)}, fields: [:n]") =~ "one primary key"
      end
    end

    test "lossy clock inputs cannot select a different second" do
      @repo.insert!(%Item{
        tenant_id: 1,
        at: ~U[2026-01-02 10:11:12Z],
        t: ~T[10:11:12],
        naive: ~N[2026-01-02 10:11:12]
      })

      for {field, second, suffix} <- [
            {:at, "2026-01-02T10:11:12", "Z"},
            {:naive, "2026-01-02T10:11:12", ""},
            {:t, "10:11:12", ""}
          ] do
        name = Atom.to_string(field)
        filter = fn v -> get(%{"filter" => %{name => v}}, :admin, "/agg_items") end

        resume = fn v ->
          cursor = [v, 1] |> JSON.encode!() |> Base.url_encode64(padding: false)
          get(%{"sort" => name, "page" => %{"after" => cursor}}, :admin, "/agg_items")
        end

        exact = second <> ".000" <> suffix
        fractional = second <> ".000001" <> suffix
        assert {200, %{"data" => [_]}} = filter.(exact)
        assert {400, _} = filter.(fractional)
        assert {200, _} = resume.(exact)
        assert {400, _} = resume.(fractional)
      end
    end

    test "invalid filter and cursor values are 400, invalid keys are misses" do
      nul = "a" <> <<0>>
      cursor = [nul, 1] |> JSON.encode!() |> Base.url_encode64(padding: false)
      assert {400, _} = get(%{"filter" => %{"name" => nul}})
      assert {400, _} = get(%{"filter" => %{"id" => "9223372036854775808"}})
      assert {400, _} = get(%{"page" => %{"after" => cursor}})
      bad_key = ["a", nil] |> JSON.encode!() |> Base.url_encode64(padding: false)
      assert {400, _} = get(%{"page" => %{"after" => bad_key}})
      assert {404, _} = get(%{}, :admin, ["agg_bins", nul])
    end
  end
end
