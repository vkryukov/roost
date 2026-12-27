# Roost.explain: one operation on one row, as data. Every test runs against SQLite, and against
# PostgreSQL too when ROOST_PG=1.

defmodule Roost.ExplainTest.Case do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:subject, :string)
    field(:status, Ecto.Enum, values: [:open, :closed], default: :open)
    field(:priority, Ecto.Enum, values: [:low, :normal, :high, :urgent], default: :normal)
    field(:notes, :string)
    field(:deleted_at, :utc_datetime)
    field(:agent_id, :integer)
  end

  permit [:read, :flag, :add_case], actor.role == :admin
  permit :read, actor.role == :agent and agent_id == actor.id
  permit :flag, actor.role == :agent and agent_id == actor.id
  forbid :all, not is_nil(deleted_at)
  hide :notes, unless: actor.role == :admin
end

for {repo, name} <- [{Roost.Test.SqliteRepo, Sqlite}, {Roost.Test.PgRepo, Postgres}] do
  defmodule Module.concat(Roost.ExplainTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.ExplainTest.Case

    read :urgent_cases, Case, where: priority == :urgent
    read :case_by_notes, Case, by: :notes
    create :add_case, Case, accept: [:subject]

    # An admin-only custom write, checked against the :flag ability.
    defoperation flag_case(_scope, cases, args),
      on: Case,
      ability: :flag,
      allow: actor.role == :admin,
      where: status == :open,
      args: [n: [type: :integer, min: 1, default: 1]] do
      Roost.update(cases, set: [priority: args.n && :high])
    end

    defoperation ping(_scope, _args), allow: true do
      {:ok, :pong}
    end
  end
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.ExplainTest, name) do
    use ExUnit.Case, async: false
    alias Roost.Test.QueryCount

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.ExplainTest.Domain, name)

    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    defp explain(scope, op, id, args \\ %{}) do
      {1, {:ok, e}} = QueryCount.count(@repo, fn -> Roost.explain(@domain, scope, op, id, args) end)
      e
    end

    test "a gate, the ability's rules and the precondition, in one statement", c do
      e = explain(c.agent, :flag_case, c.c1.id)

      assert %{operation: :flag_case, ability: :flag, exists?: true, readable?: true, allowed?: false} = e
      assert e.gate == %{source: "actor.role == :admin", result: false}
      assert e.precondition == %{source: "status == :open", held?: true}
      assert [%{source: "permit [:read, :flag, :add_case], " <> _, matched?: false}, %{matched?: true}] = e.permits
      assert [%{source: "forbid :all, not is_nil(deleted_at)", matched?: false}] = e.forbids

      assert %{allowed?: true, gate: %{result: true}} = explain(c.admin, :flag_case, c.c1.id)
    end

    test "a read's declared where: excludes a row the scope can read", c do
      e = explain(c.admin, :urgent_cases, c.c1.id)
      assert %{readable?: true, precondition: %{held?: false}, allowed?: false, gate: nil, ability: :read} = e
      assert %{allowed?: true} = explain(c.admin, :urgent_cases, c.c4.id)
    end

    test "a read by key by a field masked for the scope", c do
      assert %{by: %{field: :notes, visible?: false}, readable?: true, allowed?: false} =
               explain(c.agent, :case_by_notes, c.c1.id)

      assert %{by: %{visible?: true}, allowed?: true} = explain(c.admin, :case_by_notes, c.c1.id)
    end

    test "no row: a missing id, another tenant", c do
      for id <- [-1, c.c5.id] do
        e = explain(c.admin, :flag_case, id)
        refute e.exists? or e.readable? or e.allowed? or e.precondition.held?
        refute Enum.any?(e.permits ++ e.forbids, & &1.matched?)
      end
    end

    test "invalid args, an uncastable key, a create and a defoperation without on:", c do
      assert {:error, %Ecto.Changeset{}} = Roost.explain(@domain, c.admin, :flag_case, c.c1.id, %{n: 0})
      assert {:ok, %{exists?: false}} = Roost.explain(@domain, c.admin, :flag_case, "nope")
      assert {:ok, %{exists?: false}} = Roost.explain(@domain, c.admin, :flag_case, nil)
      assert_raise ArgumentError, fn -> Roost.explain(@domain, c.admin, :add_case, c.c1.id) end
      assert_raise ArgumentError, fn -> Roost.explain(@domain, c.admin, :ping, c.c1.id) end
      assert_raise ArgumentError, fn -> Roost.explain(@domain, c.admin, :nope, c.c1.id) end
    end

    test "inspect prints a short summary", c do
      text = inspect(explain(c.agent, :flag_case, c.c1.id))
      assert text =~ "#Roost.Explanation<flag_case on Roost.ExplainTest.Case: not allowed; exists, readable"
      assert text =~ "gate actor.role == :admin (no)"
    end
  end
end
