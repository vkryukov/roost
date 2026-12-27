# A write with nothing to set, and a scoped query that locks its rows. Every test runs against
# SQLite, and against PostgreSQL too when ROOST_PG=1.

# A rule with an `or` around the relationship: PostgreSQL has to keep the outer join.
defmodule Roost.EmptyWriteTest.SharedCase do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:notes, :string)
    belongs_to(:agent, Roost.Test.Desk.Agent)
  end

  permit :read, actor.role == :admin
  permit :read, agent_id == actor.id or agent.team == actor.team
  hide :notes, unless: actor.role == :admin
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.EmptyWriteTest, name) do
    use ExUnit.Case, async: false
    import Ecto.Query, only: [from: 2]
    import Roost.Expr, only: [expr: 1]
    alias Roost.EmptyWriteTest.SharedCase
    alias Roost.Test.Desk.{Agent, Case}

    @moduletag tags
    @repo repo
    @desk Module.concat(Roost.Test.Desk, name)

    setup do: Roost.Test.DeskSeed.seed(@repo)

    defp row(id), do: @repo.get!(Case, id, trusted: true)

    test "an update given no accepted field changes nothing and returns the row", c do
      before = row(c.c1.id)

      for params <- [%{}, %{"priority" => "urgent"}] do
        assert {:ok, %Case{subject: "refund", notes: nil}} = @desk.retitle_case(c.agent, c.c1.id, params)
      end

      assert row(c.c1.id) == before
    end

    test "an update given no accepted field is refused like any other", c do
      # c3 is Ben's: not readable. A viewer reads nothing. c5 is another tenant's.
      assert @desk.retitle_case(c.agent, c.c3.id, %{}) == {:error, :not_found}
      assert @desk.retitle_case(c.viewer, c.c1.id, %{}) == {:error, :not_found}
      assert @desk.retitle_case(c.admin, c.c5.id, %{}) == {:error, :not_found}

      # c1 moves to Ivy, of Ada's team: Ada may read it and not retitle it.
      @repo.update_all(from(x in Case, where: x.id == ^c.c1.id), [set: [agent_id: c.ivy.id]], trusted: true)
      assert @desk.retitle_case(c.agent, c.c1.id, %{}) == {:error, :not_allowed}

      # ensure: still holds the row to the declared condition.
      @repo.update_all(from(x in Case, where: x.id == ^c.c2.id), [set: [subject: "forbidden"]], trusted: true)
      assert @desk.retitle_case(c.agent, c.c2.id, %{}) == {:error, :ensure_failed}
    end

    test "an empty set: keeps the contract of every target", c do
      run = &Roost.update(@repo, c.admin, Case, :bump_case, &1, set: [], where: &2)
      ids = [c.c2.id, c.c1.id]

      assert {:ok, rows} = run.(ids, nil)
      assert Enum.map(rows, & &1.id) == ids
      assert run.(ids, expr(priority == :low)) == {:error, :not_found}
      assert run.([where: expr(priority != :urgent)], nil) == {:ok, 3}
    end

    test "a locking query reads what the plain one reads, under the same rules and masks", c do
      for scope <- [c.admin, c.agent, c.ben_scope, c.viewer], schema <- [Case, SharedCase, Agent] do
        ids = fn opts -> @repo.all(from(x in Roost.query(scope, schema, opts), select: x.id, order_by: x.id)) end
        # Without running the lock, which SQLite does not have.
        locking = %{Roost.query(scope, schema, lock: "FOR UPDATE") | lock: nil}
        assert @repo.all(from(x in locking, select: x.id, order_by: x.id)) == ids.([])
      end

      locking = %{Roost.query(c.agent, Case, lock: "FOR UPDATE") | lock: nil}
      assert Enum.map(@repo.all(locking), & &1.notes) == [nil, nil]
    end

    test "an empty update emits the operation's event", c do
      id = c.c1.id
      assert {:ok, _} = @desk.retitle_case(c.agent, id, %{})
      assert_received {:roost_event, %Roost.Event{operation: :retitle_case, ids: [^id], rows: [%Case{notes: "secret"}]}}
    end

    test "Roost.query/3 refuses can, which a subquery cannot carry", c do
      assert_raise ArgumentError, ~r/not can; load it through a domain read/, fn ->
        Roost.query(c.agent, Case, load: [can: [:close_case]])
      end
    end

    test "lock: refuses what still needs a join, and what is not a string", c do
      assert_raise ArgumentError, ~r/lock: cannot be combined/, fn ->
        Roost.query(c.agent, Case, lock: "FOR UPDATE", load: [:label])
      end

      assert_raise ArgumentError, ~r/lock: takes a string/, fn -> Roost.query(c.agent, Case, lock: true) end
    end

    if repo == Roost.Test.PgRepo do
      defp hold(fun) do
        parent = self()

        holder =
          Task.async(fn ->
            @desk.transact(fn ->
              fun.()
              send(parent, :holding)
              receive(do: (:commit -> {:ok, :done}))
            end)
          end)

        assert_receive :holding, 2_000
        holder
      end

      defp locked?(id) do
        free = from(x in Case, where: x.id == ^id, select: x.id, lock: "FOR UPDATE SKIP LOCKED")
        @repo.all(free, trusted: true) == []
      end

      test "a locking query whose rule follows a relationship locks only the rows selected", c do
        # What the option is for: Ecto's lock: around the query meets the rule's outer join.
        assert_raise Postgrex.Error, ~r/nullable side of an outer join/, fn ->
          @repo.all(from(x in Roost.query(c.agent, SharedCase), lock: "FOR UPDATE"))
        end

        query = from(x in Roost.query(c.agent, SharedCase, lock: "FOR UPDATE"), where: x.id == ^c.c1.id)
        holder = hold(fn -> assert [%SharedCase{}] = @repo.all(query) end)

        assert locked?(c.c1.id)
        refute locked?(c.c2.id)
        refute locked?(c.c3.id)
        send(holder.pid, :commit)
        Task.await(holder)
      end

      test "an empty update locks its row and re-checks the rule after a wait", c do
        holder = hold(fn -> assert {:ok, %Case{}} = @desk.retitle_case(c.agent, c.c1.id, %{}) end)
        assert locked?(c.c1.id)
        send(holder.pid, :commit)
        Task.await(holder)

        reassign = from(x in Case, where: x.id == ^c.c1.id)
        holder = hold(fn -> @repo.update_all(reassign, [set: [agent_id: c.ben.id]], trusted: true) end)
        waiting = Task.async(fn -> @desk.retitle_case(c.agent, c.c1.id, %{}) end)
        assert Task.yield(waiting, 300) == nil
        send(holder.pid, :commit)
        Task.await(holder)
        assert Task.await(waiting) == {:error, :not_found}
      end
    end
  end
end

defmodule Roost.BlankArgumentTest do
  use ExUnit.Case, async: true

  @specs Roost.Args.specs(
           note: [type: :string, default: ""],
           limit: [type: :integer, default: 10, min: 1],
           plain: :string,
           needed: [type: :string, required: true]
         )

  test "a blank argument takes its default, and nil without one" do
    for blank <- ["", "  "] do
      assert Roost.Args.cast(@specs, %{"note" => blank, "limit" => blank, "plain" => blank, "needed" => "x"}) ==
               {:ok, %{note: "", limit: 10, plain: nil, needed: "x"}}
    end
  end

  test "a delete with an empty set: does not compile" do
    assert_raise ArgumentError, ~r/would delete nothing/, fn ->
      Code.eval_string("""
      defmodule Roost.EmptyWriteTest.EmptyDelete do
        use Roost.Domain, repo: Roost.Test.SqliteRepo
        delete :drop, Roost.Test.Desk.Case, set: []
      end
      """)
    end
  end

  test "an explicit nil stays nil, and a blank required argument is refused" do
    assert {:ok, %{note: nil, limit: nil}} = Roost.Args.cast(@specs, %{note: nil, limit: nil, needed: "x"})
    assert {:error, cs} = Roost.Args.cast(@specs, %{needed: ""})
    assert Keyword.has_key?(cs.errors, :needed)
  end
end

defmodule Roost.BlankFieldTest do
  use ExUnit.Case, async: true

  defmodule Counted do
    use Ecto.Type
    def type, do: :integer

    def cast(value) do
      send(self(), {:cast, value})
      Ecto.Type.cast(:integer, value)
    end

    def load(value), do: {:ok, value}
    def dump(value), do: {:ok, value}
  end

  defmodule Profile do
    use Roost.Schema

    schema "profiles" do
      field(:name, :string, required: true, default: "new")
      field(:bio, :string, default: "")
      field(:level, :integer, default: 3)
      field(:tags, {:array, :string}, default: ["a"])
      field(:raw, :binary, default: "x")
      field(:space, :binary, default: " ")
      field(:links, {:array, :string}, default: [])
      field(:meta, :map, default: %{})
      field(:tracked, Counted, default: 0)
    end
  end

  @fields [:name, :bio, :level, :tags, :raw, :space, :links, :meta, :tracked]
  defp build(params, opts), do: Roost.Changeset.build(struct(Profile), Profile, @fields, params, opts)
  defp update(params), do: build(params, partial: true)

  test "a custom type sees each submitted value just once, even a default" do
    assert update(%{tracked: "0"}).changes == %{tracked: 0}
    assert_received {:cast, "0"}
    refute_received {:cast, _}
    assert update(%{tracked: "  "}).changes == %{tracked: nil}
  end

  test "a blank in an update clears the field, and one in a create leaves the default" do
    assert update(%{"level" => " ", "bio" => "", "raw" => ""}).changes == %{level: nil, bio: "", raw: nil}
    assert %{level: 3, bio: "", raw: "x"} = Ecto.Changeset.apply_changes(build(%{name: "n", level: "", raw: ""}, []))
  end

  test "a default that is itself empty is what clearing writes" do
    assert update(%{links: "", meta: "", tags: ""}).changes == %{links: [], meta: %{}, tags: nil}
    assert update(%{space: ""}).changes == %{space: nil}
    assert update(%{space: " "}).changes == %{space: " "}
  end

  test "a required field cannot be blanked, whatever its default" do
    assert [name: {"can't be blank", _}] = update(%{name: ""}).errors
    assert update(%{bio: "x"}).valid?
  end

  test "what is not blank stays: a list without its blank members, a space in a binary, bad input" do
    assert update(%{tags: [""], raw: " "}).changes == %{tags: [], raw: " "}
    assert [level: {"is invalid", _}] = update(%{level: "x", bio: ""}).errors
  end
end
