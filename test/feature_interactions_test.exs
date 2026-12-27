# Features used together: gates, lists, constants, instants, relationships, loads, writes and pages.
# Anything that reaches SQL runs against SQLite, and against PostgreSQL too when ROOST_PG=1.
defmodule Roost.InteractionTest.Agent do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_agents" do
    field(:name, :string)
    field(:team, :string)
    has_many(:cases, Roost.InteractionTest.Case, foreign_key: :agent_id)
    has_many(:closed_cases, Roost.InteractionTest.Case, foreign_key: :agent_id, where: [status: :closed])
    has_many(:notes, through: [:cases, :case_notes])
    many_to_many(:friends, Roost.InteractionTest.Agent, join_through: "friends")

    derive :n, :integer, count(cases)
    derive :over?, :boolean, n >= arg.max, args: [max: [type: :integer, default: 2, min: 1]]
  end

  permit :read, actor.role in [:admin, :agent]
end

defmodule Roost.InteractionTest.Case do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:subject, :string)
    field(:status, Ecto.Enum, values: [:open, :closed], default: :open)
    field(:priority, Ecto.Enum, values: [:low, :normal, :high, :urgent])
    field(:sla_hours, :integer, default: 24, in: 1..720)
    field(:version, :integer, default: 1)
    field(:notes, :string)
    field(:deleted_at, :utc_datetime)
    belongs_to(:agent, Roost.InteractionTest.Agent)
    has_many(:case_notes, Roost.InteractionTest.Note)
    timestamps()

    derive :live?, :boolean, is_nil(deleted_at)
    derive :title, :string, coalesce(subject, "NONE")
    derive :rank, :string, if(actor.role == :admin, do: "top", else: "other")
  end

  permit :read, actor.role in [:admin, :agent]
  permit [:open, :retitle, :tidy, :drop, :trim], actor.role in [:admin, :agent]
  hide :notes, unless: actor.role == :admin
  hide :sla_hours, unless: actor.role == :admin
  hide :version, unless: actor.role == :admin
  hide :tenant_id, unless: actor.role == :nobody
end

defmodule Roost.InteractionTest.Note do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_notes" do
    field(:body, :string)
    belongs_to(:case, Roost.InteractionTest.Case)
    derive :title, :string, case.title
    derive :agent_cases, :integer, case.agent.n
  end

  permit :read, case.live?
end

defmodule Roost.InteractionTest.Fun do
  def trim(cs), do: Ecto.Changeset.update_change(cs, :subject, &String.trim/1)
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.InteractionTest.Domain, name) do
    use Roost.Domain, repo: repo, notify: [Roost.Test.Desk.Events]
    alias Roost.InteractionTest.{Agent, Case}

    read :cases, Case, order_by: [desc: :id], limit: 3
    read :secrets, Case, where: notes == "secret"
    read :card, Case, by: :id, load: [agent: [:n]]
    create :open, Case, accept: [:subject]
    update :retitle, Case, accept: [:subject]

    update :trim, Case,
      args: [subject: :string],
      validate: &Roost.InteractionTest.Fun.trim/1,
      set: [subject: arg.subject]

    delete :drop, Case

    defoperation tidy(_scope, cases, _args), on: Case, allow: true, target: :many, returns: {:array, Case} do
      {:ok, Enum.map(cases.target, &%Roost.NotVisible{id: &1})}
    end

    defoperation agents_only(_scope, _args), allow: actor.role == :agent, returns: :ok do
      {:ok, :ok}
    end

    defoperation no_id(_scope, _args), allow: true, returns: :uuid do
      {:ok, nil}
    end
  end

  defmodule Module.concat(Roost.InteractionTest, name) do
    use ExUnit.Case, async: false
    import Roost.Expr, only: [expr: 1]
    require Ecto.Query
    alias Roost.InteractionTest.{Agent, Case, Note}
    alias Roost.Test.QueryCount

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.InteractionTest.Domain, name)

    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    defp n(scope, e, schema \\ Case), do: length(Roost.all(@repo, scope, schema, where: e))
    # The bodies of the notes a rule, which reads in trusted mode, would match.
    defp trusted(scope, e) do
      c = %Roost.Compiler{schema: Note, as: :roost, scope: scope, mode: :trusted}
      {q, d} = Roost.Compiler.pred(Ecto.Query.from(x in Note, as: :roost), c, e)
      q |> Roost.Compiler.where_(d) |> @repo.all(trusted: true) |> Enum.map(& &1.body) |> Enum.sort()
    end

    defp actor(scope, facts), do: %{scope | user: Map.merge(scope.user, facts)}

    describe "a gate" do
      test "admits by the condition it names", c do
        assert @domain.agents_only(c.agent) == {:ok, :ok}
        assert @domain.agents_only(c.viewer) == {:error, :not_allowed}
      end
    end

    describe "a derived field of a related row that does not exist" do
      setup c do
        @repo.update_all(Case, [set: [deleted_at: c.admin.now]], trusted: true)

        for {body, id} <- [{"stray", c.c5.id}, {"orphan", nil}, {"deleted", c.c1.id}],
            do: @repo.insert!(%Note{tenant_id: 1, body: body, case_id: id})

        :ok
      end

      test "grants nothing, and holds under not", c do
        assert Roost.all(@repo, c.admin, Note) == []
        trusted = fn e -> trusted(c.admin, e) end
        assert trusted.(expr(case.live?)) == []
        assert trusted.(expr(not case.live?)) == ["deleted", "orphan", "stray"]
      end

      test "is nil as a value, a count included", c do
        @repo.update_all(Case, [set: [deleted_at: nil]], trusted: true)
        @repo.insert!(%Note{tenant_id: 1, body: "unassigned", case_id: c.c4.id})

        assert [%{title: "orphan", agent_cases: nil}, %{title: "refund", agent_cases: 2}] =
                 @repo
                 |> Roost.all(c.admin, Note, load: [:title, :agent_cases])
                 |> Enum.sort_by(& &1.title)

        # The columns of a missing row are nil themselves, so this still finds the stray ones.
        trusted = fn e -> trusted(c.admin, e) end
        assert trusted.(expr(is_nil(case.subject))) == ["orphan", "stray"]
        assert trusted.(expr(is_nil(case.title))) == ["orphan", "stray"]
      end
    end

    describe "can" do
      test "refuses a read and an operation with no row", c do
        for name <- [:secrets, :cases, :agents_only] do
          assert_raise ArgumentError, ~r/not a write on a row/, fn -> @domain.can?(c.agent, name, c.c1.id) end
        end

        assert_raise ArgumentError, ~r/not a write on a row/, fn ->
          @domain.cases(c.agent, load: [can: [:secrets]])
        end
      end
    end

    describe "in" do
      test "takes a list from the actor, the scope or an argument", c do
        allowed = fn list -> actor(c.admin, %{allowed: list}) end
        assert n(allowed.([:open]), expr(status in actor.allowed)) == 4
        assert n(allowed.([:closed, nil]), expr(status in actor.allowed)) == 0
        assert n(allowed.([]), expr(status in actor.allowed)) == 0
        assert n(allowed.(nil), expr(status in actor.allowed)) == 0
        assert n(allowed.(nil), expr(status not in actor.allowed)) == 4

        assert_raise ArgumentError, ~r/does not hold a list/, fn ->
          n(allowed.(:open), expr(status in actor.allowed))
        end
      end

      test "compares constants as == does", c do
        assert n(c.admin, expr(1 in ^[1.0])) == 4
        assert n(c.admin, expr(1 not in ^[2, 3.0])) == 4

        assert_raise ArgumentError, ~r/decimal/, fn ->
          n(c.admin, expr(^Decimal.new("1") in ^[Decimal.new("2"), Decimal.new("1.0")]))
        end

        assert n(c.admin, expr(^~U[2026-01-01 00:00:00Z] in ^[~U[2026-01-01 00:00:00.000000Z]])) == 4
        assert n(c.admin, expr(^~U[2026-01-01 00:00:00Z] not in ^[~U[2026-01-01 00:00:00.5Z]])) == 4
        assert_raise ArgumentError, ~r/cannot compare/, fn -> n(c.admin, expr("banned" not in [:banned])) end
      end
    end

    describe "constants" do
      test "of kinds that do not compare raise, on either database", c do
        for e <- [
              expr("5" == 5),
              expr(not ("abc" == 5)),
              expr(^~D[2026-01-01] == ^~U[2026-01-01 00:00:00Z]),
              expr(^~N[2026-01-01 00:00:00] < ^~U[2026-01-01 00:00:00Z])
            ] do
          assert_raise ArgumentError, ~r/cannot compare/, fn -> n(c.admin, e) end
        end

        assert_raise ArgumentError, ~r/decimal/, fn -> n(c.admin, expr(5 == ^Decimal.new("5.0"))) end
        assert_raise ArgumentError, ~r/decimal/, fn -> n(c.admin, expr(5 == ^Decimal.new("5.5"))) end
        assert_raise ArgumentError, ~r/decimal/, fn -> n(c.admin, expr(^Decimal.new("10") > 9.5)) end
      end

      test "with a fraction compare with an integer column as numbers", c do
        assert n(c.admin, expr(version < 1.5)) == 4
        assert n(c.admin, expr(1.5 > version)) == 4
        assert n(c.admin, expr(version == 1.0)) == 4
        assert n(c.admin, expr(version == 1.5)) == 0
        assert n(c.admin, expr(not (version == 1.5))) == 4
        assert_raise ArgumentError, ~r/decimal/, fn -> n(c.admin, expr(version < ^Decimal.new("1.5"))) end
        assert n(c.admin, expr(version in ^[1.5, 1])) == 4
        assert n(c.admin, expr(version in ^[1.5, 2])) == 0

        assert_raise ArgumentError, ~r/decimal/, fn ->
          n(c.admin, expr(version + ^Decimal.new("1.5") == ^Decimal.new("2.5")))
        end

        assert n(c.admin, expr(version + 1.5 > 2)) == 4
      end

      test "that are decimals cannot be combined with a float column", _c do
        alias Roost.Test.Agg.Item
        @repo.delete_all(Item, trusted: true)
        @repo.insert!(%Item{tenant_id: 1, x: 2.5, public: true})
        scope = %{actor: %{role: :admin}, tenant: 1}
        half = Decimal.new("1.5")

        for e <- [
              expr(x + ^half == 4.0),
              expr(^half + x > 4.5),
              expr(x * ^half > 3),
              expr(x > ^half),
              expr(x in ^[half, Decimal.new("2.5")])
            ] do
          assert_raise ArgumentError, ~r/decimal/, fn -> n(scope, e, Item) end
        end
      end
    end

    # inserted_at is 02:00:00 on every row.
    describe "an instant with a fraction against a column kept to the second" do
      test "keeps its fraction, whichever side it is on", c do
        half = ~U[2026-12-17 02:00:00.500000Z]
        before = ~U[2026-12-17 01:59:59.500000Z]

        for {e, rows} <- [
              {expr(inserted_at < ^half), 4},
              {expr(inserted_at <= ^half), 4},
              {expr(inserted_at > ^half), 0},
              {expr(inserted_at >= ^half), 0},
              {expr(inserted_at == ^half), 0},
              {expr(inserted_at != ^half), 4},
              {expr(^half > inserted_at), 4},
              {expr(^half >= inserted_at), 4},
              {expr(^half < inserted_at), 0},
              {expr(^half <= inserted_at), 0},
              {expr(inserted_at > ^before), 4},
              {expr(inserted_at >= ^before), 4},
              {expr(inserted_at < ^before), 0},
              {expr(inserted_at <= ^before), 0},
              {expr(not (inserted_at >= ^half)), 4},
              {expr(inserted_at in ^[half]), 0},
              {expr(inserted_at not in ^[half, before]), 4},
              {expr(inserted_at in ^[half, ~U[2026-12-17 02:00:00Z]]), 4}
            ] do
          assert {Roost.Expr.format(e), n(c.admin, e)} == {Roost.Expr.format(e), rows}
        end
      end

      test "ago with a constant count is exact at the boundary", c do
        for {e, rows} <- [
              {expr(inserted_at == ago(10, :hour)), 4},
              {expr(inserted_at >= ago(10, :hour)), 4},
              {expr(inserted_at > ago(10, :hour)), 0},
              {expr(inserted_at < ago(10, :hour)), 0},
              {expr(inserted_at > ago(36_000_001, :millisecond)), 4},
              {expr(inserted_at > ago(1, :month)), 4},
              {expr(inserted_at > ago(^nil, :month)), 0}
            ] do
          assert {Roost.Expr.format(e), n(c.admin, e)} == {Roost.Expr.format(e), rows}
        end

        # A month before 31 March is the end of February everywhere, not 3 March.
        march = %{c.admin | now: ~U[2026-03-31 00:00:00Z]}
        assert n(march, expr(^~U[2026-02-28 00:00:00Z] == ago(1, :month))) == 4
      end
    end

    # Each of these was found by test/property_test.exs.
    test "mixed row precisions and fractional times are refused", c do
      alias Roost.Test.Agg.Item
      @repo.delete_all(Item, trusted: true)
      noon = ~N[2026-12-17 12:00:00]

      @repo.insert!(%Item{
        tenant_id: 1,
        public: true,
        n: 1,
        t: ~T[12:00:00],
        naive: noon,
        naive_us: %{noon | microsecond: {0, 6}}
      })

      scope = %{actor: %{role: :admin}, tenant: 1, now: c.admin.now}

      for e <- [
            expr(naive == naive_us),
            expr(naive < naive_us),
            expr(not (naive >= naive_us)),
            expr(t < ^~T[12:00:00.5]),
            expr(t == ^~T[12:00:00.5])
          ] do
        assert_raise ArgumentError, fn -> n(scope, e, Item) end
      end

      assert n(scope, expr(naive_us == ^noon), Item) == 1

      assert_raise ArgumentError, ~r/invalid value for :time/, fn ->
        n(scope, expr(if(public, do: t, else: ^~T[12:00:00.5]) == t), Item)
      end
    end

    test "ago counts months by a fact and not by a column", c do
      assert n(c.admin, expr(inserted_at > ago(1, :month))) == 4

      assert_raise ArgumentError, ~r/ago counts months only/, fn ->
        n(c.admin, expr(inserted_at > ago(version, :month)))
      end
    end

    describe "a value that is not a plain column" do
      test "refuses the fraction of an instant in a whole-second branch", c do
        half = ~U[2026-12-17 02:00:00.500000Z]

        assert_raise ArgumentError, ~r/invalid value for :utc_datetime/, fn ->
          n(c.admin, expr(if(status == :open, do: ^half, else: inserted_at) > inserted_at))
        end

        assert_raise ArgumentError, ~r/invalid value for :utc_datetime/, fn ->
          n(c.admin, expr(coalesce(deleted_at, ^half) > inserted_at))
        end

        assert_raise ArgumentError, ~r/invalid value for :utc_datetime/, fn ->
          n(c.admin, expr(coalesce(deleted_at, ^half) == ^half))
        end
      end

      test "ties with ago counted by a column", c do
        @repo.update_all(Case, [set: [sla_hours: 10]], trusted: true)
        assert n(c.admin, expr(inserted_at == ago(sla_hours, :hour))) == 4
        assert n(c.admin, expr(inserted_at > ago(sla_hours, :hour))) == 0
        assert n(c.admin, expr(inserted_at <= ago(sla_hours, :hour))) == 4
      end

      test "is not typed by the column it decides for", c do
        one = expr(if(status == :open, do: 1, else: 2) == 1)

        assert {:ok, %{subject: "yes"}} =
                 Roost.update(@repo, c.admin, Case, :retitle, c.c1.id,
                   set: [subject: expr(if ^one, do: "yes", else: "no")]
                 )
      end
    end

    test "can is a boolean when its rule is a list", c do
      rows = Roost.all(@repo, c.admin, Case, load: [can: [retitle: expr(priority in [:low, :high])]], order_by: [:id])
      assert Enum.map(rows, & &1.can.retitle) == [true, true, false, false]
    end

    describe "a value that is known" do
      test "folds when every branch is masked, so it has no type to guess", c do
        assert n(c.agent, expr(coalesce(sla_hours, version) == 5)) == 0
        assert n(c.agent, expr(if(status == :open, do: sla_hours, else: version) == 5)) == 0
        assert n(c.agent, expr(is_nil(coalesce(sla_hours, version)))) == 4
        assert n(c.agent, expr(coalesce(sla_hours, 7) == 7)) == 4
        assert n(c.admin, expr(coalesce(sla_hours, 7) == 24)) == 4
      end

      test "decides a branch without compiling the other", c do
        assert n(c.admin, expr(if(actor.role == :admin, do: version, else: scope.missing) == 1)) == 4
        assert n(c.admin, expr(coalesce(actor.role, scope.missing) == :admin)) == 4

        dead = Roost.build(c.admin, Case, where: expr(if(actor.role == :admin, do: subject, else: agent.name) != "x"))
        assert dead.joins == []
      end

      test "does not select a visible column twice", c do
        selects = fn scope -> inspect(Roost.build(scope, Case)) end
        refute selects.(c.admin) =~ "notes:"
        assert selects.(c.agent) =~ "notes:"
      end
    end

    describe "a relationship" do
      test "to many rows is not a path", c do
        assert_raise ArgumentError, ~r/is many rows/, fn -> n(c.admin, expr(cases.status == :open), Agent) end
      end

      test "with its own where:, or through another table, is not followed", c do
        for e <- [expr(exists(closed_cases, true)), expr(count(closed_cases) > 0)],
            do: assert_raise(ArgumentError, ~r/has its own where:/, fn -> n(c.admin, e, Agent) end)

        for e <- [expr(friends.name == "x"), expr(exists(notes, true))],
            do: assert_raise(ArgumentError, ~r/goes through another table/, fn -> n(c.admin, e, Agent) end)

        assert_raise ArgumentError, ~r/load those relationships, nested/, fn ->
          Roost.all(@repo, c.admin, Agent, load: [:notes])
        end

        assert [_ | _] = Roost.all(@repo, c.admin, Agent, load: [:closed_cases])
      end
    end

    describe "a result" do
      test "that is nil does not match a typed one", c do
        assert_raise ArgumentError, ~r/result does not match/, fn -> @domain.no_id(c.admin) end
      end

      test "of many rows may hold a marker", c do
        assert {:ok, [%Roost.NotVisible{}, %Roost.NotVisible{}]} = @domain.tidy(c.admin, [c.c1.id, c.c2.id])
      end
    end

    describe "loads" do
      test "a relationship named twice is loaded once, with both asks", c do
        assert {:ok, row} = @domain.card(c.admin, c.c1.id, load: [:agent, agent: [:over?]])
        assert %{name: "Ada", n: 2, over?: true} = row.agent
      end

      test "can: answers add up", c do
        assert [row | _] = @domain.cases(c.admin, load: [can: [:retitle], can: [:drop]])
        assert row.can == %{retitle: true, drop: true}
        assert @domain.load(c.admin, row, can: [:trim]).can == %{retitle: true, drop: true, trim: true}
      end
    end

    describe "a derived field's arguments" do
      test "are cast and checked", c do
        assert n(c.admin, expr(over?(max: 1)), Agent) == 2
        assert n(c.admin, expr(over?(max: "1")), Agent) == 2

        for max <- ["abc", -999],
            do: assert_raise(ArgumentError, ~r/invalid arguments/, fn -> n(c.admin, expr(over?(max: ^max)), Agent) end)
      end
    end

    describe "a write" do
      test "refuses an option given twice and an ensure: after a hard delete", c do
        assert_raise ArgumentError, ~r/given twice/, fn ->
          Roost.update(@repo, c.admin, Case, :retitle, c.c1.id,
            where: expr(status == :open),
            where: expr(false),
            set: [subject: "x"]
          )
        end

        assert_raise ArgumentError, ~r/unknown delete options \[:ensure\]/, fn ->
          Roost.delete(@repo, c.admin, Case, :drop, c.c1.id, ensure: expr(false))
        end
      end

      test "refuses a query whose limit, order or load it would ignore", c do
        import Roost.Query, only: [where: 2, limit: 2]
        open = where(Case, status == :open)
        write = &Roost.update(@repo, c.admin, Case, :retitle, &1, set: [subject: "x"])
        assert_raise ArgumentError, ~r/not \[:limit\]/, fn -> write.(limit(open, 1)) end
        assert {:ok, 4} = write.(open)
      end

      test "refuses a set: that reads another table", c do
        for e <- [
              expr(if exists(agent, team == "billing"), do: "B", else: "O"),
              expr(if agent.team == "billing", do: "B", else: "O")
            ] do
          assert_raise ArgumentError, ~r/only read the row's own columns/, fn ->
            Roost.update(@repo, c.admin, Case, :retitle, c.c1.id, set: [subject: e])
          end
        end
      end

      test "leaves a caller's transaction usable after invalid input", c do
        assert {:ok, :handled} =
                 @domain.transact(fn ->
                   {:error, %Ecto.Changeset{}} = @domain.retitle(c.admin, c.c1.id, %{subject: 5})
                   {:error, %Ecto.Changeset{}} = @domain.open(c.admin, %{subject: 5})
                   {:ok, _} = @domain.retitle(c.admin, c.c1.id, subject: "kept")
                   {:ok, :handled}
                 end)

        assert {:ok, %{subject: "kept"}} = @domain.card(c.admin, c.c1.id)
        assert {0, {:error, _}} = QueryCount.count(@repo, fn -> @domain.open(c.admin, %{subject: 5}) end)
      end

      test "gets the arguments as validate: leaves them", c do
        assert {:ok, %{subject: "trimmed"}} = @domain.trim(c.admin, c.c1.id, %{subject: "  trimmed "})
      end
    end

    test "an event of a scope without a tenant reports none" do
      scope = %{actor: %{id: 1, role: :agent}}
      assert {:ok, :ok} = @domain.agents_only(scope)
      assert_received {:roost_event, %{operation: :agents_only, tenant: nil, actor: %{id: 1}}}
    end

    describe "a page" do
      test "refuses a limit or an offset of its own, and drops the read's", c do
        for key <- [:limit, :offset],
            do:
              assert_raise(ArgumentError, ~r/does not combine with page:/, fn ->
                @domain.cases(c.admin, [{key, 1}, {:page, [limit: 1]}])
              end)

        page = @domain.cases(c.admin, page: [limit: 4])
        assert Enum.map(page.entries, & &1.id) == Enum.map([c.c4, c.c3, c.c2, c.c1], & &1.id)
        assert length(@domain.cases(c.admin, order_by: [])) == 3
        assert hd(@domain.cases(c.admin, order_by: [])).id == c.c4.id
      end

      test "refuses a cursor that is not text", c do
        for cursor <- [5, %{"a" => "b"}],
            do:
              assert_raise(ArgumentError, "invalid page cursor", fn ->
                @domain.cases(c.admin, page: [limit: 1, after: cursor])
              end)
      end
    end

    test "a hidden tenant column reads as nil and breaks nothing", c do
      assert {:ok, %{subject: "new", tenant_id: nil}} = @domain.retitle(c.admin, c.c1.id, %{subject: "new"})
      assert @domain.load(c.admin, %{c.c1 | __struct__: Case}, [:agent]).agent.name == "Ada"
    end

    test "a name folded out of a string derive still compares with a string", c do
      assert n(c.admin, expr(rank == "top")) == 4
      assert n(c.agent, expr(rank == "top")) == 0
    end

    test "a column that is not boolean is not a condition", c do
      assert_raise ArgumentError, ~r/subject is of type :string, not a condition/, fn -> n(c.admin, expr(subject)) end
      assert_raise ArgumentError, ~r/not a condition/, fn -> n(c.admin, expr(agent.name)) end
    end

    test "strict mode leaves a query with no source to Ecto and sees through a relationship" do
      require Ecto.Query
      # Ecto refuses it, with an error that says why.
      assert_raise Ecto.QueryError, ~r/must have a from/, fn -> @repo.one(Ecto.Query.select(%Ecto.Query{}, [], 1)) end

      assert_raise ArgumentError, ~r/strict mode: Roost.InteractionTest.Case/, fn ->
        Roost.Strict.check!(
          Ecto.Query.from(a in {"plain", Roost.InteractionTest.Open}, join: x in assoc(a, :notes), select: x.id),
          []
        )
      end

      assert_raise ArgumentError, ~r/strict mode: Roost.InteractionTest.Note/, fn ->
        Roost.Strict.check!(
          Ecto.Query.from(a in Roost.InteractionTest.Open, join: x in assoc(a, :peers), select: x.id),
          []
        )
      end
    end
  end
end

# A schema Roost does not protect, with a `through` over one it does.
defmodule Roost.InteractionTest.Open do
  use Roost.Schema

  schema "plain" do
    has_many(:cases, Roost.InteractionTest.Case, foreign_key: :agent_id)
    has_many(:notes, through: [:cases, :case_notes])
    many_to_many(:peers, Roost.InteractionTest.Open, join_through: Roost.InteractionTest.Note)
  end
end

defmodule Roost.InteractionTest.DeclarationTest do
  use ExUnit.Case, async: false
  import Roost.Expr, only: [expr: 1]
  alias Roost.Test.CompileError

  test "the manifest names the schema a through relationship ends at" do
    defmodule Agents do
      use Roost.Domain, repo: Roost.Test.SqliteRepo
      read :agents, Roost.InteractionTest.Open
    end

    assert %{schemas: %{Roost.InteractionTest.Open => %{relationships: relationships}}} = Roost.manifest(Agents)
    assert %{name: :notes, cardinality: :many, related: Roost.InteractionTest.Note} in relationships
  end

  describe "syntax" do
    test "only an expression's own tuples are expressions" do
      for v <- [{:lit, 1, 2}, {:actor, 1, 2}, {:scope, 1, 2}, {:arg, 1, 2}] do
        refute Roost.Expr.expression?(v)
        assert Roost.Expr.splice(v) == {:lit, v}
      end
    end

    test "a negative number is a literal, and <> prints as it groups" do
      assert expr(n == -1) == {:op, :==, [{:ref, [], :n}, {:lit, -1}]}
      assert Roost.Expr.format(expr(a <> b <> "c")) == ~s(a <> b <> "c")
      assert Roost.Expr.format(expr((a <> b) <> "c")) == ~s[(a <> b) <> "c"]
    end

    test "a bound name is refused inside a declared expression and stays a field in expr/1" do
      assert CompileError.domain("status = :closed\nread :a, Roost.InteractionTest.Case, where: status == status") =~
               "is Elixir inside an expression"

      version = 3
      assert expr(version == ^version) == {:op, :==, [{:ref, [], :version}, {:lit, 3}]}
    end

    test "Roost.Query.order_by takes names, a list of them and directions" do
      import Roost.Query, only: [order_by: 2]
      assert order_by(X, :subject).order_by == [asc: :subject]
      assert order_by(X, [:subject, desc: :id]).order_by == [asc: :subject, desc: :id]
      assert order_by(X, asc: agent.name).order_by == [asc: {:ref, [:agent], :name}]

      assert_raise ArgumentError, ~r/order_by takes field names/, fn ->
        Code.eval_string("require Roost.Query\ns = [:a]\nRoost.Query.order_by(X, s)")
      end
    end
  end

  describe "a schema is refused when" do
    for {label, body, message} <- [
          {"a rule names no ability", "end\npermit [], true", "permit names no ability"},
          {"options follow from:/with:",
           "derive :b, :integer, [from: [:a], with: &Roost.EdgeTest.Fun.twice/2], args: [n: :integer]\nend",
           "[:args] do not apply"},
          {"format: is a string", "field :c, :string, format: \"abc\"\nend", "c: format: does not take"},
          {"required: is not a boolean", "field :c, :string, required: :yes\nend", "c: required: does not take :yes"},
          {"an inline embed has a constraint", "embeds_one :e, E do\nfield :city, :string, required: true\nend\nend",
           "invalid option :required"},
          {"the primary key is hidden", "end\nhide :id, unless: actor.x", "it is the primary key"},
          {"a primary key column is missing from the struct",
           "field :b, :integer, primary_key: true, load_in_query: false\nend", "load_in_query: false"},
          {"a relationship needs a key omitted from the struct",
           "field :agent_id, :id, load_in_query: false\nbelongs_to :agent, Roost.InteractionTest.Agent, define_field: false\nend",
           "load_in_query: false"},
          {"an Elixir derive reads a column omitted from the struct",
           "field :c, :integer, load_in_query: false\nderive :b, :integer, from: [:c], with: &Roost.EdgeTest.Fun.twice/2\nend",
           "load_in_query: false"},
          {"a relationship's key is hidden",
           "belongs_to :agent, Roost.InteractionTest.Agent\nend\nhide :agent_id, unless: actor.x", "joins on it"},
          {"a condition is not boolean", "end\npermit :read, a", "a is of type :integer, not a condition"},
          {"a condition is arithmetic", "end\npermit :read, a + 1", "not a condition"},
          {"a rule reads an argument", "end\npermit :read, a == arg.n", "there is no argument n"},
          {"in has a column on its right", "end\npermit :read, 1 in a", "must be a list"},
          {"ago counts months by a column", "derive :b, :utc_datetime, ago(a, :month)\nend", "ago counts months only"},
          {"an expression reads can", "end\npermit :read, is_nil(can)", "has no field can"},
          {"a path goes through many rows",
           "has_many :cases, Roost.InteractionTest.Case, foreign_key: :agent_id\nend\npermit :read, cases.live?",
           "is many rows"},
          {"an aggregate ignores a relationship's where:",
           "has_many :cases, Roost.InteractionTest.Case, foreign_key: :agent_id, where: [status: :open]\nderive :n, :integer, count(cases)\nend",
           "has its own where:"}
        ] do
      test label do
        source = "use Roost.Schema\nschema \"x\" do\nfield :a, :integer\n" <> unquote(body)
        assert CompileError.message(source) =~ unquote(message)
      end
    end

    test "a key is hidden that only the other schema joins on" do
      Code.compile_string("""
      defmodule Roost.InteractionTest.Secretive do
        use Roost.Schema
        schema "y" do
          field :owner_id, :integer
        end
        hide :owner_id, unless: actor.x
      end
      """)

      assert CompileError.message(
               "use Roost.Schema\nschema \"x\" do\nhas_many :ys, Roost.InteractionTest.Secretive, foreign_key: :owner_id\nend"
             ) =~ "Roost.InteractionTest.Secretive.owner_id cannot be hidden"

      # belongs_to with references:, and the far key of a many_to_many.
      for relationship <- [
            "belongs_to :y, Roost.InteractionTest.Secretive, references: :owner_id",
            "many_to_many :ys, Roost.InteractionTest.Secretive, join_through: \"xy\", join_keys: [x_id: :id, y_id: :owner_id]"
          ] do
        assert CompileError.message("use Roost.Schema\nschema \"x\" do\n#{relationship}\nend") =~
                 "Roost.InteractionTest.Secretive.owner_id cannot be hidden"
      end
    end
  end

  describe "a domain is refused when" do
    for {label, body, message} <- [
          {"a gate is a list", "defoperation a(_s, _a), allow: [true] do {:ok, 1} end", "takes true or a condition"},
          {"a body takes one argument", "defoperation a(_s), allow: true do {:ok, 1} end",
           "the head is name(scope, args)"},
          {"returns: names no module", "defoperation a(_s, _a), allow: true, returns: Does.Not.Exist do {:ok, 1} end",
           "unknown result type Does.Not.Exist"},
          {"a hard delete has ensure:", "delete :drop, CASE, ensure: true", "ensure: has no row"},
          {"a hard delete accepts fields", "delete :drop, CASE, accept: [:subject]", "accept: has no row"},
          {"a hard delete has a changeset", "delete :drop, CASE, changeset: &Map.merge/2", "changeset: has no row"},
          {"transition: is written by hand", "update :retitle, CASE, transition: 1", "unknown options [:transition]"},
          {"a sort has no such direction", "read :a, CASE, order_by: [down: :id]", "where dir is one of"},
          {"a limit is not a number", "read :a, CASE, limit: \"5\"", "limit: takes a number"},
          {"where: reads an undeclared argument", "update :retitle, CASE, where: version == arg.v, set: [version: 2]",
           "there is no argument v"},
          {"set: reads an undeclared argument", "update :retitle, CASE, set: [version: arg.v]",
           "there is no argument v"},
          {"set: asks exists", "update :retitle, CASE, set: [subject: if(exists(agent, true), do: \"a\", else: \"b\")]",
           "only read the row's own columns"},
          {"where: is a text column", "read :a, CASE, where: subject", "not a condition"},
          {"an argument is a field map",
           "update :retitle, CASE, args: [m: {:map, [a: :integer]}], where: arg.m == version, set: [version: 2]",
           "only the body of a defoperation can take an object, "},
          {"a read loads can: of a read", "read :a, CASE\nread :b, CASE, load: [can: [:a]]", "not a write on a row"}
        ] do
      test label do
        body = String.replace(unquote(body), "CASE", "Roost.InteractionTest.Case")
        source = "use Roost.Domain, repo: Roost.Test.SqliteRepo\n" <> body
        assert CompileError.message(source) =~ unquote(message)
      end
    end
  end
end
