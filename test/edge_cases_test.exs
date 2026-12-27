# Edge cases of options, keys, lists, aggregates, pages and events. Every test runs against
# SQLite, and against PostgreSQL too when ROOST_PG=1.
defmodule Roost.EdgeTest.Item do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:subject, :string, required: true, min_length: 3)
    field(:status, Ecto.Enum, values: [:open, :closed], default: :open)
    field(:version, :integer, default: 1)
    field(:notes, :string)
    field(:due_on, :date)
    timestamps()

    derive :rank, :integer, if(status == :closed, do: 1, else: nil)
    derive :shout, :string, subject <> "!"
    derive :from_elixir, :integer, from: [:version], with: &Roost.EdgeTest.Fun.twice/2
  end

  permit [:read, :touch, :check, :blank, :custom, :erase, :quiet], actor.role in [:admin, :agent]
  permit :many, actor.role == :admin
  hide :notes, unless: actor.role == :admin
end

defmodule Roost.EdgeTest.Fun do
  import Ecto.Changeset
  def twice(row, _scope), do: row.version * 2
  def subject(data, params), do: cast(data, params, [:subject])

  def no_bad_reason(cs) do
    validate_change(cs, :reason, fn :reason, r -> if r == "bad", do: [reason: "is %{weird_key_9f3a}"], else: [] end)
  end
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.EdgeTest.Quiet, name) do
    use Roost.Domain, repo: repo

    defoperation touch(_scope, item, _args), on: Roost.EdgeTest.Item, allow: true do
      Roost.update(item, set: [version: expr(version + 1)])
    end
  end

  defmodule Module.concat(Roost.EdgeTest.Domain, name) do
    use Roost.Domain, repo: repo, notify: [Roost.Test.Desk.Events]
    alias Roost.EdgeTest.{Fun, Item}
    @quiet Module.concat(Roost.EdgeTest.Quiet, name)

    read :list, Item
    read :get, Item, by: :id
    create :blank, Item, accept: []
    update :touch, Item, changeset: &Fun.subject/2
    update :many, Item, accept: [:subject], target: :many

    update :check, Item,
      args: [reason: :string],
      validate: &Fun.no_bad_reason/1,
      set: [version: version + 1]

    defoperation custom(_scope, item, _args), on: Item, allow: true, returns: :ok do
      with {:ok, _} <- Roost.update(item, set: [version: expr(version + 1)]),
           {:ok, _} <- Roost.update(item, set: [version: expr(version + 1)]),
           do: {:ok, :ok}
    end

    defoperation revise(scope, items, args),
      on: Item,
      ability: :many,
      target: :many,
      allow: true,
      args: [sequence: {:array, :integer}, silent: :integer],
      returns: :ok do
      for key <- args.sequence do
        {:ok, 1} = Roost.update(items, where: expr(id == ^key), set: [version: expr(version + 1)])
        {:ok, _} = @quiet.touch(scope, args.silent)
      end

      {:ok, :ok}
    end

    defoperation erase(_scope, item, _args), on: Item, allow: true, kind: :delete, returns: Item do
      Roost.delete(item)
    end

    defoperation quiet(_scope, item, _args), on: Item, allow: true, returns: Item do
      {:ok, %Roost.NotVisible{id: item.target}}
    end

    defoperation broken(_scope, _args), allow: true, returns: :ok do
      {:error, {:internal, %{secret: 1}}}
    end
  end

  defmodule Module.concat(Roost.EdgeTest, name) do
    use ExUnit.Case, async: false
    import Ecto.Query, only: [from: 2]
    import Roost.Expr, only: [expr: 1]
    alias Roost.EdgeTest.Item
    alias Roost.Test.Desk.{Agent, Case}

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.EdgeTest.Domain, name)
    @desk Module.concat(Roost.Test.Desk, name)

    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    defp count(scope, e), do: length(Roost.all(@repo, scope, Case, where: e))

    describe "options" do
      test "a misspelled option of a write raises instead of dropping a guard", c do
        write = &Roost.update(@repo, c.admin, Case, :retitle_case, c.c1.id, &1)
        assert_raise ArgumentError, ~r/unknown update options \[:wher\]/, fn -> write.(wher: expr(false), set: []) end

        assert_raise ArgumentError, ~r/unknown delete options/, fn ->
          Roost.delete(@repo, c.admin, Case, :purge_case, c.c1.id, wher: expr(false))
        end

        assert_raise ArgumentError, ~r/unknown insert options/, fn ->
          Roost.insert(@repo, c.admin, Case, :open_case, Ecto.Changeset.change(%Case{}), ensur: expr(false))
        end

        assert_raise ArgumentError, ~r/unknown page: options \[:aftr\]/, fn ->
          @desk.list_cases(c.admin, page: [limit: 1, aftr: "x"])
        end
      end

      test "a page needs a positive limit", c do
        for limit <- [0, -1, "2", nil] do
          assert_raise ArgumentError, ~r/positive integer/, fn -> @desk.list_cases(c.admin, page: [limit: limit]) end
        end
      end

      test "where: on a write may be a list, as on a read", c do
        write = &Roost.update(@repo, c.admin, Case, :retitle_case, c.c1.id, where: &1, set: [subject: "new"])
        assert {:error, :not_found} = write.([expr(status == :open), expr(priority == :urgent)])
        assert {:ok, %Case{subject: "new"}} = write.([expr(status == :open), expr(priority == :low)])
      end

      test "set: refuses two values for one column", c do
        assert_raise ArgumentError, ~r/more than one value/, fn ->
          Roost.update(@repo, c.admin, Case, :retitle_case, c.c1.id, set: [subject: "a", subject: "b"])
        end
      end
    end

    describe "keys" do
      test "a nil key names no row", c do
        assert {:error, :not_found} = @desk.retitle_case(c.admin, nil, %{subject: "fine"})
        refute @desk.can?(c.admin, :bump_case, nil)
      end

      test "one row by key takes no order, limit or offset", c do
        for opts <- [[offset: 1], [limit: 1], [order_by: [asc: :id]], Roost.Query.limit(Case, 1)] do
          assert_raise ArgumentError, ~r/unknown read by key options/, fn -> @desk.get_case(c.admin, c.c1.id, opts) end
        end

        assert {:ok, %Case{}} = @desk.get_case(c.admin, c.c1.id, Roost.Query.new(Case))
      end
    end

    describe "in" do
      test "a long list on a column, and on a computed value, compiles on both databases", c do
        ids = [c.c1.id | Enum.to_list(1_000_000..1_002_500)]
        assert count(c.admin, expr(id in ^ids)) == 1
        assert count(c.admin, expr(id not in ^ids)) == 3

        subjects = ["refund [low]" | Enum.map(1..1500, &"x#{&1}")]
        assert count(c.admin, expr((subject <> " [" <> priority <> "]") in ^subjects)) == 1
        assert length(@desk.load(c.admin, Enum.map(ids, &%{c.c1 | id: &1}), [:label])) == length(ids)
      end

      test "an enum column, a masked column and a negated list keep their meaning", c do
        assert count(c.admin, expr(priority in [:low, :urgent])) == 2
        assert count(c.admin, expr(agent_id not in [^c.ada.id])) == 2
        # Ada's agent scope reads notes as nil, so nothing she filters on matches them.
        assert count(c.agent, expr(notes in ["secret", "other"])) == 0
        assert count(c.admin, expr(notes in ["secret", "other"])) == 4
      end
    end

    describe "aggregates" do
      test "values in a condition create no atoms", c do
        build = fn i -> Roost.build(c.admin, Agent, where: expr(count(cases, subject == ^"q#{i}") > 0)) end
        build.(0)
        before = :erlang.system_info(:atom_count)
        for i <- 1..200, do: build.(i)
        assert :erlang.system_info(:atom_count) - before < 20
      end

      test "equal aggregates share a join and different ones do not", c do
        e = expr(count(cases, priority == :low) == 1 and count(cases, priority == :high) == 1 and count(cases) == 2)
        assert [%Agent{name: "Ada"}] = Roost.all(@repo, c.admin, Agent, where: e)
        assert length(Roost.build(c.admin, Agent, where: e).joins) == 3
        twice = expr(count(cases, priority == :low) == 1 or count(cases, priority == :low) == 2)
        assert length(Roost.build(c.admin, Agent, where: twice).joins) == 1
      end
    end

    describe "types of constants" do
      test "a branch may be nil", c do
        assert count(c.admin, expr(if(status == :open, do: 1, else: nil) == 1)) == 4
        assert {:ok, _} = @domain.touch(c.admin, c.c1.id, %{"subject" => "same"})
        assert [%{rank: nil} | _] = @domain.list(c.admin, load: [:rank])
      end

      test "instants are compared to the microsecond, times to seconds, decimals are refused", c do
        assert count(c.admin, expr(^~U[2026-12-17 12:00:00.200000Z] < ^~U[2026-12-17 12:00:00.500000Z])) == 4
        assert count(c.admin, expr(^~U[2026-12-17 12:00:00Z] < ^~U[2026-12-17 12:00:00.500000Z])) == 4
        assert count(c.admin, expr(^~U[2026-12-17 12:00:00.500000Z] < ^~U[2026-12-17 12:00:00Z])) == 0
        assert_raise ArgumentError, ~r/decimal/, fn -> count(c.admin, expr(^Decimal.new("1.5") < ^Decimal.new("2"))) end
        assert count(c.admin, expr(^~T[10:00:00] < ^~T[09:00:00])) == 0
      end
    end

    describe "pages" do
      test "every row is listed once when the sort field is nil for some", c do
        set = fn row, day ->
          @repo.update_all(from(x in Case, where: x.id == ^row.id), [set: [due_on: day]], trusted: true)
        end

        set.(c.c1, ~D[2026-01-01])
        set.(c.c3, ~D[2026-01-02])

        for dir <- [:asc, :desc, :asc_nulls_first, :asc_nulls_last, :desc_nulls_first, :desc_nulls_last],
            size <- 1..3 do
          all = @desk.list_cases(c.admin, order_by: [{dir, :due_on}, {:asc, :id}])

          paged =
            Stream.unfold({:go, nil}, fn
              :stop ->
                nil

              {:go, cursor} ->
                page = @desk.list_cases(c.admin, order_by: [{dir, :due_on}], page: [limit: size, after: cursor])
                {page.entries, if(page.after, do: {:go, page.after}, else: :stop)}
            end)
            |> Enum.take(10)
            |> List.flatten()

          assert Enum.map(paged, & &1.id) == Enum.map(all, & &1.id), "#{dir}, #{size} a page"
        end
      end

      test "a sort computed in Elixir is refused on the first page", c do
        assert_raise ArgumentError, ~r/cannot sort by it/, fn ->
          @desk.list_cases(c.admin, order_by: [:hours_left], page: [limit: 1])
        end
      end
    end

    describe "writes" do
      test "changeset: without accept: writes what it accepts", c do
        assert {:ok, %Item{subject: "changed"}} = @domain.touch(c.admin, c.c1.id, %{"subject" => "changed"})
      end

      test "validate: without accept: checks the arguments and writes none of them", c do
        assert {:error, %Ecto.Changeset{}} = @domain.check(c.admin, c.c1.id, %{reason: "bad"})
        assert {:ok, %Item{version: 2}} = @domain.check(c.admin, c.c1.id, %{reason: "good"})
      end

      test "a create that accepts nothing inserts the defaults", c do
        assert {:ok, %Item{status: :open, subject: nil}} = @domain.blank(c.admin, %{subject: "ignored"})
      end
    end

    describe "events of a custom write" do
      test "rows follow their last write and a nested silent operation contributes none", c do
        a = c.c1.id
        b = c.c2.id
        input = %{sequence: [a, b, a], silent: c.c3.id}
        assert {:ok, :ok} = @domain.revise(c.admin, [where: expr(true)], input)
        assert_received {:roost_event, %{operation: :revise, ids: [^b, ^a], rows: rows}}
        assert [%Item{id: ^b, version: 2}, %Item{id: ^a, version: 3}] = rows
        assert {:ok, %Item{version: 4}} = @domain.get(c.admin, c.c3.id)
        refute_received {:roost_event, _}
      end

      test "carry the rows written through the target, once, as last written", c do
        assert {:ok, :ok} = @domain.custom(c.agent, c.c1.id)
        assert_received {:roost_event, %{operation: :custom, ids: [id], rows: [row]}}
        assert id == c.c1.id
        assert %Item{version: 3, notes: "secret"} = row
        refute_received {:roost_event, _}
      end

      test "carry the id of a deleted row", c do
        id = c.c1.id
        assert {:ok, {:deleted, ^id}} = @domain.erase(c.admin, id)
        assert_received {:roost_event, %{kind: :delete, ids: [^id], rows: [%Item{}]}}
      end

      test "take the id from the result when the target was not written", c do
        id = c.c1.id
        assert {:ok, %Roost.NotVisible{}} = @domain.quiet(c.admin, id)
        assert_received {:roost_event, %{ids: [^id], rows: []}}
      end
    end

    describe "Roost.Target.to_query/1" do
      defp target(c, target, opts \\ []) do
        struct(
          %Roost.Target{repo: @repo, scope: c.admin, schema: Case, ability: :bump_case, target: target},
          opts
        )
      end

      defp found(target), do: target |> Roost.Target.to_query() |> @repo.all() |> Enum.map(& &1.id) |> Enum.sort()

      test "every filter in a query narrows a target, even together with a declared guard", c do
        require Roost.Query, as: Q

        assert found(target(c, Q.new(Case))) == found(target(c, where: expr(true)))
        either = Q.where(Case, priority in [:low, :high])
        assert found(target(c, either)) == [c.c1.id, c.c2.id]
        high = Q.where(either, priority != :low)
        assert found(target(c, high)) == [c.c2.id]
        assert found(target(c, high, where: expr(priority == :low))) == []
        assert found(target(c, Q.where(high, priority == :low))) == []
      end

      test "takes every target a write takes", c do
        require Roost.Query
        assert found(target(c, to_string(c.c1.id))) == [c.c1.id]
        assert found(target(c, [c.c1, to_string(c.c2.id), c.c1.id])) == [c.c1.id, c.c2.id]
        assert found(target(c, Roost.Query.where(Case, priority == :low))) == [c.c1.id]
        assert found(target(c, [where: expr(priority == arg.p)], args: %{p: :high})) == [c.c2.id]
        assert found(target(c, [where: expr(priority in arg.p)], args: %{p: [nil, :high]})) == [c.c2.id]
        assert found(target(c, "not an id")) == []
      end

      test "strict mode still checks what is joined to it", c do
        q = Roost.Target.to_query(target(c, c.c1.id))
        joined = from(x in q, join: a in Agent, on: a.id == x.agent_id)
        assert_raise ArgumentError, ~r/strict mode: .*Agent/, fn -> @repo.all(joined) end
        through = from(x in q, join: a in assoc(x, :agent))
        assert_raise ArgumentError, ~r/strict mode: .*Agent/, fn -> @repo.all(through) end
        assert [%Case{}] = @repo.all(joined, trusted: true)
      end
    end
  end
end

defmodule Roost.EdgeTest.LogicalScope do
  use Roost.Scope, actor: :user, tenant: :org_id, required: [:tenant, actor: [:id, :role]]
  defstruct [:user, :org_id, :now]
end

defmodule Roost.EdgeTest.Declarations do
  use ExUnit.Case, async: true
  alias Roost.EdgeTest.LogicalScope
  alias Roost.Test.CompileError

  @item "Roost.EdgeTest.Item"

  test "required: facts are checked under the names the documentation uses" do
    scope = %LogicalScope{user: %{id: 1, role: nil}}
    assert_raise ArgumentError, ~r/required fact org_id is nil/, fn -> Roost.Scope.fetch!(scope, [:tenant]) end
    assert_raise ArgumentError, ~r/required fact user.role is nil/, fn -> Roost.Scope.fetch!(scope, [:actor, :role]) end
    assert Roost.Scope.fetch!(scope, [:actor, :id]) == 1
  end

  describe "a schema is refused when" do
    for {label, body, message} <- [
          {"hide masks a derived field", "derive :b, :integer, a + 1\nend\nhide :b, unless: actor.x",
           "b is not a column"},
          {"a field is hidden twice", "end\nhide :a, unless: actor.x\nhide :a, unless: actor.y", "hides [:a] twice"},
          {"Elixir-computed fields are computed from each other",
           "derive :b, :integer, from: [:c], with: &Roost.EdgeTest.Fun.twice/2\nderive :c, :integer, from: [:b], with: &Roost.EdgeTest.Fun.twice/2\nend",
           "cyclic reference"},
          {"a derived field is called with an argument it lacks",
           "derive :b, :integer, a + arg.n, args: [n: :integer]\nderive :c, :integer, b(m: 1)\nend",
           "b has no arguments [:m]"},
          {"ago has an unknown unit", "derive :b, :utc_datetime, ago(a, :fortnight)\nend", "ago takes one of"},
          {"a rule reads a field the schema lacks", "end\npermit :read, owner_id == actor.id", "has no field owner_id"},
          {"a rule names no ability", "end\npermit [], true", "permit names no ability"},
          {"a rule is no condition", "end\npermit :read, to: :admin", "expected a boolean condition"},
          {"a rule is Elixir that gives no expression", "end\npermit :read, String.length(\"x\")", "takes a condition"},
          {"a mask is Elixir that gives no expression", "end\nhide :a, unless: String.length(\"x\")",
           "takes a condition"},
          {"derive has an unknown option", "derive :b, :integer, a, arg: [n: :integer]\nend", "unknown keys [:arg]"}
        ] do
      test label do
        message =
          CompileError.message("""
          use Roost.Schema
          schema "x" do
          field :a, :integer
          #{unquote(body)}
          """)

        assert message =~ unquote(message)
      end
    end

    test "use Roost.Schema is misspelled, which would drop the tenant" do
      assert CompileError.message("use Roost.Schema, tenants: :tenant_id") =~ "unknown keys [:tenants]"
    end
  end

  describe "a domain is refused when" do
    for {label, body, message} <- [
          {"a field is in set: and accept:", "update :touch, ITEM, accept: [:subject], set: [subject: \"x\"]",
           "[:subject] would be written twice"},
          {"a transition sets its own field",
           "transition :touch, ITEM, :status, from: :open, to: :closed, set: [status: :open]",
           "[:status] would be written twice"},
          {"a transition names a state the enum lacks", "transition :touch, ITEM, :status, from: :opne, to: :closed",
           ":opne is not a value"},
          {"a transition starts from nil", "transition :touch, ITEM, :status, from: nil, to: :closed",
           "from: holds nil, which never matches"},
          {"a transition has nil among its states", "transition :touch, ITEM, :status, from: [nil, :open], to: :closed",
           "where: is_nil(status)"},
          {"set: gives the tenant", "update :touch, ITEM, set: [tenant_id: 2]", "tenant_id is the tenant field"},
          {"set: reads another table",
           "update :touch, Roost.Test.Desk.Case, ability: :bump_case, set: [subject: agent.name]",
           "may only read the row's own columns"},
          {"load: names nothing", "read :all_items, ITEM, load: [:nothing]",
           "no derived field or relationship nothing"},
          {"load: can: depends on arguments",
           "read :all_items, Roost.Test.Desk.Agent, load: [can: [:touch]]\nupdate :touch, Roost.Test.Desk.Agent, args: [n: :string], where: exists(cases, subject == arg.n), set: [name: \"x\"]",
           "precondition reads its arguments"},
          {"an argument has an unknown option",
           "update :touch, ITEM, args: [n: [type: :string, requird: true]], set: [subject: arg.n]",
           "unknown argument options [:requird]"}
        ] do
      test label do
        body = String.replace(unquote(body), "ITEM", @item)
        assert CompileError.domain(body) =~ unquote(message)
      end
    end
  end

  test "^ splices a value into a list, and a regex option leaves the OpenAPI pattern out" do
    import Roost.Expr, only: [expr: 1]
    y = 2
    assert expr(a in [1, ^y]) == {:op, :in, [{:ref, [], :a}, {:lit, [1, 2]}]}
    [name: spec] = Roost.Args.specs(name: [type: :string, format: ~r/^a$/i])
    assert spec.constraints[:format] == {"^a$", [:caseless]}
  end
end

defmodule Roost.EdgeTest.StrictInteger do
  use Ecto.Type
  def type, do: :integer
  def cast(v) when is_integer(v), do: {:ok, v}
  def cast(_), do: {:error, message: "bad"}
  def load(v), do: {:ok, v}
  def dump(v), do: {:ok, v}
end

defmodule Roost.EdgeTest.CustomKey do
  use ExUnit.Case, async: false

  test "a custom type cannot be an implicit comparison key" do
    assert Roost.Test.CompileError.message("""
           use Roost.Schema
           @primary_key {:id, Roost.EdgeTest.StrictInteger, autogenerate: false}
           schema "desk_cases" do
             field :subject, :string
           end
           permit :touch, actor.ok
           """) =~ "expected an exact key"
  end
end
