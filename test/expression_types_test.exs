defmodule Roost.ExpressionTypesTest.ApproximateJoin do
  use Ecto.Schema

  schema "links" do
    field(:parent, :float)
    field(:tag, :integer)
  end
end

defmodule Roost.ExpressionTypesTest.Declarations do
  use ExUnit.Case, async: false
  alias Roost.Test.CompileError

  @columns """
  use Roost.Schema
  schema "example" do
    field :n, :integer
    field :s, :string
    field :at, :utc_datetime
    field :naive, :naive_datetime
    field :day, :date
    field :flag, :boolean
    has_many :items, Roost.Test.Agg.Item, foreign_key: :bin_id
  """

  test "an ill-typed rule never reaches the adapter, even under not or after true" do
    for condition <- [
          "not (day == n)",
          "n == s",
          "day == at",
          "at == naive",
          "true or n == s",
          "expr(cond do true -> true; flag -> n == day; true -> true end)"
        ] do
      message = CompileError.message(@columns <> "end\nforbid :read, " <> condition)
      assert message =~ "cannot compare", "#{condition}: #{message}"
      assert message =~ "forbid"
    end
  end

  test "a declared result cannot narrow or reinterpret its expression" do
    for {type, expr} <- [{:integer, "n / 2"}, {:integer, "4 / 2"}, {:date, "at"}, {:integer, "n * 0.5"}] do
      assert CompileError.message(@columns <> "derive :bad, #{inspect(type)}, #{expr}\nend") =~
               "expected #{inspect(type)}"
    end
  end

  test "an aggregate cannot join on approximate keys, even for count" do
    code =
      String.replace(@columns, "field :n, :integer", "field :n, :float")
      |> String.replace("foreign_key:", "references: :n, foreign_key:")

    assert CompileError.message(code <> "derive :number, :integer, count(items)\nend") =~ "exact key"
  end

  test "both sides of a join are exact even when a standalone read cannot see the other end" do
    assert CompileError.message("""
           use Roost.Schema
           schema "parents" do
             has_many :children, Roost.Test.Agg.Item, foreign_key: :n
           end
           """) =~ "as :id or give it a local association"

    assert CompileError.message("""
           use Roost.Schema
           schema "parents" do
             field :code,:float
             many_to_many :tags, Roost.Test.Agg.Item,join_through: "links",join_keys: [parent: :code, tag: :id]
           end
           """) =~ "exact key"
  end

  test "join keys in an Ecto join schema must match their endpoints" do
    assert CompileError.message("""
           use Roost.Schema
           schema "parents" do
             many_to_many :tags, Roost.Test.Agg.Item,
               join_through: Roost.ExpressionTypesTest.ApproximateJoin, join_keys: [parent: :id, tag: :id]
           end
           """) =~ "exact key"
  end

  test "even a skipped arm must be a valid member of the enum it meets" do
    assert CompileError.domain("read :list, Roost.Test.Agg.Bin, where: stage == if(true, do: :live, else: :typo)") =~
             "is not a value of the enum"
  end

  test "an array argument supplies the comparison type even with no elements" do
    assert CompileError.domain("""
           update :rename, Roost.Test.Agg.Bin, set: [name: "ok"],
             where: if(true, do: "ok", else: ^<<255>>) in arg.names,
             args: [names: {:array, :string}]
           """) =~ "invalid value for :string"

    import Roost.Expr
    e = expr(if(true, do: "ok", else: ^<<255>>) in arg.names)

    for names <- [nil, [], ["ok"]] do
      assert_raise ArgumentError, ~r/invalid value for :string/, fn ->
        Roost.Check.run(Roost.Test.Agg.Bin, e, :read, "list",
          scope: %{},
          args: %{names: names},
          specs: [names: %{type: {:array, :string}}]
        )
      end
    end
  end

  test "an empty array still rejects a row operand of the wrong type" do
    import Roost.Expr
    alias Roost.Test.Agg.Item
    specs = Roost.Args.specs(names: {:array, :string})

    for names <- [nil, []] do
      args = Roost.Args.cast!(specs, [names: names], "names")

      assert_raise ArgumentError, ~r/cannot compare :integer with :string/, fn ->
        Roost.Check.run(Item, expr(n in arg.names), :read, "list", scope: %{}, args: args, specs: specs)
      end
    end
  end

  test "an ID stays exact as a scalar, an array member and a derived result" do
    import Roost.Expr
    alias Roost.Test.Agg.Item

    assert CompileError.domain("""
           update :edit, Roost.Test.Agg.Item, set: [n: 1], where: x in arg.ids, args: [ids: {:array, :id}]
           """) =~ "cannot compare :float with :id"

    assert CompileError.message(@columns <> "derive :key, :id, n\nend\npermit :read, key == 1.0") =~
             "cannot compare :id with :float"

    id = 9_007_199_254_740_993
    specs = Roost.Args.specs(ids: {:array, :id}, one: :id)

    for ids <- [[], [id]] do
      args = Roost.Args.cast!(specs, [ids: ids, one: id], "keys")
      check = fn e -> Roost.Check.run(Item, e, :read, "keys", scope: %{}, args: args, specs: specs) end

      for e <- [expr(9_007_199_254_740_992.0 in arg.ids), expr(9_007_199_254_740_992.0 == arg.one), expr(x in arg.ids)] do
        assert_raise ArgumentError, ~r/cannot compare :float with :id/, fn -> check.(e) end
      end

      for e <- [expr(id in arg.ids), expr(n in arg.ids), expr(id * 0.5 > 0), expr(if(public, do: id, else: 0.5) > 0)] do
        assert check.(e).type == :boolean
      end
    end
  end

  test "look through aggregate filters, conditions, masks and unreachable arms" do
    for rule <- [
          "permit :read, score",
          "hide :s, unless: score",
          "permit :read, true or score",
          "forbid :read, is_nil(score)",
          "permit :read, if(score, do: true, else: true)",
          "permit :read, count(items, bin.recommended?) > 0"
        ] do
      message = CompileError.message(@columns <> "derive :score, :boolean, avg(items.x) >= 4\nend\n" <> rule)
      assert message =~ "order-sensitive", "#{rule}: #{message}"
    end
  end

  test "overflow in a folded value or promotion reports its origin without the supplied value" do
    import Roost.Expr
    huge = Integer.pow(10, 400)

    for e <- [expr(x < ^1.0e308 * 10), expr(x < ^huge)] do
      error =
        assert_raise ArgumentError, fn ->
          Roost.query(%{actor: %{role: :admin}, tenant: 1}, Roost.Test.Agg.Item, where: e)
        end

      assert error.message =~ "Roost.Test.Agg.Item"
      assert error.message =~ "out of range"
      refute error.message =~ "1.0e308"
      refute error.message =~ Integer.to_string(huge)
    end
  end

  test "an unsupported destination explains how to write the value" do
    assert CompileError.domain("update :edit, Roost.Test.Agg.Item, set: [d: d]") =~
             "set: cannot assign :decimal. Use accept: or a changeset on a declared update"

    assert CompileError.message(@columns <> "field :price, :decimal\nderive :amount, :decimal, price\nend") =~
             "derive amount: cannot derive :decimal from this expression"
  end

  test "set, transitions and typed arguments are checked even without rows" do
    for {body, expected} <- [
          {"update :edit, Item, set: [n: 1.5]", "expected :integer"},
          {~S(update :edit, Item, set: [n: "1"]), "expected :integer"},
          {"update :edit, Item, set: [n: x]", "expected :integer"},
          {"update :edit, Item, set: [n: n / cost]", "expected :integer"},
          {"update :edit, Item, set: [day: at]", "expected :date"},
          {"update :edit, Item, set: [at: naive]", "expected :utc_datetime"},
          {"update :edit, Item, set: [n: 1], where: n in arg.limit, args: [limit: :integer]", "requires a list"},
          {"update :edit, Item, set: [n: 1], where: n in arg.ns, args: [ns: {:array, :string}]", "cannot compare"},
          {"read :find, Item, by: :d", "find: by: expected an exact key"},
          {~S(transition :edit, Item, :n, from: [1, "2"], to: 3), "edit: from: cannot compare"},
          {~S(transition :edit, Item, :n, from: "2", to: 3, where: public), "edit: from/where: cannot compare"},
          {"transition :edit, Item, :n, from: [1, 2], to: :done", "expected :integer"},
          {"transition :edit, Item, :n, from: 1, to: nil", "cannot be nil"},
          {"update :rename, Bin, set: [name: name], where: recommended?", "order-sensitive"},
          {"update :rename, Bin, set: [name: name], ensure: avg_d > 1", "order-sensitive"}
        ] do
      message = CompileError.domain("alias Roost.Test.Agg.{Bin, Item}\n" <> body)
      assert message =~ expected, "#{body}: #{message}"
    end
  end
end

defmodule Roost.ExpressionTypesTest.Input do
  def cast(data, params), do: Ecto.Changeset.cast(data, params, [:x, :d])
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.ExpressionTypesTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.Test.Agg.{Bin, Item}
    read :keyless, Roost.Test.Agg.Keyless
    read :pairs, Roost.Test.Agg.Pair
    read :report, Bin, where: recommended?, load: [:avg_x, :filtered]
    read :ranked, Bin, order_by: [desc: :avg_x]
    read :bins, Bin, order_by: [:portion]
    transition :divide, Item, :x, from: 2.0, to: expr(n / cost), ability: :edit
    transition :present, Item, :x, from: 2.0, to: n / cost, where: not is_nil(n / cost), ability: :edit
    update :edit, Item, accept: [:x, :d]
    update :custom, Item, ability: :edit, changeset: &Roost.ExpressionTypesTest.Input.cast/2
    update :match, Item, ability: :edit, args: [xs: {:array, :float}], where: n in arg.xs, set: [x: n / cost]
  end

  defmodule Module.concat(Roost.ExpressionTypesTest, name) do
    use ExUnit.Case, async: false
    alias Roost.Test.Agg.{Bin, Item}
    import Roost.Expr
    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.ExpressionTypesTest.Domain, name)
    @scope %{actor: %{role: :admin}, tenant: 1}

    setup do
      @repo.delete_all(Item, trusted: true)
      @repo.delete_all(Bin, trusted: true)
      [full, empty] = for name <- ~w(full empty), do: @repo.insert!(%Bin{tenant_id: 1, name: name})

      [a, b] =
        for {n, cost, public} <- [{2, 0, false}, {3, 2, true}],
            do:
              @repo.insert!(%Item{
                tenant_id: 1,
                bin_id: full.id,
                n: n,
                cost: cost,
                x: 2.0,
                public: public,
                d: Decimal.new(n)
              })

      %{a: a, b: b, full: full, empty: empty}
    end

    defp ids(schema, where), do: Enum.map(Roost.all(@repo, @scope, schema, where: where), & &1.id)

    test "operands are promoted before division, and zero gives missing evidence under D2", c do
      assert [%{ratio: nil, half: 1.0}, %{ratio: 1.5, half: 1.5}] =
               Roost.all(@repo, @scope, Item, order_by: [:id], load: [:ratio, :half])

      assert ids(Item, expr(n / x == 1.5 and n * 0.5 == 1.5 and n in [3.0, 4])) == [c.b.id]
      assert ids(Item, expr(n / cost != 1)) == [c.b.id]
      assert ids(Item, expr(not (n / cost == 1))) |> Enum.sort() == [c.a.id, c.b.id]
      assert ids(Item, expr(not (n / cost != 1))) == [c.a.id]
      assert ids(Item, expr(is_nil(2 / 0.0) and is_nil(n / 0) and 5 / 2 == 2.5 and ^(-5) / 2 == -2.5)) |> length() == 2
      assert ids(Item, expr(is_nil(n / (x - 2)))) |> length() == 2
      assert ids(Item, expr(coalesce(n / cost, 0) == 0)) == [c.a.id]
      assert ids(Item, expr(if(public, do: n, else: 2.5) > 2.5)) == [c.b.id]
      assert ids(Bin, expr(per_item == 2.5 and inverse == 1.4)) == [c.full.id]
      assert ids(Bin, expr(is_nil(per_item) and is_nil(inverse))) == [c.empty.id]
    end

    test "float filters keep the column index and use list membership" do
      {sql, params} = @repo.to_sql(:all, Roost.query(@scope, Item, where: expr(x > 1.5)))
      postgres? = @repo == Roost.Test.PgRepo

      assert {:error, :checked} =
               @repo.transaction(fn ->
                 # Earlier updates can make PostgreSQL defer using a new index until commit.
                 @repo.query!("CREATE TEMPORARY TABLE agg_items AS SELECT * FROM agg_items")
                 @repo.query!("CREATE INDEX roost_item_x ON agg_items(x)")
                 if postgres?, do: @repo.query!("SET LOCAL enable_seqscan = off")
                 explain = if postgres?, do: "EXPLAIN ", else: "EXPLAIN QUERY PLAN "
                 rows = @repo.query!(explain <> sql, params).rows
                 assert inspect(rows) =~ "roost_item_x", inspect({sql, rows})
                 @repo.rollback(:checked)
               end)

      {sql, params} = @repo.to_sql(:all, Roost.query(@scope, Item, where: expr(x in [1.5, 2.5])))
      assert sql =~ if(postgres?, do: " = ANY(", else: " IN (")
      if postgres?, do: assert([1, [1.5, 2.5]] == params)
    end

    test "integral floats still divide as floats when SQLite stores both as integers", c do
      @repo.update!(Ecto.Changeset.change(c.b, x: 3.0))
      assert ids(Bin, expr(max_x / min_x == 1.5)) == [c.full.id]
    end

    test "a mixed branch promotes the selected integer before the next operation", c do
      model = %Roost.Test.Model{schema: Item, row: c.b, scope: @scope, mode: :trusted}

      for e <- [expr(if(public, do: n, else: 0.5)), expr(coalesce(n, 0.5)), expr(if(true, do: 3, else: x))] do
        assert Roost.Test.Model.eval(model, e) === 3.0
        assert {:ok, %{x: 3.0}} = Roost.update(@repo, @scope, Item, :edit, c.b.id, set: [x: e])
        assert_raise ArgumentError, fn -> Roost.update_query(@scope, Item, :edit, c.b.id, set: [n: e]) end
      end
    end

    test "computed transitions, set, changesets and accepted inputs have distinct checks", c do
      assert {:error, _} = @domain.present(@scope, c.a.id)
      assert {:ok, %{x: nil}} = @domain.divide(@scope, c.a.id)
      assert {:ok, %{x: 1.5}} = @domain.present(@scope, c.b.id)
      assert {:ok, %{x: 3.5}} = @domain.edit(@scope, c.a.id, %{x: "3.5", d: "1.25"})
      assert {:ok, %{x: 2.5, d: %Decimal{}}} = @domain.custom(@scope, c.a.id, %{x: "2.5", d: "2.75"})

      assert {:ok, %{x: nil, d: nil}} =
               Roost.update(@repo, @scope, Item, :edit, c.a.id, set: [x: expr(n / cost), d: nil])

      assert {:error, _} = @domain.match(@scope, c.b.id, %{xs: []})
      assert {:ok, %{x: 1.5}} = @domain.match(@scope, c.b.id, %{xs: [3.0, 4.5]})

      assert_raise ArgumentError, ~r/set: cannot assign :decimal. Use accept: or a changeset/, fn ->
        Roost.update_query(@scope, Item, :edit, c.b.id, set: [d: Decimal.new(1)])
      end

      for set <- [[n: expr(4 / 2)], [n: expr(n / cost)], [n: "1"], [n: 1.5]] do
        assert_raise ArgumentError, fn -> Roost.update(@repo, @scope, Item, :edit, c.b.id, set: set) end
      end
    end

    test "a skipped average needs no facts or join but still decides whether a page or write is legal", c do
      opts = [where: expr(score == 0), order_by: [:score], load: [:score]]
      q = Roost.build(@scope, Bin, opts)
      assert {sql, _} = @repo.to_sql(:all, q)
      refute sql =~ "agg_items"
      assert [%{score: z}, %{score: z}] = Roost.all(@repo, @scope, Bin, opts)
      assert z === 0.0
      assert %{entries: [%{score: ^z}]} = Roost.page(@repo, @scope, Bin, load: [:score], page: [limit: 1])

      user = %{actor: %{role: :user}, tenant: 1}
      assert_raise ArgumentError, ~r/visible/, fn -> Roost.all(@repo, user, Bin, load: [:score]) end

      assert [%{score: 2.0}] =
               Roost.all(@repo, Map.put(user, :visible, true), Bin, where: expr(score > 1), load: [:score])

      for key <- [:where, :order_by] do
        assert_raise ArgumentError, ~r/order-sensitive/, fn ->
          Roost.page(@repo, @scope, Bin, [{key, opts[key]}, page: [limit: 1]])
        end
      end

      assert_raise ArgumentError, ~r/order-sensitive/, fn ->
        Roost.update(@repo, @scope, Bin, :rename, c.full.id, where: opts[:where], set: [name: "no"])
      end
    end

    test "a folded membership cannot force a correlated subquery in a local update", c do
      e = expr(bin.name in [] == public)
      q = Roost.update_query(@scope, Item, :edit, c.a.id, where: e, set: [n: 4])
      {sql, _} = @repo.to_sql(:update_all, q)
      refute String.upcase(sql) =~ "EXISTS"
      assert {:ok, %Item{n: 4}} = Roost.update(@repo, @scope, Item, :edit, c.a.id, where: e, set: [n: 4])
      assert {:error, _} = Roost.update(@repo, @scope, Item, :edit, c.b.id, where: e, set: [n: 4])

      # A nonempty list still needs the related row, and reverses which item matches.
      related = expr(bin.name in ["full"] == public)
      assert {:error, _} = Roost.update(@repo, @scope, Item, :edit, c.a.id, where: related, set: [n: 5])
      assert {:ok, %Item{n: 5}} = Roost.update(@repo, @scope, Item, :edit, c.b.id, where: related, set: [n: 5])
    end

    test "the report is available on a plain read, in a sealed query and for display on an id page", c do
      @repo.update!(Ecto.Changeset.change(c.a, x: 4.0))
      assert [%{avg_x: 3.0, filtered: 2.0}] = @domain.report(@scope)
      assert length(@domain.ranked(@scope)) == 2
      assert {:ok, %{precondition: %{held?: true}}} = Roost.explain(@domain, @scope, :report, c.full.id)
      sealed = Roost.query(@scope, Bin, where: expr(recommended?), load: [:avg_x, :filtered])
      assert [%{avg_x: 3.0, filtered: 2.0}] = @repo.all(sealed, roost: true)

      assert %{entries: [%{recommended?: true}]} =
               Roost.page(@repo, @scope, Bin, load: [:recommended?], page: [limit: 1])

      assert_raise ArgumentError, ~r/order-sensitive/, fn -> @domain.ranked(@scope, page: [limit: 1]) end
      assert_raise ArgumentError, ~r/order-sensitive/, fn -> @domain.report(@scope, page: [limit: 1]) end
    end

    test "a boolean alias, splice or skipped branch cannot let a report decide a page or write", c do
      alias_expr = expr(recommended?)

      for e <- [
            expr(sum_x > 1),
            expr(avg_d > 1),
            expr(not is_nil(avg_x)),
            expr(true or ^alias_expr),
            expr(count(items, bin.recommended?) > 0)
          ] do
        assert length(Roost.all(@repo, @scope, Bin, where: e)) >= 1
        target = %Roost.Target{scope: @scope, schema: Bin, ability: :rename, target: [where: e]}

        for f <- [
              fn -> Roost.page(@repo, @scope, Bin, where: e, page: [limit: 1]) end,
              fn -> Roost.can?(@repo, @scope, Bin, :rename, c.full.id, e) end,
              fn -> Roost.all(@repo, @scope, Bin, load: [can: [rename: e]]) end,
              fn -> Roost.update(@repo, @scope, Bin, :rename, [where: e], set: [name: "no"]) end,
              fn -> Roost.update(@repo, @scope, Bin, :rename, c.full.id, where: e, set: [name: "no"]) end,
              fn -> Roost.update(@repo, @scope, Bin, :rename, c.full.id, ensure: e, set: [name: "no"]) end,
              fn -> Roost.Target.to_query(target) end
            ],
            do: assert_raise(ArgumentError, ~r/order-sensitive/, f)
      end

      for key <- [:recommended?, :sum_x, :avg_x, :avg_d, :sum_d],
          do: assert_raise(ArgumentError, fn -> Roost.page(@repo, @scope, Bin, order_by: [key], page: [limit: 1]) end)

      assert_raise ArgumentError, ~r/order-sensitive/, fn ->
        Roost.page(@repo, @scope, Item, where: expr(chosen?), page: [limit: 1])
      end

      assert ids(Bin, expr(name == "no")) == []
    end

    defp pages(_, _, _, 0), do: flunk("a cursor repeated a row")

    defp pages(schema, field, cursor, left) do
      page = Roost.page(@repo, @scope, schema, order_by: [field], page: [limit: 1, after: cursor])
      Enum.map(page.entries, & &1.id) ++ if(page.after, do: pages(schema, field, page.after, left - 1), else: [])
    end

    test "ratios, extrema and an integer mean use their loaded values in guards and on later pages", c do
      assert Roost.can?(@repo, @scope, Bin, :popular, c.full.id)
      refute Roost.can?(@repo, @scope, Bin, :popular, c.empty.id)
      assert %{entries: [%{portion: +0.0}], after: cursor} = @domain.bins(@scope, page: [limit: 1])
      assert %{entries: [%{portion: 50.0}]} = @domain.bins(@scope, page: [limit: 1, after: cursor])
      assert %{entries: []} = @domain.bins(%{tenant: 2, actor: @scope.actor}, page: [limit: 1, after: cursor])

      for _ <- 1..2 do
        bin = @repo.insert!(%Bin{tenant_id: 1})
        for n <- [3 | List.duplicate(1, 8)], do: @repo.insert!(%Item{tenant_id: 1, bin_id: bin.id, n: n})
      end

      for {schema, keys} <- [{Bin, [:portion, :per_item, :avg_n, :min_x, :max_x]}, {Item, [:x, :public]}],
          field <- keys do
        rows = Roost.all(@repo, @scope, schema, order_by: [field, :id])
        assert pages(schema, field, nil, 25) == Enum.map(rows, & &1.id)
      end

      for bin <- Roost.all(@repo, @scope, Bin, where: expr(avg_n < 2), load: [:avg_n]) do
        assert_in_delta bin.avg_n, 11 / 9, 1.0e-15
        assert bin.id in ids(Bin, expr(avg_n == ^bin.avg_n))
        assert Roost.can?(@repo, @scope, Bin, :rename, bin.id, expr(avg_n == ^bin.avg_n))
      end
    end

    test "the outer comparison supplies the type of untyped branches", c do
      uuid = Ecto.UUID.generate()
      bytes = <<255, 128>>
      @repo.update!(Ecto.Changeset.change(c.full, token: bytes, uuid: uuid, stage: :live))
      @repo.update!(Ecto.Changeset.change(c.empty, stage: :draft))
      assert ids(Bin, expr(token == if(name == "full", do: ^bytes, else: "a"))) == [c.full.id]
      assert ids(Bin, expr(if(name == "full", do: ^uuid, else: nil) == uuid)) == [c.full.id]
      assert ids(Bin, expr(name == if(stage == :live, do: "full", else: "none"))) == [c.full.id]
      assert ids(Bin, expr(stage == if(name == "full", do: :live, else: :draft))) |> length() == 2
      assert ids(Bin, expr(is_nil(if(name == "full", do: nil, else: nil)))) |> length() == 2
      assert_raise ArgumentError, fn -> Roost.query(@scope, Bin, where: expr(name == uuid)) end
      assert_raise ArgumentError, fn -> Roost.query(@scope, Bin, where: expr(stage == "live")) end
      assert_raise ArgumentError, fn -> Roost.query(@scope, Bin, where: expr(stage > :live)) end
      assert_raise ArgumentError, fn -> Roost.page(@repo, @scope, Bin, order_by: [:token], page: [limit: 1]) end
      assert pages(Bin, :stage, nil, 3) == [c.full.id, c.empty.id]
    end

    test "constant sort keys can be elided, and folding preserves the peer type", c do
      assert [first, last] = Roost.all(@repo, @scope, Bin, order_by: [asc: expr(5 / 2), desc: :id])
      assert {first.id, last.id} == {c.empty.id, c.full.id}
      assert pages(Bin, :constant, nil, 3) == [c.full.id, c.empty.id]

      for e <- [expr(coalesce(:live, :typo) == stage), expr(name == if(true, do: "a", else: ^<<255>>))] do
        assert_raise ArgumentError, fn -> Roost.query(@scope, Bin, where: e) end
      end
    end

    test "concatenation accepts both folded and row-dependent enum members" do
      alias Roost.Test.Desk.Case

      %{id: id} = @repo.insert!(%Case{tenant_id: 1, subject: "Example", status: :open})
      assert ids(Case, expr(id == ^id and if(true, do: :open, else: status) <> "!" == status <> "!")) == [id]
    end

    test "plain reads work without a single key, operations that need an ID say so" do
      for op <- [:keyless, :pairs] do
        [row, _] = apply(@domain, op, [@scope])
        schema = row.__struct__

        assert_raise ArgumentError, ~r/a page needs one primary key/, fn ->
          apply(@domain, op, [@scope, [page: [limit: 1]]])
        end

        assert_raise ArgumentError, ~r/one primary key/, fn -> Roost.load(@repo, @scope, schema, row, []) end
        assert_raise ArgumentError, ~r/one primary key/, fn -> Roost.can?(@repo, @scope, schema, :edit, 1) end
        assert_raise ArgumentError, ~r/one primary key/, fn -> Roost.explain(@domain, @scope, op, row) end

        assert_raise ArgumentError, ~r/one primary key/, fn ->
          Roost.update_query(@scope, schema, :edit, 1, set: [n: 3])
        end
      end
    end

    test "a fractional instant cannot name a row stored at the whole second", c do
      row =
        @repo.update!(
          Ecto.Changeset.change(c.a, at: ~U[2026-01-02 10:11:12Z], t: ~T[10:11:12], naive: ~N[2026-01-02 10:11:12])
        )

      for {field, fractional} <- [
            at: ~U[2026-01-02 10:11:12.500Z],
            naive: ~N[2026-01-02 10:11:12.500],
            t: ~T[10:11:12.500]
          ] do
        assert {:error, :not_found} = Roost.get_by(@repo, @scope, Item, field, fractional)
        exact = %{fractional | microsecond: {0, 3}}
        assert {:ok, found} = Roost.get_by(@repo, @scope, Item, field, exact)
        assert found.id == row.id
      end
    end

    test "a direct key comparison cannot round an adjacent owner into the selection" do
      id = 9_007_199_254_740_992
      for key <- [id, id + 1], do: @repo.insert!(%Item{tenant_id: 1, id: key, bin_id: key})
      scope = put_in(@scope, [:actor, :id], id)
      assert [%{id: ^id}] = Roost.all(@repo, scope, Item, where: expr(id == actor.id))
      assert [%{id: ^id}] = Roost.all(@repo, scope, Item, where: expr(bin_id == actor.id))
      unsafe = put_in(scope.actor.id, id * 1.0)

      for e <- [
            expr(id == actor.id),
            expr(id < actor.id),
            expr(id in actor.ids),
            expr(bin_id == actor.id),
            expr(bin_id < actor.id),
            expr(bin_id in actor.ids),
            expr(tenant_id == actor.id)
          ] do
        assert_raise ArgumentError, ~r/cannot compare/, fn ->
          Roost.query(put_in(unsafe, [:actor, :ids], [unsafe.actor.id]), Item, where: e)
        end
      end
    end

    test "scope facts bind only when needed and a bad value stays out of errors" do
      assert ids(Item, expr(actor.role == :admin or n == scope.limit)) |> length() == 2

      for e <- [
            expr(n > 1 or n == scope.limit),
            expr(if(public, do: true, else: actor.missing)),
            expr(true or n == day)
          ] do
        assert_raise ArgumentError, fn -> Roost.query(@scope, Item, where: e) end
      end

      scope = Map.put(@scope, :limit, "do not log this")
      error = assert_raise ArgumentError, fn -> Roost.query(scope, Item, where: expr(not (n == scope.limit))) end
      assert error.message =~ "scope.limit"
      refute error.message =~ scope.limit
    end
  end
end
