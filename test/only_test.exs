# only: in a read: a count, whether there is any, or chosen fields in place of rows. What it answers is compared with
# the model in test/property_test.exs; here is how a declared read takes it, and what is refused.
defmodule Roost.OnlyTest.Case do
  use Roost.Schema

  schema "desk_cases" do
    field(:subject, :string)
    field(:priority, Ecto.Enum, values: [:low, :normal, :high, :urgent], default: :normal)
    field(:version, :integer, default: 1)
    field(:notes, :string, load_in_query: false)
    field(:count, :integer, source: :agent_id)
    field(:tenant_id, :integer, default: 1)
    has_one(:copy, __MODULE__, foreign_key: :id)
    timestamps()

    derive :urgent?, :boolean, priority == :urgent
    derive :above, :boolean, version > arg.min, args: [min: [type: :integer, default: 1]]
    derive :shout, :string, from: [:subject], with: &Roost.OnlyTest.shout/2
  end

  permit :read, actor.id == 1 or priority != :low
  hide :subject, unless: actor.id == 1
  hide :notes, unless: version <= actor.id
end

defmodule Roost.OnlyTest do
  def shout(row, _scope), do: String.upcase(row.subject || "")
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.OnlyTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.OnlyTest.Case

    read :cases, Case, order_by: [desc: :version], load: [:shout, :urgent?]
    read :newest, Case, where: version > 1, order_by: [desc: :version], limit: 2
    read :a_case, Case, by: :id, load: [:shout]
  end

  defmodule Module.concat(Roost.OnlyTest, name) do
    use ExUnit.Case, async: false
    import Roost.Expr, only: [expr: 1]
    alias Roost.OnlyTest.Case

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.OnlyTest.Domain, name)
    @ann %{actor: %{id: 1}, tenant: nil}
    @bob %{actor: %{id: 2}, tenant: nil}

    setup do
      Roost.Test.DeskSeed.seed(@repo)
      @repo.delete_all(Case, trusted: true)

      ids =
        for {p, v} <- [low: 1, normal: 2, high: 3, urgent: 4],
            do: @repo.insert!(%Case{subject: "s#{v}", notes: "n#{v}", priority: p, version: v, count: v * 10}).id

      %{ids: ids}
    end

    test "a mask never adds an omitted column to a struct, but an explicit projection checks it" do
      assert Enum.all?(@domain.cases(@ann), &is_nil(&1.notes))
      assert Enum.all?(@repo.all(@domain.cases(@ann, only: :query)), &is_nil(&1.notes))
      assert @domain.cases(@ann, only: :notes) == [nil, nil, nil, "n1"]
      assert @domain.cases(@bob, only: :notes) == [nil, nil, "n2"]
      assert @domain.cases(@ann, where: expr(copy.notes == "n1"), only: :count) == 1
      assert @domain.cases(@ann, where: expr(copy.notes == "n2"), only: :count) == 0
    end

    test "SQL can filter by an omitted column but the struct cannot supply it for a cursor or response" do
      assert @domain.cases(@ann, where: expr(notes == "n1"), only: :count) == 1
      assert @domain.cases(@ann, where: expr(notes == "n2"), only: :count) == 0

      for entry <- [Case, Roost.Manifest.schema(Case)] do
        assert Roost.Manifest.pageable?(entry, :notes, :filter)
        refute Roost.Manifest.pageable?(entry, :notes, :sort)
      end

      assert_raise ArgumentError, ~r/notes.*load_in_query: false/, fn ->
        @domain.cases(@ann, order_by: [:notes], page: [limit: 1])
      end

      op = Roost.Manifest.operation!(@domain, :cases)

      assert_raise ArgumentError, ~r/notes.*load_in_query: false/, fn ->
        Roost.Surface.check!(op, [fields: [:id, :version, :notes]], "tickets")
      end
    end

    test "a count and a yes or no are of the rows the caller would get", c do
      assert {@domain.cases(@ann, only: :count), @domain.cases(@bob, only: :count)} == {4, 3}
      assert @domain.cases(@bob, only: :count, where: expr(version < 3)) == 1
      assert @domain.cases(@bob, only: :any?, where: expr(priority == :low)) == false
      assert @domain.cases(@ann, only: :any?, where: expr(priority == :low)) == true
      # What the read declares holds: its filter and its limit, unless the call gives another.
      assert @domain.newest(@ann, only: :count) == 2
      assert @domain.newest(@ann, only: :count, limit: 10) == 3
      assert @domain.newest(@ann, only: :any?, limit: 0) == false
      assert length(c.ids) == 4
    end

    test "fields come in the order of the read, alone or as maps, and hidden ones as nil", c do
      assert @domain.cases(@ann, only: :id) == Enum.reverse(c.ids)
      assert @domain.cases(@bob, only: :priority) == [:urgent, :high, :normal]
      assert @domain.cases(@bob, only: :subject) == [nil, nil, nil]

      assert [%{subject: "s4", urgent?: true, above: true} = first | _] =
               @domain.cases(@ann, only: [:subject, :urgent?, :above])

      assert map_size(first) == 3
      assert @domain.newest(@ann, only: :version) == [4, 3]
      # :count is always the number of rows. A field of that name is asked for in a list, which gives maps.
      assert @domain.cases(@ann, only: :count) == 4
      assert [%{count: 40} | _] = @domain.cases(@ann, only: [:count])
    end

    test "a named read is a sealed Ecto source, including the order that selects a subset" do
      import Ecto.Query
      query = @domain.newest(@bob, only: :query)
      assert %Ecto.Query{} = query
      report = from(c in query, or_where: true, order_by: c.version, select: {c.version, c.subject})
      assert @repo.all(report) == [{3, nil}, {4, nil}]
      assert @repo.aggregate(query, :count) == 2

      # Explicit SQL derives become columns. The default Elixir load is skipped.
      query = @domain.cases(@ann, only: :query, where: expr(version > 1), load: [:urgent?])
      assert @repo.all(from(c in query, where: c.urgent?, select: c.subject)) == ["s4"]
      assert @repo.all(from(c in query, or_where: true, order_by: c.version, select: c.version)) == [2, 3, 4]

      subset = @domain.cases(@ann, only: :query, offset: 1)
      assert @repo.all(from(c in subset, order_by: c.version, select: c.version)) == [1, 2, 3]
    end

    test "the caller's order chooses which rows fit a declared limit" do
      import Ecto.Query
      subset = @domain.newest(@ann, only: :query, order_by: [asc: :version])
      assert @repo.all(from(c in subset, order_by: c.version, select: c.version)) == [2, 3]
    end

    test "a count and an existence test never sort, even with a limit" do
      for question <- [:count, :any?] do
        assert_raise ArgumentError, ~r/order_by: makes no difference/, fn ->
          @domain.newest(@ann, only: question, limit: 1, order_by: [:id])
        end
      end
    end

    test "an empty page request cannot turn into an ordinary read" do
      assert_raise ArgumentError, ~r/page: needs limit:/, fn -> @domain.cases(@ann, page: []) end
    end

    test "merging defaults cannot discard a misspelling or a repeated guard" do
      for opts <- [[where: expr(false), where: expr(true)], [limit: nil, limit: 2], [load: [], load: [:urgent?]]] do
        assert_raise ArgumentError, ~r/given twice/, fn -> @domain.newest(@ann, opts) end
      end

      assert_raise ArgumentError, ~r/unknown read options/, fn -> @domain.newest(@ann, wher: nil) end
    end

    test "one row by its key", c do
      [low, normal | _] = c.ids
      assert @domain.a_case(@ann, low, only: :subject) == {:ok, "s1"}
      assert @domain.a_case(@bob, normal, only: [:id, :subject]) == {:ok, %{id: normal, subject: nil}}
      assert @domain.a_case(@bob, low, only: :id) == {:error, :not_found}
    end

    test "nothing is read that was not asked for" do
      ref = make_ref()
      event = Enum.map(Module.split(@repo), &(&1 |> Macro.underscore() |> String.to_atom())) ++ [:query]
      me = self()
      :telemetry.attach(ref, event, fn _, _, meta, _ -> if self() == me, do: send(me, {:sql, meta.query}) end, nil)
      @domain.cases(@ann, only: :id)
      @domain.newest(@ann, only: :count)
      @domain.newest(@ann, only: :any?)
      :telemetry.detach(ref)

      for i <- 1..3 do
        assert_received {:sql, sql}
        refute sql =~ "subject"
        if i > 1, do: refute(sql =~ "ORDER BY")
      end

      refute_received {:sql, _}
    end

    test "what would do nothing or could not work is refused", c do
      for {opts, message} <- [
            {[only: []], ~r/only: takes :count, :any\?, :query, a field or a list/},
            {[only: nil], ~r/only: takes/},
            {[only: "id"], ~r/only: takes/},
            {[only: :nope], ~r/has no field nope/},
            {[only: [:id, :shout]], ~r/shout is computed in Elixir/},
            {[only: :query, limit: -1], ~r/limit:/},
            {[only: :id, offset: -1], ~r/offset:/},
            {[only: :query, lock: true], ~r/lock/},
            {[only: :query, page: [limit: 1]], ~r/page:/},
            {[only: :query, load: [:shout]], ~r/computed in Elixir/},
            {[only: :id, load: [:urgent?]], ~r/load: gives rows/},
            {[only: :count, page: [limit: 1]], ~r/page: gives rows/},
            {[only: :count, order_by: [:id]], ~r/order_by: makes no difference/}
          ] do
        assert_raise ArgumentError, message, fn -> @domain.newest(@ann, opts) end
      end

      assert_raise ArgumentError, ~r/a question about a list/, fn -> @domain.a_case(@ann, hd(c.ids), only: :any?) end
      assert_raise ArgumentError, ~r/a question about a list/, fn -> @domain.a_case(@ann, hd(c.ids), only: :query) end
      # A whole-row query and a page are what they were.
      assert [%Case{shout: "S4"} | _] = @domain.cases(@ann)
    end
  end
end
