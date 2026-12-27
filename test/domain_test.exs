# The operations layer, on the Desk domain. Every test runs against SQLite, and against
# PostgreSQL too when ROOST_PG=1.

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(RoostDomainTest, name) do
    use ExUnit.Case, async: false

    import Roost.Expr, only: [expr: 1]
    import ExUnit.CaptureLog
    import Roost.Test.DeskSeed, only: [scope: 1, scope: 2]
    require Ecto.Query

    alias Roost.Test.Desk.{Agent, Case, Note, Tag}

    @moduletag tags
    @repo repo
    @desk Module.concat(Roost.Test.Desk, name)
    @quiet Module.concat(Roost.Test.QuietDesk, name)
    @now Roost.Test.DeskSeed.now()

    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    defp ids(rows), do: rows |> Enum.map(& &1.id) |> Enum.sort()
    defp desk, do: @desk

    @search Module.concat(Roost.Test.Search, name)
    describe "arguments of a read" do
      test "one condition for a list, a row and a guarded write", c do
        id = c.c1.id
        input = %{"text" => "Re", "ids" => [to_string(id)]}
        assert {:ok, [^id]} = @search.search(c.agent, input, only: :id)
        assert {:ok, 1} = @search.search(c.agent, input, only: :count)
        assert {:ok, false} = @search.search(c.agent, input, where: expr(priority == :high), only: :any?)
        assert {:ok, %{id: ^id}} = @search.lookup(c.agent, id, input)
        assert {:error, :not_found} = @search.lookup(c.agent, c.c2.id, input)
        assert {:ok, %{version: 2}} = @search.bump_case(c.agent, id, input)
        assert {:error, :not_allowed} = @search.bump_case(c.agent, c.c2.id, input)
        assert {:ok, []} = @search.search(c.admin, text: "elsewhere")
      end

      test "the declared filter sees masks, and only it sees the arguments", c do
        assert {:ok, []} = @search.notes(c.agent, text: "secret")
        assert {:ok, 4} = @search.notes(c.admin, %{text: "secret"}, only: :count)

        assert_raise ArgumentError, ~r/arg.text/, fn ->
          @search.search(c.admin, %{text: "e"}, where: expr(subject == arg.text))
        end

        assert_raise ArgumentError, ~r/where/, fn -> @search.notes(c.admin, where: expr(false)) end
      end

      test "one Ecto enum supplies the choices, the form and the SQL", c do
        id = c.c1.id
        assert {:ok, [^id]} = @search.by_priority(c.admin, %{"levels" => ["low"]}, only: :id)
        refute @search.changeset(:by_priority, c.admin, levels: ["unknown"]).valid?

        op = Roost.Manifest.operation!(@search, :by_priority)
        values = Ecto.Enum.values(Case, :priority)
        assert [%{type: {:array, {:enum, ^values}}}] = op.args
        assert Roost.Json.input(op)["properties"]["levels"]["items"]["enum"] == Enum.map(values, &to_string/1)
      end

      test "invalid input has the same changeset as the form, on a list or a lookup", c do
        for params <- [%{}, %{text: "  "}, %{"text" => String.duplicate("x", 41)}, %{text: "a", ids: ["?"]}] do
          cs = @search.changeset(:search, c.admin, params)
          refute cs.valid?
          expected = %{cs | action: :validate}
          assert {:error, ^expected} = @search.search(c.admin, params)
          assert {:error, ^expected} = @search.lookup(c.admin, c.c1.id, params)
        end
      end
    end

    describe "schema defaults" do
      test "the tenant column, UTC timestamps and NotLoaded are defaults" do
        assert Agent.__schema__(:type, :tenant_id) == :id
        assert Case.__schema__(:type, :inserted_at) == :utc_datetime
        assert %Case{}.label == %Roost.NotLoaded{field: :label}
        assert %Case{}.can == %Roost.NotLoaded{field: :can}
      end

      test "a derived field that was not loaded is NotLoaded, not nil", c do
        [row | _] = desk().list_cases(c.admin)
        assert %Roost.NotLoaded{} = row.label
      end

      test "id: :uuid_v7 gives UUID v7 keys", c do
        assert {:ok, %Tag{id: id, tenant_id: 1}} = desk().add_tag(c.admin, %{name: "vip"})
        assert String.at(id, 14) == "7"
        assert {:ok, _} = Ecto.UUID.cast(id)
      end
    end

    describe "field constraints and built changesets" do
      test "required, min_length, max_length, format, min and max", c do
        errors = fn params ->
          {:error, %Ecto.Changeset{} = cs} = desk().open_case(c.admin, params)
          cs.errors |> Keyword.keys() |> Enum.sort()
        end

        assert errors.(%{}) == [:subject]
        assert errors.(%{subject: "x"}) == [:subject]
        assert errors.(%{subject: String.duplicate("x", 41)}) == [:subject]
        assert errors.(%{subject: "fine", code: "nope"}) == [:code]
        assert errors.(%{subject: "fine", sla_hours: 0}) == [:sla_hours]
        assert errors.(%{subject: "fine", sla_hours: 721, priority: "nonsense"}) == [:priority, :sla_hours]
      end

      test "an invalid create is a changeset with an action, for forms", c do
        assert {:error, %Ecto.Changeset{action: :insert, valid?: false}} = desk().open_case(c.admin, %{subject: "x"})
        refute_received {:roost_event, _}
      end

      test "changeset/3 is the empty form", c do
        cs = desk().changeset(:open_case, c.admin)
        assert %Ecto.Changeset{data: %Case{tenant_id: 1}, valid?: false} = cs
        assert desk().changeset(:open_case, c.admin, %{subject: "Printer on fire"}).valid?
      end

      test "validate: adds a check; changeset: replaces the built one", c do
        assert {:error, cs} = desk().open_case_upper(c.admin, %{subject: "lower"})
        assert cs.errors[:subject] == {"must be upper case", []}
        assert {:ok, _} = desk().open_case_upper(c.admin, %{subject: "UPPER"})
        assert {:ok, %Case{subject: "via custom"}} = desk().open_case_custom(c.admin, %{subject: "via custom"})
      end

      test "an argument changeset for operations without accept:", c do
        cs = desk().changeset(:escalate_case, c.admin, %{reason: "short"})
        assert {_, [count: 10, validation: :length, kind: :min, type: :string]} = cs.errors[:reason]
      end
    end

    describe "rules" do
      test "two permits for one ability admit either caller", c do
        assert ids(desk().list_cases(c.agent)) == ids([c.c1, c.c2])
        assert desk().list_cases(c.viewer) == []
      end

      test "are printed ability by ability, with what holds for all of them" do
        text = Roost.Rules.list(Case)
        mine = "actor.role == :admin or actor.role == :agent and agent_id == actor.id"
        assert text =~ "read              actor.role == :admin or actor.role == :agent and agent.team == actor.team\n"
        assert text =~ "open_case         actor.role == :admin or actor.role == :agent\n"
        assert text =~ "close_case        #{mine}\n"
        assert text =~ "purge_cases       actor.role == :admin\n"
        assert text =~ "forbid :all       not is_nil(deleted_at)\n"
        assert text =~ "hide              notes unless actor.role == :admin"

        # A permit on :all is part of each ability, and is told once by itself.
        assert "all               actor.admin" in String.split(Roost.Rules.list(Roost.Test.Model.Item), "\n")
      end
    end

    describe "the declared scope" do
      test "a required fact that is nil raises" do
        assert_raise ArgumentError, ~r/required fact user.role/, fn -> desk().list_cases(scope(%{id: 1, role: nil})) end

        assert_raise ArgumentError, ~r/required fact org/, fn ->
          desk().list_cases(scope(%{id: 1, role: :admin}, nil))
        end
      end

      test "now() defaults to the current time when the scope has none", c do
        {:ok, closed} = desk().close_case(%{c.admin | now: nil}, c.c1)
        assert DateTime.diff(DateTime.utc_now(), closed.closed_at) < 5
      end
    end

    describe "expressions and derived fields" do
      test "a calculation and its dependencies share one binding in either load order", c do
        limit = {:overloaded?, [max_open: 3]}

        for loads <- [[limit, :badge, :capacity], [:capacity, :badge, limit]] do
          assert [%{overloaded?: false, capacity: "free", badge: "Ada (free)"}] =
                   desk().list_agents(c.admin, where: expr(name == "Ada"), load: loads)

          assert {:ok, %{agent: %{overloaded?: false, badge: "Ada (free)"}}} =
                   desk().get_case(c.admin, c.c1.id, load: [agent: loads])
        end

        assert [%{overloaded?: true, badge: "Ada (full)"}] =
                 desk().list_agents(c.admin, where: expr(name == "Ada"), load: [:badge])

        assert_raise ArgumentError, ~r/conflicting derive arguments/, fn ->
          desk().list_agents(c.admin, load: [limit, :badge, :overloaded?])
        end
      end

      test "cond, and atoms in string concatenation", c do
        rows = desk().list_cases(c.admin, load: [:next_priority, :label], order_by: [asc: :id])
        assert Enum.map(rows, & &1.next_priority) == ["normal", "urgent", "high", "urgent"]
        assert Enum.map(rows, & &1.label) == ["Ada [low]", "Ada [high]", "Ben [normal]", "Unassigned [urgent]"]
      end

      test "a derived field with arguments, in a filter and a load", c do
        found =
          desk().list_agents(c.admin,
            where: expr(overloaded?(max_open: 2)),
            load: [:open_cases, overloaded?: [max_open: 2]]
          )

        assert [%Agent{name: "Ada", open_cases: 2, overloaded?: true}] = found
        assert desk().list_agents(c.admin, where: expr(overloaded?(max_open: 3))) == []
        assert [%{name: "Ada"}] = desk().list_agents(c.admin, where: expr(overloaded?))

        assert_raise ArgumentError, ~r/no arguments \[:max\]/, fn ->
          desk().list_agents(c.admin, where: expr(overloaded?(max: 1)))
        end
      end

      test "a field computed in Elixir is loaded after the read, also through another one and a preload", c do
        [row] = desk().list_cases(c.admin, where: expr(id == ^c.c1.id), load: [:double_left])
        assert {row.hours_left, row.double_left} == {14, 28}

        [ada] = desk().list_agents(c.admin, where: expr(name == "Ada"), load: [cases: [:hours_left]])
        assert Enum.map(ada.cases, & &1.hours_left) == [14, 14]
      end

      test "and cannot be used in a filter or as a column of Roost.query", c do
        assert_raise ArgumentError, ~r/computed in Elixir/, fn ->
          desk().list_cases(c.admin, where: expr(hours_left > 1))
        end

        assert_raise ArgumentError, ~r/computed in Elixir/, fn -> Roost.query(c.admin, Case, load: [:hours_left]) end
      end

      test "an expression that names something the schema lacks fails at compile time" do
        source = """
        defmodule #{inspect(__MODULE__)}.Broken do
          use Roost.Schema
          schema "broken" do
            field :a, :string
          end
          permit :read, expr(b == 1)
        end
        """

        # @after_verify runs in the compiler's checker, which takes the compiling process down.
        {pid, ref} = spawn_monitor(fn -> Code.compile_string(source) end)
        assert_receive {:DOWN, ^ref, :process, ^pid, {%ArgumentError{message: message}, _}}, 5_000
        assert message =~ "permit [:read]: #{inspect(__MODULE__)}.Broken has no field b"
      end
    end

    describe "reads" do
      test "a list read with options", c do
        rows = desk().list_cases(c.admin, where: expr(priority in [:low, :high]), order_by: [desc: :subject], limit: 1)
        assert [%Case{subject: "refund"}] = rows
      end

      test "a read's own where, order and load are defaults the caller adds to", c do
        assert Enum.map(desk().open_cases(c.admin), & &1.label) == [
                 "Ada [low]",
                 "Ada [high]",
                 "Ben [normal]",
                 "Unassigned [urgent]"
               ]

        assert [%{subject: "crash"}] = desk().open_cases(c.admin, where: expr(agent.team == "tech"))
      end

      test "get by id: ok, not readable, unknown and malformed are one answer", c do
        assert {:ok, %Case{subject: "refund"}} = desk().get_case(c.agent, c.c1.id)
        assert desk().get_case(c.agent, c.c3.id) == {:error, :not_found}
        assert desk().get_case(c.admin, -1) == {:error, :not_found}
        assert desk().get_case(c.admin, "not an id") == {:error, :not_found}
        assert {:ok, %{label: "Ada [low]"}} = desk().get_case(c.admin, c.c1.id, load: [:label])
      end

      test "the pipeline is a reusable value until a domain runs it", c do
        import Roost.Query

        urgent_or_high =
          Case
          |> where(priority == :high or priority == :urgent)
          |> order_by(desc: :subject)
          |> load([:label, agent: [:open_cases]])
          |> limit(5)

        assert [%{subject: "orphan", agent: nil}, %{subject: "invoice", agent: %{open_cases: 2}}] =
                 desk().list_cases(c.admin, urgent_or_high)

        assert [%{subject: "invoice"}] = desk().list_cases(c.agent, urgent_or_high)
        assert_raise ArgumentError, fn -> desk().list_agents(c.admin, urgent_or_high) end
      end

      test "keyset pages", c do
        page = desk().list_cases(c.admin, order_by: [asc: :subject], page: [limit: 3])
        assert Enum.map(page.entries, & &1.subject) == ["crash", "invoice", "orphan"]
        assert page.more?

        last = desk().list_cases(c.admin, order_by: [asc: :subject], page: [limit: 3, after: page.after])
        assert {Enum.map(last.entries, & &1.subject), last.after, last.more?} == {["refund"], nil, false}

        by_label = desk().list_cases(c.admin, order_by: [desc: :label], page: [limit: 2])
        next = desk().list_cases(c.admin, order_by: [desc: :label], page: [limit: 2, after: by_label.after])

        assert Enum.map(by_label.entries ++ next.entries, & &1.label) == [
                 "Unassigned [urgent]",
                 "Ben [normal]",
                 "Ada [low]",
                 "Ada [high]"
               ]

        assert_raise ArgumentError, ~r/invalid page cursor/, fn ->
          desk().list_cases(c.admin, page: [limit: 1, after: "garbage"])
        end
      end

      test "load/3 adds to records already read", c do
        cases = desk().list_cases(c.agent, order_by: [asc: :id])
        loaded = desk().load(c.agent, cases, [:label, can: [:close_case]])

        assert Enum.map(loaded, &{&1.label, &1.can}) == [
                 {"Ada [low]", %{close_case: true}},
                 {"Ada [high]", %{close_case: true}}
               ]

        assert %Case{label: "Ada [low]"} = desk().load(c.agent, hd(cases), :label)
      end
    end

    describe "permissions as data" do
      test "can: is the rule and the operation's precondition", c do
        {:ok, _} = desk().close_case(c.agent, c.c2)
        can = desk().list_cases(c.agent, load: [can: [:close_case, :bump_case]]) |> Map.new(&{&1.id, &1.can})
        assert can[c.c1.id] == %{close_case: true, bump_case: true}
        assert can[c.c2.id] == %{close_case: false, bump_case: true}
      end

      test "can?/3 for one record", c do
        assert desk().can?(c.agent, :close_case, c.c1)
        refute desk().can?(c.agent, :close_case, c.c3)
        refute desk().can?(c.admin, :bump_case, c.c4)
      end

      test "can: refuses an operation on another schema or one whose precondition reads arguments", c do
        assert_raise ArgumentError, fn -> desk().list_agents(c.admin, load: [can: [:close_case]]) end
      end
    end

    describe "creates" do
      test "insert, stamp the tenant, check the rule against the new row", c do
        assert {:ok, %Case{status: :open, tenant_id: 1, priority: :high}} =
                 desk().open_case(c.admin, %{subject: "Printer on fire", priority: "high", tenant_id: 2})
      end

      test "a create the rule refuses rolls back", c do
        before = @repo.aggregate(Case, :count, trusted: true)
        assert desk().open_case(c.viewer, %{subject: "Printer on fire"}) == {:error, :not_allowed}
        assert @repo.aggregate(Case, :count, trusted: true) == before
      end

      test "the row comes back as the scope may read it", c do
        # An agent may open a case, but cannot read an unassigned one: acknowledged, not returned.
        assert {:ok, %Roost.NotVisible{id: id}} = desk().open_case(c.agent, %{subject: "fresh"})
        assert @repo.get!(Case, id, trusted: true).tenant_id == 1
        assert {:ok, %Case{subject: "fresh", notes: nil}} = desk().open_case(c.admin, %{subject: "fresh"})
      end
    end

    describe "updates" do
      test "a transition is a guarded update, and its moves are data", c do
        assert {:ok, %Case{status: :closed, closed_at: @now, version: 2}} = desk().close_case(c.agent, c.c1)
        moves = Roost.Manifest.operation(Roost.manifest(desk()), :close_case).transition
        assert moves == %{field: :status, from: [:open], to: :closed}
      end

      test "a single target says only what the actor could read", c do
        {:ok, _} = desk().close_case(c.agent, c.c1)
        assert desk().close_case(c.agent, c.c1) == {:error, :not_allowed}
        assert desk().close_case(c.agent, c.c3) == {:error, :not_found}
        assert desk().close_case(c.ben_scope, c.c1) == {:error, :not_found}
      end

      test "errors: :detailed tells the rule from the precondition", c do
        ivys =
          @repo.insert!(%Case{tenant_id: 1, subject: "ivy's", agent_id: c.ivy.id, inserted_at: @now, updated_at: @now})

        assert desk().escalate_case(c.agent, ivys, %{reason: "Customer is blocked"}) == {:error, :forbidden}
        assert desk().escalate_case(c.admin, c.c4, %{reason: "Customer is blocked"}) == {:error, :conflict}
      end

      test "a list is all or nothing", c do
        assert desk().close_case(c.agent, [c.c1, c.c3]) == {:error, :not_found}
        assert @repo.get!(Case, c.c1.id, trusted: true).status == :open
        assert {:ok, [_, _]} = desk().close_case(c.agent, [c.c1.id, c.c2.id])
      end

      test "a filter target returns a count, and so does a pipeline query", c do
        assert desk().close_case(c.admin, where: expr(priority == :low)) == {:ok, 1}
        import Roost.Query
        assert desk().close_case(c.admin, Case |> where(agent.team == "tech")) == {:ok, 1}
      end

      test "set: from a reusable expression", c do
        assert {:ok, %{priority: :normal}} = desk().bump_case(c.agent, c.c1)
        assert {:ok, %{priority: :urgent}} = desk().bump_case(c.agent, c.c2)
        assert desk().bump_case(c.admin, c.c4) == {:error, :not_allowed}
      end

      test "accept: on an update, validated by the field constraints", c do
        assert {:ok, %{subject: "new title"}} = desk().retitle_case(c.agent, c.c1, %{subject: "new title"})
        assert {:ok, %{subject: "new title", code: "AB-1"}} = desk().retitle_case(c.agent, c.c1, %{code: "AB-1"})
        assert {:error, %Ecto.Changeset{action: :update}} = desk().retitle_case(c.agent, c.c1, %{subject: "x"})
        assert {:error, %Ecto.Changeset{}} = desk().retitle_case(c.agent, c.c1, %{subject: nil})
      end

      test "ensure: is checked after the write and rolls it back", c do
        assert desk().retitle_case(c.agent, c.c1, %{subject: "forbidden"}) == {:error, :ensure_failed}
        assert @repo.get!(Case, c.c1.id, trusted: true).subject == "refund"
      end

      test "without target: an update or a delete takes one row", c do
        assert {:ok, %Case{priority: :normal}} = desk().bump_case(c.agent, c.c1.id)
        assert {:ok, %Case{priority: :urgent}} = desk().bump_case(c.agent, c.c2)

        for target <- [[c.c1], [c.c1.id], [where: expr(true)], Roost.Query.new(Case)] do
          assert_raise ArgumentError, ~r/target: :one/, fn -> desk().bump_case(c.admin, target) end
          assert_raise ArgumentError, ~r/target: :one/, fn -> desk().remove_case(c.admin, target) end
        end

        assert @repo.get!(Case, c.c1.id, trusted: true).priority == :normal
        assert @repo.get!(Case, c.c1.id, trusted: true).deleted_at == nil
      end

      test "target: :one refuses a list or a filter", c do
        assert_raise ArgumentError, ~r/target: :one/, fn ->
          desk().escalate_case(c.admin, [c.c1], %{reason: "Customer is blocked"})
        end

        assert_raise ArgumentError, ~r/target: :one/, fn -> desk().escalate_case(c.admin, [where: expr(true)], %{}) end
      end
    end

    describe "run functions" do
      test "receive the target, cast arguments and the scope, in one transaction", c do
        assert {:ok, %Case{priority: :normal, version: 2}} =
                 desk().escalate_case(c.agent, c.c1, %{reason: "Customer is blocked"})

        assert [%Note{body: "escalated: Customer is blocked", tenant_id: 1}] = @repo.all(Note, trusted: true)
      end

      test "invalid arguments are a changeset", c do
        assert {:error, %Ecto.Changeset{}} = desk().escalate_case(c.agent, c.c1, %{reason: "short"})
        assert {:error, %Ecto.Changeset{}} = desk().escalate_case(c.agent, c.c1, %{})
      end

      test "a failure inside rolls everything back", c do
        assert {:ok, _} = desk().assign_case(c.admin, c.c4, %{agent_id: c.ben.id, expected_version: 1})
        assert desk().assign_case(c.admin, c.c4, %{agent_id: c.ben.id, expected_version: 1}) == {:error, :not_allowed}
        assert desk().assign_case(c.admin, c.c1, %{agent_id: c.ivy.id, expected_version: 1}) == {:error, :not_found}
        assert desk().assign_case(c.admin, c.c1, %{agent_id: c.zoe.id, expected_version: 1}) == {:error, :not_found}
      end

      test "Roost.Target.to_query is the target as Ecto", c do
        t = %Roost.Target{repo: @repo, scope: c.agent, schema: Case, ability: :close_case, target: [c.c1.id, c.c3.id]}
        assert [id] = @repo.all(Ecto.Query.select(Roost.Target.to_query(t), [x], x.id))
        assert id == c.c1.id
      end
    end

    describe "deletes" do
      test "a soft delete is an update; the row is then unreadable and acknowledged", c do
        id = c.c1.id
        assert {:ok, %Roost.NotVisible{id: ^id}} = desk().remove_case(c.admin, c.c1)
        assert desk().get_case(c.admin, id) == {:error, :not_found}
        assert @repo.get!(Case, id, trusted: true).deleted_at == @now
        assert desk().remove_case(c.admin, c.c1) == {:error, :not_found}
      end

      test "a hard delete is one guarded DELETE", c do
        id = c.c3.id
        assert {:ok, {:deleted, ^id}} = desk().purge_case(c.admin, c.c3)
        assert @repo.get(Case, id, trusted: true) == nil
        assert desk().purge_case(c.admin, c.c3) == {:error, :not_found}
        assert desk().purge_case(c.agent, c.c1) == {:error, :not_found}
        assert_raise ArgumentError, ~r/target: :one/, fn -> desk().purge_case(c.admin, [c.c2]) end
      end

      test "target: :many takes a list or a filter, and refuses one row", c do
        c2 = c.c2.id
        assert {:ok, [{:deleted, ^c2}]} = desk().purge_cases(c.admin, [c.c2])
        assert desk().purge_cases(c.admin, where: expr(agent.team == "billing")) == {:ok, 1}
        assert_raise ArgumentError, ~r/target: :many/, fn -> desk().purge_cases(c.admin, c.c1) end
      end
    end

    test "partial updates persist explicit nil and defaults while preserving omitted fields", c do
      assert {:ok, _} = @quiet.retitle_case(c.admin, c.c1, %{subject: "Keep", code: "AB-1", priority: :high})

      assert {:ok, %{subject: "Keep", code: nil, priority: :normal}} =
               @quiet.retitle_case(c.admin, c.c1, %{"code" => nil, "priority" => "normal"})

      assert %Case{subject: "Keep", code: nil, priority: :normal} = @repo.get!(Case, c.c1.id, trusted: true)
    end

    describe "actions" do
      test "an action casts, validates, joins an open transaction and announces itself" do
        scope = %{repo: @repo}
        assert {:error, %Ecto.Changeset{}} = desk().probe(scope, %{amount: 0})
        refute_received {:roost_event, _}
        assert {:ok, {2, true}} = desk().probe(scope, %{"amount" => "2"})
        assert_received {:roost_event, %{operation: :probe}}
        assert {:ok, {3, true}} = desk().transact(fn -> desk().probe(scope, %{amount: 3}) end)
      end

      test "run with cast arguments in the domain's transaction", c do
        assert desk().headcount(c.admin, %{team: "billing"}) == {:ok, "billing for admin"}
        assert desk().always_fails(c.admin) == {:error, :nope}
      end
    end

    describe "events and transactions" do
      test "a domain can own an Ecto transaction on an ordinary Repo", c do
        assert {:ok, @repo} = desk().transact(fn repo -> {:ok, repo} end)

        multi =
          Ecto.Multi.new()
          |> Ecto.Multi.run(:close, fn _, _ -> desk().close_case(c.agent, c.c1) end)
          |> Ecto.Multi.run(:check, fn _, _ ->
            refute_received {:roost_event, _}
            {:ok, :ready}
          end)

        assert {:ok, %{close: _, check: :ready}} = desk().transact(multi)
        assert_received {:roost_event, %{operation: :close_case}}
      end

      test "a transaction outside both entry points drops events and warns", c do
        log =
          capture_log(fn ->
            assert {:ok, {:ok, _}} =
                     @repo.transaction(fn ->
                       desk().transact(fn -> desk().close_case(c.agent, c.c1) end)
                     end)
          end)

        assert log =~ "1 event(s) not delivered (close_case)"
        assert log =~ "Use Roost.Transaction"
        refute_received {:roost_event, _}
      end

      test "without handlers an action needs no event metadata" do
        assert @quiet.headcount(%{user: %{role: :admin}}, %{team: "billing"}) == {:ok, "billing for admin"}
      end

      test "without handlers a write in a foreign transaction has no delivery warning", c do
        log =
          capture_log(fn ->
            assert {:ok, {:ok, _}} = @repo.transaction(fn -> @quiet.retitle_case(c.admin, c.c1, %{subject: "New"}) end)
          end)

        refute log =~ "not delivered"
      end

      test "one event per write, after commit, with the unmasked rows", c do
        id = c.c1.id
        {:ok, _} = desk().close_case(c.agent, c.c1)

        assert_received {:roost_event,
                         %Roost.Event{operation: :close_case, kind: :update, tenant: 1, ids: [^id], rows: [row]}}

        assert row.notes == "secret"
      end

      test "transact/1 delivers after the outermost commit and drops on rollback", c do
        assert {:error, :changed_my_mind} =
                 desk().transact(fn ->
                   {:ok, _} = desk().close_case(c.agent, c.c1)
                   {:error, :changed_my_mind}
                 end)

        refute_received {:roost_event, _}
        assert @repo.get!(Case, c.c1.id, trusted: true).status == :open

        assert {:ok, :both} =
                 desk().transact(fn ->
                   {:ok, _} = desk().close_case(c.agent, c.c1)
                   {:ok, _} = desk().bump_case(c.agent, c.c2)
                   refute_received {:roost_event, _}
                   {:ok, :both}
                 end)

        assert_received {:roost_event, %{operation: :close_case}}
        assert_received {:roost_event, %{operation: :bump_case}}
      end

      test "a failed operation's events are dropped", c do
        assert {:error, :not_found} = desk().close_case(c.agent, c.c3)
        refute_received {:roost_event, _}
      end

      test "inside a foreign transaction events are not delivered, and Roost says so", c do
        log = capture_log(fn -> @repo.transaction(fn -> desk().close_case(c.agent, c.c1) end) end)
        assert log =~ "not delivered"
        refute_received {:roost_event, _}
      end
    end

    describe "the manifest" do
      test "single entries are the same as those in the catalog" do
        whole = Roost.manifest(desk())
        for op <- whole.operations, do: assert(Roost.Manifest.operation!(desk(), op.name) == op)

        for {schema, entry} <- whole.schemas do
          assert Roost.Manifest.schema(schema) == entry

          for field <- schema.__schema__(:fields) ++ schema.__schema__(:virtual_fields) ++ [:absent],
              use <- [:filter, :sort] do
            assert Roost.Manifest.pageable?(schema, field, use) == Roost.Manifest.pageable?(entry, field, use)
          end
        end

        assert_raise ArgumentError, ~r/has no operation/, fn -> Roost.Manifest.operation!(desk(), :missing) end
      end

      test "operations with their kinds, inputs and declared constraints" do
        m = Roost.manifest(desk())
        open = Roost.Manifest.operation(m, :open_case)
        assert open.kind == :create

        assert [
                 %{name: :subject, type: :string, required: true, constraints: [min_length: 3, max_length: 40]},
                 %{name: :priority, type: {:enum, [:low, :normal, :high, :urgent]}, required: false},
                 %{name: :code, constraints: [format: "^[A-Z]{2}-\\d+$"]},
                 %{name: :sla_hours, type: :integer, constraints: [min: 1, max: 720]}
               ] = open.accept

        esc = Roost.Manifest.operation(m, :escalate_case)
        assert %{target: :one, errors: :detailed, custom: %{run: true}} = esc
        assert [%{name: :reason, type: :string, required: true, constraints: [min_length: 10]}] = esc.args
        assert %{field: :status, from: [:open], to: :closed} = Roost.Manifest.operation(m, :close_case).transition
        assert %{custom: %{validate: true}} = Roost.Manifest.operation(m, :open_case_upper)
        assert m.schemas[Case].hidden == [:notes]

        assert %{name: :hours_left, computed_in: :elixir} =
                 Enum.find(m.schemas[Case].derives, &(&1.name == :hours_left))
      end
    end

    # The test repos run with use Roost.Strict, enabled: true.
    describe "strict mode" do
      test "Roost's own reads, writes and preloads pass", c do
        assert [_ | _] = desk().list_cases(c.admin, load: [agent: [:open_cases]])
        assert {:ok, _} = desk().close_case(c.admin, c.c1)
        assert [_ | _] = @repo.all(Ecto.Query.from(x in Roost.query(c.admin, Case), select: x.id))
      end

      test "a protected table queried directly raises unless trusted", c do
        assert_raise ArgumentError, ~r/strict mode/, fn -> @repo.all(Case) end

        assert_raise ArgumentError, ~r/strict mode/, fn ->
          @repo.all(Ecto.Query.from(x in Roost.query(c.admin, Agent), join: k in Case, on: k.agent_id == x.id))
        end

        assert_raise ArgumentError, ~r/strict mode/, fn ->
          @repo.all(Ecto.Query.from(x in Roost.query(c.admin, Agent), join: k in assoc(x, :cases)))
        end

        assert [_ | _] = @repo.all(Case, trusted: true)
      end

      test "a trusted preload says so", c do
        row = @repo.get!(Case, c.c1.id, trusted: true)
        assert_raise ArgumentError, ~r/strict mode: Roost.Test.Desk.Agent/, fn -> @repo.preload(row, :agent) end
        assert %Agent{} = @repo.preload(row, :agent, trusted: true).agent
      end
    end
  end
end
