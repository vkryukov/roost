defmodule Roost.ScopedOperationsTest.Input do
  import Ecto.Changeset

  def with_agent(row, params) do
    row |> cast(params, [:subject]) |> cast_assoc(:agent, with: &cast(&1, &2, [:name]))
  end

  def add_agent(cs), do: put_assoc(cs, :agent, %{name: "Ada"})
  def increment(cs), do: update_change(cs, :expected, &(&1 + 1))
end

for {repo, name, tags} <- [{Roost.Test.SqliteRepo, Sqlite, []}, {Roost.Test.PgRepo, Postgres, [postgres: true]}] do
  defmodule Module.concat(Roost.ScopedOperationsTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.Test.Desk.{Agent, Case}
    alias Roost.ScopedOperationsTest.Input
    require Roost.Query

    @open Case |> Roost.Query.where(status == :open) |> Roost.Query.load([:hours_left, can: [:edit]])
    read :agents, Agent, load: [:open_cases, cases: @open]
    read :private, Case, by: :id, where: notes == "secret"
    update :edit, Case, ability: :retitle_case, accept: [:subject]
    create :open, Case, ability: :open_case, changeset: &Input.with_agent/2
    create :add, Case, ability: :open_case, accept: [:subject], validate: &Input.add_agent/1
    update :change, Case, ability: :retitle_case, changeset: &Input.with_agent/2
    update :rename, Case, ability: :retitle_case, accept: [:subject], validate: &Input.add_agent/1

    update :revise, Case,
      ability: :retitle_case,
      args: [expected: [type: :integer, required: true]],
      validate: &Input.increment/1,
      where: version == arg.expected and notes == "secret",
      set: [version: version + 1]

    defoperation guarded(_scope, _target, _args),
      on: Case,
      ability: :retitle_case,
      allow: actor.role == :admin,
      args: [version: [type: :integer, default: 1]],
      where: version == arg.version do
      raise "body ran"
    end
  end

  defmodule Module.concat(Roost.ScopedOperationsTest, name) do
    use ExUnit.Case, async: false
    alias Roost.Test.Desk.{Agent, Case}
    alias Roost.Test.Model.{Item, Parent}
    alias Roost.ScopedOperationsTest.Input
    import Roost.Query
    @repo repo
    @domain Module.concat(Roost.ScopedOperationsTest.Domain, name)
    @moduletag tags

    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    test "association changes are field errors in preview and execution", c do
      params = %{subject: "Hello", agent: %{name: "new"}}

      for op <- [:open, :add, :change, :rename] do
        preview = @domain.changeset(op, c.admin, params)
        assert [agent: {"write related records through child operations", []}] = preview.errors
        args = if op in [:open, :add], do: [c.admin, params], else: [c.admin, c.c1.id, params]
        assert {:error, cs} = apply(@domain, op, args)
        assert cs.errors == preview.errors
      end
    end

    test "kernel inserts also check populated data and deferred changes", c do
      cs = Ecto.Changeset.change(%Case{subject: "Hello"})

      for input <- [
            Input.add_agent(cs),
            Ecto.Changeset.change(%Case{agent: c.ada}),
            Ecto.Changeset.prepare_changes(cs, &Input.add_agent/1)
          ] do
        assert {:error, failed} = Roost.insert(@repo, c.admin, Case, :open_case, input)
        assert [agent: {"write related records through child operations", []}] = failed.errors
      end

      assert @repo.aggregate(Agent, :count, trusted: true) == 4
      assert @repo.aggregate(Case, :count, trusted: true) == 5
    end

    test "declared and caller loads combine, including nested can and Elixir derives", c do
      @repo.update!(Ecto.Changeset.change(c.c3, status: :closed))
      query = Case |> where(priority != :low) |> order_by(desc: :id) |> load([:double_left])
      [ada, ben, ivy] = @domain.agents(c.admin, order_by: [:id], load: [cases: query])
      assert ada.open_cases == 2
      assert [%{id: id, hours_left: 14, double_left: 28, can: %{edit: true}}] = ada.cases
      assert id == c.c2.id
      assert ben.cases == [] and ivy.cases == []

      masked = Case |> where(is_nil(notes)) |> order_by(desc: :id) |> load([:hours_left, can: [:edit]])
      [a, b] = @domain.load(c.agent, [c.ada, c.ben], cases: masked)
      assert Enum.map(a.cases, & &1.id) == [c.c2.id, c.c1.id]
      assert hd(a.cases).can.edit and hd(a.cases).hours_left == 14
      assert b.cases == []
    end

    test "incompatible requests are refused before a read", c do
      asc = order_by(Case, :id)
      desc = order_by(Case, desc: :id)

      for {loads, message} <- [
            {[cases: new(Agent)], ~r/query is over/},
            {[cases: limit(Case, 1)], ~r/limit/},
            {[cases: offset(Case, 0)], ~r/offset/},
            {[cases: asc, cases: desc], ~r/conflicting sorts/},
            {[cases: load(Case, agent: [:overloaded?]), cases: [agent: [overloaded?: [max_open: 4]]]],
             ~r/conflicting derive arguments/}
          ] do
        assert_raise ArgumentError, message, fn -> @domain.agents(c.admin, load: loads) end
      end

      assert [_ | _] = @domain.agents(c.admin, load: [cases: asc, cases: asc])
      scope = %{tenant: 1, actor: %{admin: true, level: 0, parent_id: nil}}

      assert_raise ArgumentError, ~r/preload_order/, fn ->
        Roost.build(scope, Parent, load: [items: order_by(Item, desc: :id)])
      end

      assert %Ecto.Query{} = Roost.build(scope, Parent, load: [items: order_by(Item, :id)])
    end

    test "a write whose guard reads arguments is asked by running it", c do
      args = %{"expected" => "0"}
      assert {:error, _} = @domain.revise(c.agent, c.c1.id, %{expected: 1})
      assert {:error, _} = @domain.revise(c.ben_scope, c.c1.id, args)
      assert {:error, _} = @domain.revise(c.admin, c.c5.id, args)
      assert {:error, :not_found} = @domain.revise(c.admin, "bad", args)
      assert {:error, %Ecto.Changeset{}} = @domain.revise(c.admin, c.c1.id, %{expected: "bad"})
      assert_raise ArgumentError, ~r/precondition reads/, fn -> @domain.can?(c.admin, :revise, c.c1.id) end
      assert {:ok, %{version: 2}} = @domain.revise(c.agent, to_string(c.c1.id), args)
    end

    test "whether a row can be read is a read of its key, under the masked filter", c do
      readable? = fn scope, id -> match?({:ok, _}, @domain.private(scope, id, only: :id)) end
      assert readable?.(c.admin, to_string(c.c1.id))
      refute readable?.(c.agent, c.c1.id)
      refute readable?.(c.viewer, c.c1.id)
      for id <- [nil, "bad", -1, c.c5.id], do: refute(readable?.(c.admin, id))
    end
  end
end

defmodule Roost.ScopedOperationsTest.Declarations do
  use ExUnit.Case, async: false

  test "declared child filters and sorts are checked against the child schema" do
    for query <- ["where(Case, team == \"tech\")", "order_by(Case, :team)"] do
      message =
        Roost.Test.CompileError.domain("""
        alias Roost.Test.Desk.{Agent, Case}
        import Roost.Query
        read :agents, Agent, load: [cases: #{query}]
        """)

      assert message =~ "Case has no field team"
    end
  end
end
