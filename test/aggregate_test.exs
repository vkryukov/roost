# sum, min, max and avg over a relationship, on SQLite and PostgreSQL.
for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(RoostAggregateTest, name) do
    use ExUnit.Case, async: false

    import Roost.Expr
    import Roost.Test.Seed, only: [scope: 2]
    alias Roost.Test.Agg.{Bin, Item}

    @moduletag tags
    @repo repo

    # Bin a holds i1 (public, shown), i2 (public, cost masked from users), i3 (private) and i4
    # (public, every value NULL); b is empty; c holds only NULLs; d's costs are all masked from
    # users; e holds one small item. Another tenant's item points at a and must never count.
    setup do
      @repo.delete_all(Item, trusted: true)
      @repo.delete_all(Bin, trusted: true)
      [a, b, cc, d, e] = for n <- ~w(a b c d e), do: @repo.insert!(%Bin{tenant_id: 1, name: n})

      item = fn bin, attrs ->
        @repo.insert!(struct(%Item{tenant_id: 1, bin_id: bin.id, public: true, shown: true}, attrs))
      end

      item.(a,
        n: 1,
        x: 1.5,
        d: Decimal.new("1.25"),
        day: ~D[2026-01-01],
        t: ~T[08:00:00],
        naive: ~N[2026-01-01 08:00:00],
        at: ~U[2026-01-01 08:00:00Z],
        naive_us: ~N[2026-01-01 08:00:00.000001],
        at_us: ~U[2026-01-01 08:00:00.000001Z],
        cost: 10
      )

      item.(a,
        shown: false,
        n: 4,
        x: 2.5,
        d: Decimal.new("2.5"),
        day: ~D[2026-03-01],
        t: ~T[17:30:00],
        naive: ~N[2026-03-01 17:30:00],
        at: ~U[2026-03-01 17:30:00Z],
        naive_us: ~N[2026-03-01 17:30:00.999999],
        at_us: ~U[2026-03-01 17:30:00.999999Z],
        cost: 20
      )

      item.(a,
        public: false,
        n: 7,
        x: 2.0,
        d: Decimal.new("2.25"),
        day: ~D[2026-02-01],
        t: ~T[12:00:00],
        naive: ~N[2026-02-01 12:00:00],
        at: ~U[2026-02-01 12:00:00Z],
        naive_us: ~N[2026-02-01 12:00:00.500000],
        at_us: ~U[2026-02-01 12:00:00.500000Z],
        cost: 30
      )

      item.(a, [])
      item.(cc, [])
      item.(cc, [])
      item.(d, shown: false, cost: 5)
      item.(d, shown: false, cost: 6)
      item.(e, n: 2, cost: 2)
      @repo.insert!(%Item{tenant_id: 2, bin_id: a.id, public: true, shown: true, n: 1000, cost: 1000})

      %{
        a: a,
        b: b,
        c: cc,
        d: d,
        e: e,
        admin: scope(%{id: 0, role: :admin}, 1),
        user: scope(%{id: 1, role: :user}, 1)
      }
    end

    defp load(scope, bin, fields) do
      [row] = Roost.all(@repo, scope, Bin, where: expr(id == ^bin.id), load: fields)
      Map.take(row, fields)
    end

    defp names(scope, opts), do: Roost.all(@repo, scope, Bin, opts) |> Enum.map(& &1.name)

    test "a hidden duplicate poisons the count before distinctness in both plans", c do
      @repo.insert!(%Item{tenant_id: 1, bin_id: c.e.id, public: true, shown: false, cost: 2})

      for limit <- [nil, 10] do
        opts = [order_by: [:name], limit: limit, load: [:costs, :shown_costs, :heavy, :light, :sum_n]]
        [a, b, cc, _, e] = Roost.all(@repo, c.user, Bin, opts)
        assert %{heavy: 4, light: 1, sum_n: 5} = a
        assert b.costs == 0 and cc.costs == 0
        assert e.costs == nil and e.shown_costs == 1
        assert List.last(Roost.all(@repo, c.admin, Bin, opts)).costs == 1
      end

      @repo.update!(Ecto.Changeset.change(c.e, uuid: Ecto.UUID.generate()))
      [item | _] = Roost.all(@repo, c.admin, Item, where: expr(bin_id == ^c.e.id), load: [:bins])
      assert item.bins == 1
    end

    test "one group serves filter, order and loads, with independent masks", c do
      opts = [
        where: expr(sum(items.n) > 0),
        order_by: [desc: :max_n],
        load: [:sum_n, :sum_cost, :avg_cost, :max_n, :sum_d],
        limit: 2
      ]

      assert [_] = Roost.build(c.user, Bin, opts).joins

      assert [
               %{name: "a", sum_n: 5, max_n: 4, sum_cost: nil, avg_cost: nil, sum_d: nil},
               %{name: "e", sum_n: 2, sum_cost: 2, sum_d: nil}
             ] = Roost.all(@repo, c.user, Bin, opts)
    end

    test "the same condition with different bound values needs two groups", c do
      low = 0
      high = 3
      opts = [where: expr(sum(items.n, n > ^low) == 12 and sum(items.n, n > ^high) == 11)]
      assert [_, _] = Roost.build(c.admin, Bin, opts).joins
      assert ["a"] = names(c.admin, opts)
    end

    test "a short parent page and a key lookup agree with grouped reads including loaded abilities", c do
      opts = [order_by: [:name], load: [:sum_n, :sum_cost, :avg_cost, :per_item, can: [:fill]]]
      page = Keyword.put(opts, :limit, 5)
      one = Keyword.put(opts, :where, expr(id == ^c.a.id))
      assert [] = Roost.build(c.user, Bin, page).joins
      assert [] = Roost.build(c.user, Bin, [offset: 96] ++ page).joins
      assert [_, _] = Roost.build(c.user, Bin, [offset: 97] ++ page).joins
      assert [] = Roost.build(c.user, Bin, one).joins
      assert [_, _] = Roost.build(c.user, Bin, opts).joins
      rows = Roost.all(@repo, c.user, Bin, opts)
      assert [%{name: "a", sum_cost: nil, can: %{fill: true}} = a | _] = rows
      assert rows == Roost.all(@repo, c.user, Bin, page)
      assert [a] == Roost.all(@repo, c.user, Bin, one)
      assert [a] == Roost.all(@repo, c.user, Bin, Keyword.put(one, :order_by, [:sum_n]))
      assert Roost.can?(@repo, c.user, Bin, :fill, c.a)
    end

    test "every admitted function and type pair round-trips", c do
      assert load(c.admin, c.a, [:sum_n, :min_n, :max_n, :avg_n, :sum_x, :min_x, :max_x, :avg_x]) == %{
               sum_n: 12,
               min_n: 1,
               max_n: 7,
               avg_n: 4.0,
               sum_x: 6.0,
               min_x: 1.5,
               max_x: 2.5,
               avg_x: 2.0
             }

      decimals = load(c.admin, c.a, [:sum_d, :min_d, :max_d, :avg_d])
      assert Decimal.equal?(decimals.sum_d, 6) and Decimal.equal?(decimals.min_d, "1.25")
      assert Decimal.equal?(decimals.max_d, "2.5") and decimals.avg_d == 2.0

      assert load(c.admin, c.a, [:min_day, :max_day, :min_t, :max_t, :min_naive, :max_naive, :min_at, :max_at]) == %{
               min_day: ~D[2026-01-01],
               max_day: ~D[2026-03-01],
               min_t: ~T[08:00:00],
               max_t: ~T[17:30:00],
               min_naive: ~N[2026-01-01 08:00:00],
               max_naive: ~N[2026-03-01 17:30:00],
               min_at: ~U[2026-01-01 08:00:00Z],
               max_at: ~U[2026-03-01 17:30:00Z]
             }

      assert load(c.admin, c.a, [:min_naive_us, :max_naive_us, :min_at_us, :max_at_us]) == %{
               min_naive_us: ~N[2026-01-01 08:00:00.000001],
               max_naive_us: ~N[2026-03-01 17:30:00.999999],
               min_at_us: ~U[2026-01-01 08:00:00.000001Z],
               max_at_us: ~U[2026-03-01 17:30:00.999999Z]
             }
    end

    test "avg of an integer column is a float", c do
      assert %{avg_n: avg} = load(c.user, c.a, [:avg_n])
      assert avg === 2.5
    end

    test "no related rows, or only NULLs: sum is 0, the others nil", c do
      fields = [:sum_n, :min_n, :max_n, :avg_n, :sum_x]

      for bin <- [c.b, c.c] do
        assert load(c.admin, bin, fields) == %{sum_n: 0, min_n: nil, max_n: nil, avg_n: nil, sum_x: 0.0}
        assert Decimal.equal?(load(c.admin, bin, [:sum_d]).sum_d, 0)
      end
    end

    test "sum and max over one relationship each get their own join", c do
      assert load(c.admin, c.a, [:sum_n, :max_n]) == %{sum_n: 12, max_n: 7}
    end

    test "a caller aggregates only the related rows they may read", c do
      assert load(c.user, c.a, [:sum_n, :min_n, :max_n, :avg_n, :public_sum_n]) ==
               %{sum_n: 5, min_n: 1, max_n: 4, avg_n: 2.5, public_sum_n: 5}
    end

    # Admin over bin a: n is 1, 4 and 7, and 1 and 4 are public.
    for {fun, all, public} <- [sum: {12, 5}, min: {1, 1}, max: {7, 4}, avg: {4.0, 2.5}] do
      @agg {:agg, fun, :items, :n, nil}
      @public {:agg, fun, :items, :n, {:ref, [], :public}}

      test "#{fun} in a filter, a sort and an ensure:, with and without a condition", c do
        for {agg, value} <- [{@agg, unquote(all)}, {@public, unquote(public)}] do
          assert names(c.admin, where: expr(^agg == ^value)) == ["a"]

          sorted = names(c.admin, where: expr(name in ["a", "e"]), order_by: [desc: expr(^agg)])
          assert sorted == if(unquote(fun) == :min, do: ["e", "a"], else: ["a", "e"])

          rename = fn ensure -> Roost.update(@repo, c.admin, Bin, :rename, c.a.id, set: [name: "a"], ensure: ensure) end
          assert {:ok, %Bin{}} = rename.(expr(^agg == ^value))
          assert rename.(expr(^agg != ^value)) == {:error, :ensure_failed}
        end
      end
    end

    test "the empty-set values hold in a filter", c do
      assert names(c.admin, where: expr(sum(items.n) == 0)) |> Enum.sort() == ["b", "c", "d"]

      assert names(c.admin, where: expr(is_nil(max(items.n)) and is_nil(avg(items.n)))) |> Enum.sort() == [
               "b",
               "c",
               "d"
             ]

      assert names(c.admin, where: expr(is_nil(sum(items.n)))) == []
    end

    describe "a masked field" do
      test "one masked contribution makes every function nil; all masked too", c do
        fields = [:sum_cost, :min_cost, :max_cost, :avg_cost]
        assert load(c.user, c.a, fields) == %{sum_cost: nil, min_cost: nil, max_cost: nil, avg_cost: nil}
        assert load(c.user, c.d, fields) == %{sum_cost: nil, min_cost: nil, max_cost: nil, avg_cost: nil}
        assert load(c.user, c.e, fields) == %{sum_cost: 2, min_cost: 2, max_cost: 2, avg_cost: 2.0}
        assert load(c.user, c.b, fields) == %{sum_cost: 0, min_cost: nil, max_cost: nil, avg_cost: nil}
        assert load(c.user, c.c, fields) == %{sum_cost: 0, min_cost: nil, max_cost: nil, avg_cost: nil}
      end

      test "a mask that never shows the field to the caller", c do
        assert load(c.user, c.a, [:sum_d, :max_d, :avg_d]) == %{sum_d: nil, max_d: nil, avg_d: nil}
        assert Decimal.equal?(load(c.user, c.b, [:sum_d]).sum_d, 0)
      end

      test "a privileged caller gets the full value", c do
        assert load(c.admin, c.a, [:sum_cost, :min_cost, :max_cost, :avg_cost]) ==
                 %{sum_cost: 60, min_cost: 10, max_cost: 30, avg_cost: 20.0}

        assert load(c.admin, c.d, [:sum_cost]) == %{sum_cost: 11}
      end

      test "a condition that leaves out the masked rows aggregates the rest", c do
        assert names(c.user, where: expr(sum(items.cost, shown) == 10)) == ["a"]
      end

      test "masked aggregates are nil in a filter and a sort", c do
        for fun <- [:sum, :min, :max, :avg] do
          agg = {:agg, fun, :items, :cost, nil}
          assert names(c.user, where: expr(is_nil(^agg) and name in ["a", "d"])) |> Enum.sort() == ["a", "d"]
          assert names(c.admin, where: expr(is_nil(^agg) and name in ["a", "d"])) == []
          assert names(c.user, where: expr(^agg >= 0 and name in ["a", "d", "e"])) == ["e"]

          # nil sorts apart from every value, on both databases: e is never between a and d.
          sorted = names(c.user, where: expr(name in ["a", "d", "e"]), order_by: [asc: expr(^agg), asc: :name])
          assert sorted in [["a", "d", "e"], ["e", "a", "d"]]
          sorted = names(c.admin, where: expr(name in ["a", "d", "e"]), order_by: [asc: expr(^agg), asc: :name])
          assert sorted == ["e", "d", "a"]

          # Empty and all-NULL bins keep the table's values under a mask.
          empty = if fun == :sum, do: expr(^agg == 0), else: expr(is_nil(^agg))

          assert names(c.user, where: expr(^empty and name in ["b", "c"])) == ["b", "c"]
        end
      end

      test "inside a rule the aggregate is trusted: every row of the tenant, unmasked", c do
        # 10 + 20 + 30 for bin a: the user cannot read the private row nor see a masked cost,
        # and the other tenant's 1000 never counts.
        assert {:ok, _} = Roost.update(@repo, c.user, Bin, :fill, c.a.id, set: [name: "a"])
        assert Roost.update(@repo, c.user, Bin, :fill, c.d.id, set: [name: "d"]) == {:error, :not_found}
      end
    end

    test "another tenant's rows never contribute", c do
      assert load(c.admin, c.a, [:max_n, :max_cost]) == %{max_n: 7, max_cost: 30}
      other = scope(%{id: 0, role: :admin}, 2)
      assert Roost.all(@repo, other, Bin) == []
    end

    test "a guarded update whose where: uses an aggregate takes the EXISTS path", c do
      rename = fn where -> Roost.update(@repo, c.admin, Bin, :rename, c.a.id, where: where, set: [name: "renamed"]) end
      assert rename.(expr(sum(items.n) == 13)) == {:error, :not_found}
      assert {:ok, %Bin{name: "renamed"}} = rename.(expr(sum(items.n) == 12 and avg(items.cost) == 20.0))
    end
  end
end

defmodule RoostAggregateTest.Declarations do
  use ExUnit.Case, async: true
  import Roost.Expr

  test "aggregates print back as source" do
    assert Roost.Expr.format(expr(sum(items.n, public) + max(items.n) > avg(items.x))) ==
             "sum(items.n, public) + max(items.n) > avg(items.x)"

    assert Roost.Expr.format(Roost.Schema.derived(Roost.Test.Agg.Bin, :min_day).expr) == "min(items.day)"
  end

  test "the checker follows dependencies even when a branch folds away" do
    alias Roost.Test.Model.Parent
    alias Roost.Test.Agg.Bin

    for {schema, e, why} <- [
          {Parent, expr(sum(items.rate)), ~r/hide rule/},
          {Bin, expr(sum(items.skipped)), ~r/hide rule/},
          {Bin, expr(sum(items.bins)), ~r/relationship/},
          {Parent, expr(count_distinct(items.family)), ~r/relationship/},
          {Parent, expr(max(items.over?)), ~r/arguments/},
          {Parent, expr(count_distinct(items.x)), ~r/count_distinct takes/},
          {Parent, expr(count_distinct(items.d)), ~r/count_distinct takes/}
        ] do
      assert_raise ArgumentError, why, fn -> Roost.Check.run(schema, e, :load, "test") end
    end
  end

  test "an aggregate takes relationship.field" do
    assert_raise ArgumentError, ~r/takes relationship.field/, fn ->
      Code.eval_string("import Roost.Expr; expr(sum(items))")
    end
  end

  test "Kernel.max over a bound variable stays Elixir in set:" do
    row = %{a: 3}
    ast = Code.string_to_quoted!("max(row.a, 2)")
    assert Roost.Expr.declared_value(ast, __ENV__) |> Code.eval_quoted(row: row) |> elem(0) == 3
  end

  for {{expression, message}, i} <-
        Enum.with_index([
          {"sum(items.nope)", "sum(items.nope): ITEM has no field nope"},
          {"sum(items.big?)", "sum(items.big?): sum takes a field of type integer, float, decimal, not :boolean"},
          {"sum(items.day)", "sum(items.day): sum takes a field of type integer, float, decimal, not :date"},
          {"avg(items.name)", "avg(items.name): avg takes a field of type integer, float, decimal, not :string"},
          {"max(items.flag)", "max(items.flag): max takes a field of type integer, float, decimal, date"}
        ]) do
    test "#{expression} fails at compile time" do
      source = """
      defmodule Roost.Test.Agg.Broken#{unquote(i)}.Item do
        use Roost.Schema
        schema "broken_items" do
          field :name, :string
          field :day, :date
          field :flag, :boolean
          field :bin_id, :integer
          derive :big?, :boolean, name == "big"
        end
      end

      defmodule Roost.Test.Agg.Broken#{unquote(i)} do
        use Roost.Schema
        schema "broken_bins" do
          has_many :items, Roost.Test.Agg.Broken#{unquote(i)}.Item, foreign_key: :bin_id
          derive :total, :integer, #{unquote(expression)}
        end
      end
      """

      # @after_verify runs in the compiler's checker, which takes the compiling process down.
      {pid, ref} = spawn_monitor(fn -> Code.compile_string(source) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, {%ArgumentError{message: message}, _}}, 5_000
      expected = String.replace(unquote(message), "ITEM", "Roost.Test.Agg.Broken#{unquote(i)}.Item")
      assert message =~ "derive total: " <> expected
    end
  end
end
