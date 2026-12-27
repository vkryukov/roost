# Defects the property "a call does to the rows, returns and announces what the model says" found in
# declared writes, or that were settled while it was written. SQLite, and PostgreSQL with ROOST_PG=1.
defmodule Roost.DeclaredWriteTest.Fun do
  import Ecto.Changeset
  def retitle(data, params), do: cast(data, params, [:subject, :status, :notes])
  def scrub(data, params), do: cast(data, Map.take(params, ["subject"]), [:subject])
  def needs_subject(data, params), do: data |> retitle(params) |> validate_required([:subject])
  def no_dashes(cs), do: update_change(cs, :notes, fn n -> if n == "-", do: nil, else: n end)
  def locked(data, params), do: data |> cast(params, [:subject]) |> optimistic_lock(:version)

  def for_agent(data, %Roost.Test.Desk.Agent{} = agent),
    do: change(data, subject: "For #{agent.name}", agent_id: agent.id)

  def shown(cs) do
    send(self(), {:subject, get_field(cs, :subject)})
    cs
  end
end

defmodule Roost.DeclaredWriteTest.Draft do
  use Roost.Schema
  # The test exercises Inspect on the changeset. Protocols are consolidated at this point.
  @derive_inspect_for_redacted_fields false

  schema "drafts" do
    field(:contents, :string, redact: true)
    field(:copies, :integer)
  end

  permit :all, true
end

defmodule Roost.DeclaredWriteTest.Agent do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_agents" do
    field(:name, :string)
    field(:team, :string)
    field(:active?, :boolean, default: true, source: :active)
    has_many(:cases, Roost.Test.Desk.Case, foreign_key: :agent_id)
    derive :greeting, :string, from: [:name], with: &__MODULE__.greet/2
  end

  permit :all, true

  def greet(%{name: "fail"}, _), do: raise("no greeting")
  def greet(row, _), do: "Hello, " <> row.name
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.DeclaredWriteTest.Domain, name) do
    use Roost.Domain, repo: repo, notify: [Roost.Test.Desk.Events]
    alias Roost.DeclaredWriteTest.Fun
    alias Roost.Test.Desk.Case

    create :enroll, Roost.DeclaredWriteTest.Agent, accept: [:name]
    create :enroll_with_cases, Roost.DeclaredWriteTest.Agent, accept: [:name], load: :cases
    create :welcome, Roost.DeclaredWriteTest.Agent, accept: [:name], load: :greeting

    create :draft, Roost.DeclaredWriteTest.Draft,
      accept: [:contents],
      args: [count: [type: :integer, default: 2, min: 1]],
      set: [copies: arg.count]

    update :rename, Case,
      accept: [:subject, :notes],
      args: [by: [type: :integer, required: true]],
      set: [version: version + arg.by],
      ability: :retitle_case

    update :scrubbed, Case,
      changeset: &Fun.scrub/2,
      args: [by: [type: :integer, required: true]],
      set: [version: version + arg.by],
      ability: :retitle_case

    create :start_with_agent, Case,
      changeset: &Fun.for_agent/2,
      ability: :open_case,
      load: [agent: [:open_cases, cases: [:double_left, can: [:close_all]]]]

    @card [:label, :double_left, can: [:close_all]]
    create :start_card, Case, changeset: &Fun.for_agent/2, ability: :open_case, load: @card

    transition :finish_card, Case, :status,
      from: :open,
      to: :closed,
      ability: :close_case,
      target: :any,
      load: [:agent | @card]

    create :start, Case, changeset: &Fun.for_agent/2, ability: :open_case
    update :move, Case, changeset: &Fun.for_agent/2, ability: :retitle_case
    update :edit, Case, changeset: &Fun.retitle/2, ability: :retitle_case
    update :edit_strict, Case, changeset: &Fun.needs_subject/2, ability: :retitle_case
    update :edit_locked, Case, changeset: &Fun.locked/2, ability: :retitle_case
    update :ask, Case, args: [by: :integer], set: [version: version + arg.by], ability: :retitle_case
    update :note, Case, accept: [:notes], validate: &Fun.no_dashes/1, ability: :retitle_case
    update :sort, Case, accept: [:priority, :sla_hours, :notes], ability: :retitle_case
    update :look, Case, accept: [:subject, :notes], validate: &Fun.shown/1, ability: :retitle_case
    update :close_all, Case, where: status == :open, set: [status: :closed], target: :any, ability: :close_case
    delete :purge, Case, target: :many, ability: :purge_cases

    read :workload, Roost.Test.Desk.Agent, by: :id, load: [:open_cases]

    defoperation close_and_report(scope, target, args),
      on: Case,
      ability: :close_case,
      allow: true,
      args: [agent_id: :integer],
      returns: Roost.Test.Desk.Agent,
      load: [:open_cases] do
      with {:ok, agent} <- workload(scope, args.agent_id),
           {:ok, _} <- Roost.update(target, set: [status: :closed]) do
        {:ok, agent}
      end
    end

    defoperation introduce(scope, _target, args),
      on: Case,
      ability: :retitle_case,
      allow: true,
      args: [name: :string],
      returns: Roost.DeclaredWriteTest.Agent,
      load: :greeting do
      enroll(scope, args)
    end

    defoperation check(_scope, _case, _args), on: Case, allow: true, ability: :retitle_case do
      {:ok, :nothing_written}
    end
  end

  defmodule Module.concat(Roost.DeclaredWriteTest, name) do
    use ExUnit.Case, async: false
    import Roost.Expr, only: [expr: 1]

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.DeclaredWriteTest.Domain, name)

    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    test "when a load needs a transaction, failure undoes even an unconditional insert", c do
      alias Roost.Test.QueryCount
      assert {1, {:ok, _}} = QueryCount.count(@repo, fn -> @domain.enroll(c.admin, name: "First") end)
      assert_received {:roost_event, %{operation: :enroll}}

      assert {4, {:ok, %{greeting: "Hello, Next"}}} =
               QueryCount.count(@repo, fn -> @domain.welcome(c.admin, name: "Next") end)

      assert_received {:roost_event, %{operation: :welcome}}
      all = fn -> @repo.aggregate(Roost.DeclaredWriteTest.Agent, :count, trusted: true) end
      before = all.()
      assert_raise RuntimeError, "no greeting", fn -> @domain.welcome(c.admin, name: "fail") end
      assert all.() == before
      refute_received {:roost_event, _}
    end

    test "a declared load refreshes a count the body read before the write", c do
      assert {:ok, %{open_cases: 2}} = @domain.workload(c.admin, c.ada.id)
      assert {:ok, %{open_cases: 1} = agent} = @domain.close_and_report(c.admin, c.c1, agent_id: c.ada.id)
      assert_received {:roost_event, %{operation: :close_and_report, result: ^agent}}
    end

    test "a body loads its result before announcing or committing, even when the target differs", c do
      assert {:ok, %{greeting: "Hello, Max"} = row} = @domain.introduce(c.admin, c.c1, name: "Max")
      assert_received {:roost_event, %{operation: :enroll}}
      assert_received {:roost_event, %{operation: :introduce, result: ^row}}

      assert_raise RuntimeError, "no greeting", fn -> @domain.introduce(c.admin, c.c1, name: "fail") end
      refute @repo.get_by(Roost.DeclaredWriteTest.Agent, [name: "fail"], trusted: true)
      refute_received {:roost_event, _}
    end

    test "a plain result uses the write check and a card takes one more read", c do
      alias Roost.Test.QueryCount
      assert {4, {:ok, row}} = QueryCount.count(@repo, fn -> @domain.start(c.agent, c.ada) end)
      assert %Roost.NotLoaded{} = row.can
      assert_received {:roost_event, %{operation: :start, result: ^row}}
      assert {4, {:ok, %Roost.NotVisible{} = hidden}} = QueryCount.count(@repo, fn -> @domain.start(c.agent, c.ben) end)
      assert_received {:roost_event, %{operation: :start, result: ^hidden}}
      assert {5, {:ok, card}} = QueryCount.count(@repo, fn -> @domain.start_card(c.agent, c.ada) end)
      assert %{label: "Ada [normal]", can: %{close_all: true}} = card
      assert is_integer(card.double_left)
      assert_received {:roost_event, %{result: ^card, rows: [%{label: %Roost.NotLoaded{}}]}}
      assert {:ok, %Roost.NotVisible{} = hidden} = @domain.start_card(c.agent, c.ben)
      assert_received {:roost_event, %{result: ^hidden}}
    end

    test "a relationship load never trusts RETURNING alone after a trigger moved the row", c do
      # Roll back the DDL with the insert.
      move = "UPDATE desk_agents SET tenant_id = 2 WHERE id = NEW.id;"
      trigger = "CREATE TRIGGER move_agent AFTER INSERT ON desk_agents FOR EACH ROW"

      result =
        @domain.transact(fn ->
          if @repo == Roost.Test.SqliteRepo do
            @repo.query!("#{trigger} BEGIN #{move} END")
          else
            @repo.query!("""
            CREATE FUNCTION move_agent() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN #{move} RETURN NEW; END $$
            """)

            @repo.query!("#{trigger} EXECUTE FUNCTION move_agent()")
          end

          assert {:ok, %Roost.NotVisible{}} = @domain.enroll_with_cases(c.admin, name: "Moved")
          {:error, :undo}
        end)

      assert result == {:error, :undo}
    end

    test "a scoped read loads the parent and each child before commit", c do
      alias Roost.Test.QueryCount
      # Begin, insert, check, scoped read, agent, cases, commit.
      assert {7, {:ok, row}} = QueryCount.count(@repo, fn -> @domain.start_with_agent(c.agent, c.ada) end)
      assert row.agent.name == "Ada"
      assert row.agent.open_cases == 3
      assert length(row.agent.cases) == 3

      for child <- row.agent.cases do
        assert is_integer(child.double_left)
        assert child.can.close_all
        assert is_nil(child.notes)
      end

      assert_received {:roost_event, %{result: ^row, rows: [%{agent: %Ecto.Association.NotLoaded{}}]}}

      assert {5, {:ok, %Roost.NotVisible{}}} =
               QueryCount.count(@repo, fn -> @domain.start_with_agent(c.agent, c.ben) end)

      assert {:ok, %{agent: nil}} = @domain.start_with_agent(c.admin, c.zoe)
    end

    test "loads return the changed rows, in order and masked, but a filter still gives a count", c do
      second = c.c2.id
      first = c.c1.id
      assert {:ok, [b, a] = rows} = @domain.finish_card(c.agent, [second, first])
      assert %{id: ^second, label: "Ada [high]", agent: %{name: "Ada"}, notes: nil} = b
      assert %{id: ^first, label: "Ada [low]", can: %{close_all: false}, notes: nil, double_left: 28} = a
      assert_received {:roost_event, %{result: ^rows, rows: [%{notes: "secret"}, %{notes: "secret"}]}}
      assert {:ok, 2} = @domain.finish_card(c.admin, where: expr(status == :open))
    end

    test "a changeset function with no declared arguments may take a struct", c do
      assert @domain.changeset(:start, c.admin, c.ada).changes.agent_id == c.ada.id
      assert {:ok, %{subject: "For Ada", tenant_id: 1} = row} = @domain.start(c.admin, c.ada)
      assert {:ok, %{subject: "For Ben"} = moved} = @domain.move(c.admin, row, c.ben)
      assert moved.agent_id == c.ben.id
    end

    describe "an update writes what its changeset was given, also when that is" do
      test "the schema's default", c do
        {:ok, %{status: :closed}} = @domain.edit(c.admin, c.c1.id, %{status: :closed})
        assert {:ok, %{status: :open}} = @domain.edit(c.admin, c.c1.id, %{status: "open"})
      end

      test "nil or a blank", c do
        for cleared <- [nil, ""] do
          {:ok, %{notes: "x"}} = @domain.edit(c.admin, c.c1.id, %{notes: "x"})
          assert {:ok, %{notes: nil}} = @domain.edit(c.admin, c.c1.id, %{notes: cleared})
        end
      end

      test "a blank, where the schema has a default", c do
        for blank <- ["", "  "] do
          {:ok, %{priority: :high}} = @domain.sort(c.admin, c.c1.id, %{priority: :high})

          assert {:ok, %{priority: nil, sla_hours: nil}} =
                   @domain.sort(c.admin, c.c1.id, %{priority: blank, sla_hours: blank})
        end

        # The function casts as Ecto does.
        {:ok, %{status: :closed}} = @domain.edit(c.admin, c.c1.id, %{status: :closed})
        assert {:ok, %{status: :open}} = @domain.edit(c.admin, c.c1.id, %{status: ""})
      end

      test "what validate: made nil", c do
        {:ok, %{notes: "x"}} = @domain.note(c.admin, c.c1.id, %{notes: "x"})
        assert {:ok, %{notes: nil}} = @domain.note(c.admin, c.c1.id, %{notes: "-"})
      end
    end

    test "the changeset of an update says that a field it was not given is not loaded", c do
      assert {:ok, _} = @domain.look(c.admin, c.c1.id, %{notes: "x"})
      assert_received {:subject, %Roost.NotLoaded{field: :subject}}

      # So a required field that is left out is not a blank one, as with required: on a field.
      preview = @domain.changeset(:edit_strict, c.admin, %{notes: "x"})
      assert preview.valid?
      assert preview.data.subject == nil
      assert {:ok, %{subject: "refund"}} = @domain.edit_strict(c.admin, c.c1.id, %{notes: "x"})
      assert {:error, failed} = @domain.edit_strict(c.admin, c.c1.id, %{subject: ""})
      assert failed.errors == @domain.changeset(:edit_strict, c.admin, %{subject: ""}).errors

      # A form starts from the schema's own values, which it can show.
      assert @domain.changeset(:edit, c.admin, %{}).data.status == :open
      assert @domain.changeset(:edit, c.admin, %{status: :open}).changes.status == :open
    end

    test "a write renews updated_at, and one that writes nothing leaves it", c do
      old = ~U[2020-01-01 00:00:00Z]
      stale = fn -> @repo.update_all(Roost.Test.Desk.Case, [set: [updated_at: old]], trusted: true) end
      stale.()
      assert {:ok, %{updated_at: ^old}} = @domain.note(c.admin, c.c1.id, %{})
      assert {:ok, %{updated_at: now, inserted_at: first}} = @domain.note(c.admin, c.c1.id, %{notes: "x"})
      assert DateTime.diff(DateTime.utc_now(), now) in 0..5
      assert first == @repo.get(Roost.Test.Desk.Case, c.c1.id, trusted: true).inserted_at

      stale.()
      given = ~U[2021-01-01 00:00:00Z]
      set = [notes: "y", updated_at: given]

      assert {:ok, %{updated_at: ^given}} =
               Roost.update(@repo, c.admin, Roost.Test.Desk.Case, :retitle_case, c.c1.id, set: set)
    end

    test "a lock that an update would not take is refused", c do
      assert_raise ArgumentError, ~r/optimistic_lock do not run/, fn ->
        @domain.edit_locked(c.admin, c.c1.id, %{subject: "new"})
      end
    end

    test "the changeset of arguments needs nothing from the scope" do
      assert @domain.changeset(:ask, %{}, %{by: 1}).valid?
    end

    test "a mixed form never puts back parameters removed by the changeset function", c do
      params = %{"subject" => "Changed", "by" => "?", "token" => "omit"}
      form = @domain.changeset(:scrubbed, c.admin, params)
      assert {:error, failed} = @domain.scrubbed(c.admin, c.c1.id, params)

      for cs <- [form, failed] do
        assert cs.params == %{"subject" => "Changed", "by" => "?"}
        assert Keyword.has_key?(cs.errors, :by)
      end
    end

    test "an invalid Ecto parameter set also invalidates a mixed form", c do
      refute @domain.changeset(:draft, c.admin, :invalid).valid?
      assert {:error, %Ecto.Changeset{valid?: false, action: :insert}} = @domain.draft(c.admin, :invalid)
    end

    test "argument errors and defaults preserve the schema, its redaction and its shape", c do
      params = %{"contents" => "unpublished"}
      form = @domain.changeset(:draft, c.admin, params)
      assert {:error, invalid} = @domain.draft(c.admin, Map.put(params, "count", "0"))
      assert invalid.errors[:count]

      for cs <- [form, invalid] do
        refute inspect(cs) =~ "unpublished"
        assert %Roost.DeclaredWriteTest.Draft{} = row = Ecto.Changeset.apply_changes(cs)
        refute Map.has_key?(row, :count)
      end

      assert form.params["count"] == 2
      assert form.types.count == :integer
    end

    test "an invalid update has form values, and valid input only writes accepted and set fields", c do
      params = %{"subject" => "x", "by" => "9223372036854775808"}
      assert {:error, cs} = @domain.rename(c.admin, c.c1.id, params)
      assert cs.errors[:subject] && cs.errors[:by]
      assert cs.data.notes == nil
      assert cs.action == :update
      assert {:ok, row} = @domain.rename(c.admin, c.c1.id, subject: "New title", by: 2)
      assert row.version == c.c1.version + 2
      assert row.subject == "New title"
    end

    test "a write that matched no row sends no event, and one that did sends it", c do
      assert {:ok, []} = @domain.purge(c.admin, [])
      assert {:ok, 0} = @domain.close_all(c.admin, where: expr(subject == "nothing"))
      refute_received {:roost_event, _}

      assert {:ok, %{}} = @domain.edit(c.admin, c.c1.id, %{})
      assert_received {:roost_event, %{operation: :edit, rows: [_]}}

      # A custom operation announces that it ran, whatever it wrote.
      assert {:ok, :nothing_written} = @domain.check(c.admin, c.c1.id)
      assert_received {:roost_event, %{operation: :check, rows: []}}
    end
  end
end

defmodule Roost.DeclaredWriteTest.DeclarationTest do
  use ExUnit.Case, async: false

  test "accept: beside changeset:, which would ignore it, is refused" do
    for kind <- ["create", "update", "delete"] do
      set = if kind == "delete", do: "set: [status: :closed], ", else: ""

      body =
        "#{kind} :a, Roost.Test.Desk.Case, #{set}accept: [:subject], changeset: &Roost.DeclaredWriteTest.Fun.retitle/2"

      assert Roost.Test.CompileError.domain(body) =~ "accept: would be ignored"
    end
  end
end
