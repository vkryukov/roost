# A caller adopts one checked command alongside existing CRUD and a trusted callback.
# Cover a parent read through its children's rules, including a child mask on the reload.
defmodule Roost.Adoption.Scope do
  use Roost.Scope, actor: :user, tenant: :org, required: [:org, user: [:role]]
  defstruct [:user, :org]
end

defmodule Roost.Adoption.Entry do
  use Roost.Schema, id: :id, tenant: :tenant_id

  schema "desk_cases" do
    field(:subject, :string, required: true, format: ~r/^[A-Za-z ]+$/)
    field(:notes, :string)
    field(:agent_id, :id)
    timestamps()
    predicate :mine?, agent_id == actor.id
    derive :caption, :string, from: [:subject], with: &__MODULE__.caption/2
  end

  @owner expr(mine?)
  permit [:read, :open, :remove], @owner
  permit :read, actor.role == :admin
  hide :notes, unless: actor.role == :admin
  def caption(row, _scope), do: String.upcase(row.subject)
end

defmodule Roost.Adoption.Agent do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_agents" do
    field(:name, :string)
    field(:active?, :boolean, source: :active)
    has_many(:entries, Roost.Adoption.Entry, foreign_key: :agent_id)
    predicate :assigned?, exists(entries, mine?)
    derive :matching, :integer, expr(count(entries, mine?))
    predicate :listed?, coalesce(active?, false) and assigned?
  end

  permit :read, listed?
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.Adoption.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.Adoption.{Agent, Entry}

    read :entries, Entry
    read :entry, Entry, by: :id
    create :open, Entry, accept: [:agent_id, :subject, :notes]
    delete :remove, Entry, target: :one

    defoperation echo(scope, _args), allow: true, returns: :any do
      {:ok, scope}
    end

    defoperation legacy(scope, args), allow: true do
      Roost.Test.Desk.Ops.fail(args, scope)
    end

    read :queue, Agent, by: :id, load: [:entries, :matching]

    defoperation add(scope, args),
      allow: true,
      args: [title: [type: :string, required: true]],
      returns: Agent do
      with true <- scope.user.active? || {:error, :not_allowed},
           {:ok, _} <- open(scope, %{agent_id: scope.user.id, subject: args.title, notes: "private"}),
           do: queue(scope, scope.user.id)
    end
  end

  defmodule Module.concat(Roost.AdoptionTest, name) do
    use ExUnit.Case, async: false
    alias Roost.Adoption.{Agent, Entry, Scope}
    @repo repo
    @domain Module.concat(Roost.Adoption.Domain, name)
    @moduletag tags

    setup do
      c = Roost.Test.DeskSeed.seed(@repo)
      Map.put(c, :scope, %Scope{org: 1, user: %{id: c.ada.id, role: :agent, active?: true}})
    end

    test "missing top-level facts name the scope without printing it" do
      scope = %{private_marker: "hidden input"}

      for {fact, call} <- [
            actor: fn -> @domain.entries(Map.put(scope, :tenant, 1)) end,
            tenant: fn -> @domain.open(scope, %{subject: "A"}) end
          ] do
        error = assert_raise ArgumentError, call
        assert error.message =~ "#{inspect(fact)}, which is missing from the scope"
        refute error.message =~ "hidden input"
      end
    end

    test "a callback receives a proper struct and only a clock expression needs :now", c do
      import Roost.Expr
      assert @domain.echo(c.scope) == {:ok, c.scope}
      assert @domain.entries(c.scope, where: expr(true or inserted_at < now())) != []

      for where <- [expr(inserted_at < now()), expr(inserted_at < ago(1, :hour))] do
        assert_raise ArgumentError, ~r/Roost.Adoption.Scope.*:now.*defstruct/, fn ->
          @domain.entries(c.scope, where: where)
        end
      end

      for scope <- [%{}, %Roost.Test.Desk.Scope{}] do
        assert {:ok, %{now: %DateTime{microsecond: {0, 0}}} = prepared} = @domain.echo(scope)
        assert @domain.echo(prepared) == {:ok, prepared}
        explicit = %{prepared | now: ~U[2025-01-01 00:00:00Z]}
        assert @domain.echo(explicit) == {:ok, explicit}
      end
    end

    test "a read in the body of a checked function applies parent and child rules", c do
      assert {:ok, %{matching: 3, entries: entries}} = @domain.add(c.scope, %{title: "New issue"})
      assert length(entries) == 3
      assert Enum.all?(entries, &is_nil(&1.notes))
      item = Enum.find(entries, &(&1.subject == "New issue"))
      assert {:ok, %{caption: "NEW ISSUE", notes: nil}} = @domain.entry(c.scope, item.id, load: [:caption])
      assert {:ok, %{notes: "private"}} = @domain.entry(c.admin, item.id)
      assert {:error, :not_found} = @domain.queue(c.scope, c.ben.id)
      assert {:error, :not_found} = @domain.queue(%{c.scope | org: 2}, c.ada.id)
      assert {:error, :nope} = @domain.legacy(c.scope)
    end

    test "the check in the body and the independent row policy both apply", c do
      assert {:error, :not_allowed} = @domain.add(put_in(c.scope.user.active?, false).scope, %{title: "Blocked"})
      assert {:error, :not_allowed} = @domain.open(c.scope, %{subject: "Other", agent_id: c.ben.id})
      assert {:error, %Ecto.Changeset{}} = @domain.add(c.scope, %{title: "!"})
      assert length(@domain.entries(c.scope)) == 2
      assert_raise ArgumentError, ~r/one row/, fn -> @domain.remove(c.scope, Roost.Query.new(Entry)) end
      assert Roost.Expr.format(Roost.Schema.derived(Agent, :assigned?).expr) == "exists(entries, mine?)"
      assert Roost.Expr.format(Roost.Schema.derived(Agent, :matching).expr) == "count(entries, mine?)"
    end
  end
end

defmodule Roost.DiscoveryTest do
  use ExUnit.Case, async: false
  alias Roost.Adoption.{Agent, Entry}
  alias Roost.Adoption.Domain.Sqlite, as: Domain

  test "a reader can follow a named operation through the read to the rule and mask" do
    refute Roost.Schema.schema?(Domain)

    text =
      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Roost.Rules.run(["Roost.Adoption.Domain.Sqlite", "Roost.Adoption.Agent", "Roost.Adoption.Entry"])
      end)

    assert text =~ "Sqlite.add  allow true  returns Roost.Adoption.Agent"
    assert text =~ "Sqlite.queue  read Roost.Adoption.Agent  by :id  load [:entries, :matching]"
    assert text =~ "Sqlite.legacy  allow true  returns :any"
    assert text =~ "exists(entries, mine?)"
    assert text =~ "agent_id == actor.id"
    assert text =~ "notes unless actor.role == :admin"
    assert_raise Mix.Error, ~r/not a Roost/, fn -> Mix.Tasks.Roost.Rules.run(["String"]) end
  end

  test "distinguishes derived facts from grants and marks custom writes" do
    text =
      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Roost.Rules.run(["Roost.Test.Desk.Sqlite", "Roost.Test.Desk.Agent"])
      end)

    assert text =~ ~r/predicate +overloaded\? = open_cases >= arg.max_open/
    assert text =~ "escalate_case  update Roost.Test.Desk.Case  ability :escalate_case  allow true  check callback"
    assert text =~ ~s(ensure subject != "forbidden")
  end

  test "the same facts are accessible as data with no request or SQL execution" do
    m = Roost.manifest(Domain)
    assert m.schemas[Entry].masks == [notes: {:op, :==, [{:actor, [:role]}, {:lit, :admin}]}]
    assert [{:permit, [:read], {:ref, [], :listed?}}] = m.schemas[Agent].rules

    assert Enum.find(m.schemas[Agent].derives, &(&1.name == :assigned?)).expr ==
             {:exists, :entries, {:ref, [], :mine?}}

    assert Roost.Manifest.operation(m, :add).allow == true
  end
end
