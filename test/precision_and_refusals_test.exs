# Values keep the precision of their type, and a guard or option that cannot work is refused. What
# reaches SQL runs against SQLite, and against PostgreSQL too when ROOST_PG=1.
defmodule Roost.PrecisionTest.Bin do
  use Roost.Schema, tenant: :tenant_id

  schema "agg_bins" do
    field(:tenant_id, :integer)
    field(:name, :string)
    has_many(:items, Roost.PrecisionTest.Item, foreign_key: :bin_id)
    has_many(:elsewhere, {"other_items", Roost.PrecisionTest.Item}, foreign_key: :bin_id)
    many_to_many(:afar, {"other_bins", Roost.PrecisionTest.Bin}, join_through: "links", join_keys: [a: :id, b: :id])

    many_to_many(:linked, Roost.PrecisionTest.Bin,
      join_through: Roost.PrecisionTest.Item,
      join_keys: [bin_id: :id, n: :id]
    )
  end

  permit :read, true
end

defmodule Roost.PrecisionTest.Item do
  use Roost.Schema, tenant: :tenant_id

  schema "agg_items" do
    field(:tenant_id, :integer)
    field(:public, :boolean)
    field(:n, :integer)
    field(:day, :date)
    field(:at, :utc_datetime)
    field(:at_us, :utc_datetime_usec)
    field(:naive, :naive_datetime)
    field(:naive_us, :naive_datetime_usec)
    belongs_to(:bin, Roost.PrecisionTest.Bin)

    derive :ago_n, :utc_datetime, ago(n, :hour)
    derive :due, :utc_datetime, coalesce(at, ago(n, :hour))
    derive :local, :naive_datetime, if(public, do: naive)
    derive :asked, :utc_datetime, if(public, do: now(), else: at)
  end

  permit [:read, :stamp], true
end

defmodule Roost.PrecisionTest.Scope do
  def scope(request), do: request.scope
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.PrecisionTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.PrecisionTest.Item

    read :items, Item
    update :stamp, Item, args: [months: :integer], where: at > ago(arg.months + 1, :month), set: [n: 0]
  end

  defmodule Module.concat(Roost.PrecisionTest, name) do
    use ExUnit.Case, async: false
    import Roost.Expr, only: [expr: 1]
    alias Roost.PrecisionTest.{Bin, Item}

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.PrecisionTest.Domain, name)
    @noon ~U[2026-12-17 12:00:00Z]

    setup do
      for s <- [Item, Bin], do: @repo.delete_all(s, trusted: true)
      bin = @repo.insert!(%Bin{tenant_id: 1, name: "a"})

      items =
        for n <- 1..4 do
          at_us = %{@noon | microsecond: {n * 100_000, 6}}
          naive_us = DateTime.to_naive(at_us)
          row = %Item{tenant_id: 1, public: true, n: n, at: @noon, at_us: at_us, bin_id: bin.id}
          @repo.insert!(%{row | naive: DateTime.to_naive(@noon), naive_us: naive_us})
        end

      %{items: items, bin: bin, scope: %{actor: %{months: 0}, tenant: 1, now: @noon}}
    end

    defp n(scope, e, schema \\ Item), do: length(Roost.all(@repo, scope, schema, where: e))

    defp paged(scope, order) do
      Stream.unfold([], fn
        nil ->
          nil

        after_ ->
          page = @domain.items(scope, order_by: order, page: [limit: 1] ++ after_)
          {Enum.map(page.entries, & &1.id), page.after && [after: page.after]}
      end)
      |> Enum.take(10)
      |> Enum.concat()
    end

    test "pages by a whole-second computed instant reach every row once", c do
      ids = c.items |> Enum.map(& &1.id) |> Enum.sort()

      for field <- [:ago_n, :due, :local, :asked], dir <- [:asc, :desc] do
        assert {field, dir, Enum.sort(paged(c.scope, [{dir, field}]))} == {field, dir, ids}
      end
    end

    test "a derived instant is its declared precision wherever it is read", c do
      [row | _] = Roost.all(@repo, c.scope, Item, load: [:due, :local, :ago_n, :asked], order_by: [:id])
      assert {row.due, row.local, row.asked} == {@noon, ~N[2026-12-17 12:00:00], @noon}
      assert n(c.scope, expr(due == ^row.due)) == 4
      assert n(c.scope, expr(local == ^row.local)) == 4
      assert n(c.scope, expr(asked == ^row.asked)) == 4
      assert n(c.scope, expr(ago_n == ^row.ago_n)) == 1
      assert n(c.scope, expr(due == at)) == 4
    end

    test "set: writes an instant at the column's precision", c do
      for value <- [expr(ago(n, :hour)), expr(coalesce(at, ago(n, :hour))), expr(now())] do
        assert {:ok, 4} = Roost.update(@repo, c.scope, Item, :stamp, [where: expr(true)], set: [at: value])

        for row <- Roost.all(@repo, c.scope, Item) do
          assert row.at.microsecond == {0, 0}
          assert n(c.scope, expr(id == ^row.id and at == ^row.at)) == 1
        end
      end
    end

    test "set: refuses a fraction for an integer column", c do
      for v <- [1.5, Decimal.new("2.5")] do
        assert_raise ArgumentError, fn ->
          Roost.update(@repo, c.scope, Item, :stamp, hd(c.items).id, set: [n: expr(arg.v)], args: %{v: v})
        end
      end

      assert {:ok, %{n: 7}} =
               Roost.update(@repo, c.scope, Item, :stamp, hd(c.items).id, set: [n: expr(arg.v)], args: %{v: 7})
    end

    test "refuses precision loss, mixed clock kinds and a fractional clock in SQL ago", c do
      for value <- [expr(at_us), expr(coalesce(at_us, at)), expr(naive), expr(^~U[2026-12-17 12:00:00.250Z])] do
        assert_raise ArgumentError, fn ->
          Roost.update(@repo, c.scope, Item, :stamp, hd(c.items).id, set: [at: value])
        end
      end

      precise = %{c.scope | now: %{@noon | microsecond: {123_456, 6}}}
      assert n(precise, expr(at < now())) == 4
      assert n(precise, expr(at == now())) == 0

      for e <- [expr(naive < now()), expr(at == naive), expr(at > ago(n, :hour)), expr(asked == at)] do
        assert_raise ArgumentError, fn -> n(precise, e) end
      end
    end

    test "every kernel read refuses a guard given twice", c do
      twice = [where: expr(n > 0), where: expr(n == 1)]
      id = List.last(c.items).id

      for read <- [
            fn -> Roost.all(@repo, c.scope, Item, twice) end,
            fn -> Roost.page(@repo, c.scope, Item, twice ++ [page: [limit: 10]]) end,
            fn -> Roost.get_by(@repo, c.scope, Item, :id, id, twice) end,
            fn -> Roost.query(c.scope, Item, twice) end
          ] do
        assert_raise ArgumentError, ~r/\[:where\] are given twice/, read
      end
    end

    test "arithmetic on known numbers is known, so ago can count months by it", c do
      assert n(c.scope, expr(at > ago(actor.months + 1, :month))) == 4
      assert n(c.scope, expr(at > ago(2 * actor.months, :month))) == 0
      assert n(c.scope, expr(at > ago(if(actor.months == 0, do: 12, else: 1), :month))) == 4
      assert {:ok, %{n: 0}} = @domain.stamp(c.scope, hd(c.items).id, %{months: 1})
    end

    test "a time of day does not compare with an instant, whatever its fraction", c do
      for t <- [~T[10:00:00], ~T[10:00:00.5]], e <- [expr(at == ^t), expr(not (at == ^t)), expr(at in ^[t, t])] do
        assert_raise ArgumentError, fn -> n(c.scope, e) end
      end
    end

    test "a relationship through a protected schema, or over another table, is not loaded", c do
      assert_raise ArgumentError, ~r/goes through Roost.PrecisionTest.Item/, fn ->
        Roost.all(@repo, c.scope, Bin, load: [:linked])
      end

      assert_raise ArgumentError, ~r/reads the table "other_items"/, fn ->
        Roost.all(@repo, c.scope, Bin, load: [:elsewhere])
      end

      assert_raise ArgumentError, ~r/reads the table "other_bins"/, fn ->
        Roost.all(@repo, c.scope, Bin, load: [:afar])
      end

      assert_raise ArgumentError, ~r/reads the table "other_items"/, fn ->
        n(c.scope, expr(exists(elsewhere, true)), Bin)
      end
    end

    test "a domain read refuses an option given twice", c do
      assert_raise ArgumentError, ~r/\[:where\] are given twice/, fn ->
        @domain.items(c.scope, where: expr(n > 0), where: expr(n == 1))
      end
    end
  end
end

defmodule Roost.PrecisionTest.DeclarationTest do
  use ExUnit.Case, async: false
  alias Roost.Test.CompileError

  @schema "use Roost.Schema\nschema \"x\" do\nfield :a, :integer\n"
  @domain "use Roost.Domain, repo: Roost.Test.SqliteRepo\n"

  for {label, body, message} <- [
        {"a relationship filters by a hidden column",
         "has_many :hot, Roost.PrecisionTest.Masked, foreign_key: :x_id, where: [secret: 7]\nend",
         "secret cannot be hidden"},
        {"a relationship sorts by a hidden column",
         "has_many :hot, Roost.PrecisionTest.Masked, foreign_key: :x_id, preload_order: [desc: :secret]\nend",
         "secret cannot be hidden"},
        {"a required argument is left out",
         "derive :b, :boolean, a == arg.n, args: [n: [type: :integer, required: true]]\nend\npermit :read, b",
         "can't be blank"}
      ] do
    test "a schema is refused when " <> label do
      assert CompileError.message(@schema <> unquote(body)) =~ unquote(message)
    end
  end

  test "a transition is refused when it has two where:s" do
    assert CompileError.message(
             @domain <>
               "transition :close, Roost.Test.Desk.Case, :status, from: :open, to: :closed, where: version > 0, where: version == 1"
           ) =~ "[:where] are given twice"
  end

  test "a read loads a derived field without its required argument" do
    assert CompileError.message(@domain <> "read :a, Roost.PrecisionTest.Needy, load: [:named]") =~ "can't be blank"
  end

  test "in: takes any set of values that can be listed" do
    for values <- ["Date.range(~D[2026-01-01], ~D[2026-01-31])", "MapSet.new([~D[2026-01-01]])", "[~D[2026-01-01]]"] do
      assert CompileError.message("use Roost.Schema\nschema \"x\" do\nfield :day, :date, in: #{values}\nend") ==
               "compiled"
    end

    assert CompileError.message("use Roost.Schema\nschema \"x\" do\nfield :day, :date, in: %{a: 1}\nend") =~
             "does not take"
  end
end

defmodule Roost.PrecisionTest.Masked do
  use Roost.Schema

  schema "y" do
    field(:x_id, :id)
    field(:secret, :integer)
  end

  permit :read, true
  hide :secret, unless: actor.admin
end

defmodule Roost.PrecisionTest.Needy do
  use Roost.Schema

  schema "x" do
    field(:a, :integer)
    derive :named, :boolean, a == arg.n, args: [n: [type: :integer, required: true]]
  end

  permit :read, true
end
