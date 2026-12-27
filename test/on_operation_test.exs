# defoperation ..., on: Schema - a custom write on a schema, with the scope first and the body
# inline. Every test runs against SQLite, and against PostgreSQL too when ROOST_PG=1.

defmodule Roost.OnTest.Case do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:subject, :string)
    field(:status, Ecto.Enum, values: [:open, :closed], default: :open)
    field(:priority, Ecto.Enum, values: [:low, :normal, :high, :urgent], default: :normal)
    field(:version, :integer, default: 1)
    field(:agent_id, :integer)
    timestamps()
  end

  @touch [:touch_opaque, :touch_readable, :touch_detailed]
  @mine [:hand_off, :flagged | @touch]
  @admin [:adjust, :discard, :ids, :clash, :renumber, :liar, :fail_after_write]

  permit :read, actor.role == :admin
  permit :read, actor.role == :agent and agent_id == actor.id
  permit @admin ++ @mine, actor.role == :admin
  # An agent may read their high-priority case but not touch it.
  permit @touch, actor.role == :agent and agent_id == actor.id and priority != :high
  permit [:hand_off, :flagged], actor.role == :agent and agent_id == actor.id
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.OnTest.Domain, name) do
    use Roost.Domain, repo: repo, notify: [Roost.Test.Desk.Events]
    alias Roost.OnTest.Case
    alias Roost.Test.Desk.Note

    defoperation touch_opaque(_scope, t, _args), on: Case, allow: true, errors: :opaque do
      {:ok, _} = repo().insert(%Note{tenant_id: 1, body: "before the write"})
      Roost.update(t, set: [version: expr(version + 1)])
    end

    defoperation touch_readable(_scope, t, _args), on: Case, allow: true, errors: :readable do
      {:ok, _} = repo().insert(%Note{tenant_id: 1, body: "before the write"})
      Roost.update(t, set: [version: expr(version + 1)])
    end

    defoperation touch_detailed(_scope, t, _args), on: Case, allow: true, errors: :detailed do
      {:ok, _} = repo().insert(%Note{tenant_id: 1, body: "before the write"})
      Roost.update(t, set: [version: expr(version + 1)])
    end

    defoperation adjust(_scope, t, _args),
      on: Case,
      allow: true,
      where: priority != :urgent and version >= arg.min_version,
      args: [min_version: [type: :integer, default: 0]],
      returns: Case do
      Roost.update(t, where: expr(status == :open), set: [version: expr(version + 1)])
    end

    defoperation discard(_scope, t, _args),
      on: Case,
      kind: :delete,
      allow: true,
      where: priority != :urgent,
      returns: Case do
      Roost.delete(t, where: expr(status == :open))
    end

    defoperation misreport(_scope, t, _args),
      on: Case,
      kind: :delete,
      ability: :discard,
      allow: true,
      returns: Case do
      {:ok, {:deleted, id}} = Roost.delete(t)
      {:ok, {:deleted, to_string(id)}}
    end

    defoperation ids(_scope, t, _args),
      on: Case,
      target: :many,
      allow: true,
      where: priority != :urgent and version >= arg.min_version,
      args: [min_version: [type: :integer, default: 0]] do
      require Ecto.Query
      {:ok, t |> Roost.Target.to_query() |> Ecto.Query.select([x], x.id) |> repo().all() |> Enum.sort()}
    end

    defoperation clash(_scope, t, _args), on: Case, allow: true, args: [min_version: :integer] do
      Roost.update(t, args: %{min_version: 1}, set: [version: expr(version + 1)])
    end

    defoperation hand_off(_scope, t, args), on: Case, allow: true, args: [to: :integer], returns: Case do
      Roost.update(t, set: [agent_id: args.to])
    end

    defoperation renumber(_scope, t, _args), on: Case, allow: true, returns: :integer do
      with {:ok, row} <- Roost.update(t, set: [version: expr(version + 1)]), do: {:ok, row.version}
    end

    defoperation liar(_scope, t, _args), on: Case, allow: true, returns: :integer do
      with {:ok, _} <- Roost.update(t, set: [version: expr(version + 1)]), do: {:ok, "two"}
    end

    defoperation fail_after_write(_scope, t, _args), on: Case, allow: true do
      with {:ok, _} <- Roost.update(t, set: [version: expr(version + 1)]), do: {:error, :changed_my_mind}
    end

    defoperation flagged(_scope, t, _args), on: Case, allow: scope.flag?, returns: Case do
      Roost.update(t, set: [version: expr(version + 1)])
    end
  end

  defmodule Module.concat(Roost.OnTest, name) do
    use ExUnit.Case, async: false
    require Ecto.Query
    alias Roost.OnTest.Case
    alias Roost.Test.Desk.Note

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.OnTest.Domain, name)

    setup do
      seed = Roost.Test.DeskSeed.seed(@repo)
      admin = %{actor: %{id: 0, role: :admin}, tenant: 1}
      ada = %{actor: %{id: seed.ada.id, role: :agent}, tenant: 1}
      # The seed writes Roost.Test.Desk.Case rows; read them back as this test's schema.
      cases = for k <- [:c1, :c2, :c3, :c4, :c5], into: %{}, do: {k, @repo.get!(Case, seed[k].id, trusted: true)}
      seed |> Map.merge(cases) |> Map.merge(%{admin: admin, ada: ada})
    end

    defp version(id), do: @repo.get!(Case, id, trusted: true).version
    defp notes, do: @repo.aggregate(Note, :count, trusted: true)

    test "invalid input cannot run a custom write with no arguments", c do
      assert {:error, %Ecto.Changeset{valid?: false}} = @domain.renumber(c.admin, c.c1, :invalid)
      assert version(c.c1.id) == c.c1.version
      refute_received {:roost_event, _}
    end

    test "a rule miss is the error its errors: mode names, and rolls the body back", c do
      # c2 is Ada's but high priority (readable, not touchable); c3 is Ben's (not readable).
      for {mode, readable} <- [opaque: :not_found, readable: :not_allowed, detailed: :forbidden] do
        on = :"touch_#{mode}"

        assert apply(@domain, on, [c.ada, c.c2]) == {:error, readable}
        assert apply(@domain, on, [c.ada, c.c3]) == {:error, :not_found}
        assert {:ok, %Case{version: 2}} = apply(@domain, on, [c.ada, c.c1])
        @repo.update_all(Case, [set: [version: 1]], trusted: true)
      end

      assert notes() == 3
      assert version(c.c2.id) == 1
    end

    test "a body that returns an error after a write rolls the write back", c do
      assert @domain.fail_after_write(c.admin, c.c1) == {:error, :changed_my_mind}
      assert version(c.c1.id) == 1
    end

    test "the declared where: and the body's where: both guard the write", c do
      # The declared precondition: c4 is urgent.
      assert @domain.adjust(c.admin, c.c4) == {:error, :not_allowed}
      assert @domain.discard(c.admin, c.c4) == {:error, :not_allowed}
      # The body's precondition: c3 is closed.
      @repo.update_all(Ecto.Query.where(Case, id: ^c.c3.id), [set: [status: :closed]], trusted: true)
      assert @domain.adjust(c.admin, c.c3) == {:error, :not_allowed}
      assert @domain.discard(c.admin, c.c3) == {:error, :not_allowed}
      assert {version(c.c4.id), version(c.c3.id)} == {1, 1}
      assert @repo.get(Case, c.c4.id, trusted: true) && @repo.get(Case, c.c3.id, trusted: true)

      # Both hold.
      assert {:ok, %Case{version: 2}} = @domain.adjust(c.admin, c.c1)
      id = c.c2.id
      assert {:ok, {:deleted, ^id}} = @domain.discard(c.admin, c.c2)
    end

    test "a declared where: reading arg. sees the operation's cast argument", c do
      assert @domain.adjust(c.admin, c.c1, %{"min_version" => "5"}) == {:error, :not_allowed}
      assert version(c.c1.id) == 1
      assert {:ok, %Case{version: 2}} = @domain.adjust(c.admin, c.c1, %{"min_version" => "1"})
    end

    test "Roost.Target.to_query applies the declared where: and its arguments", c do
      assert @domain.ids(c.admin, [c.c1.id, c.c4.id]) == {:ok, [c.c1.id]}
      assert @domain.ids(c.admin, [c.c1.id, c.c4.id], %{"min_version" => "5"}) == {:ok, []}
    end

    test "a body args: that redefines a declared argument raises", c do
      assert_raise ArgumentError, ~r/redefine the operation's declared arguments/, fn ->
        @domain.clash(c.admin, c.c1, %{min_version: 1})
      end
    end

    test "can? and load: [can: ...] are the gate, the rule and the declared where:", c do
      flag = Map.put(c.ada, :flag?, true)
      no_flag = Map.put(c.ada, :flag?, false)
      refute @domain.can?(no_flag, :flagged, c.c1)
      assert @domain.can?(flag, :flagged, c.c1)
      assert @domain.flagged(no_flag, c.c1) == {:error, :not_allowed}
      assert [%{can: %{flagged: false}}] = @domain.load(no_flag, [c.c1], can: [:flagged])
      assert [%{can: %{flagged: true}}] = @domain.load(flag, [c.c1], can: [:flagged])

      refute @domain.can?(c.admin, :discard, c.c4)
      assert @domain.can?(c.admin, :discard, c.c1)
      assert_raise ArgumentError, ~r/reads its arguments/, fn -> @domain.can?(c.admin, :adjust, c.c1) end
    end

    test "the event has the operation's kind, schema and the returned row's id", c do
      {:ok, _} = @domain.adjust(c.admin, c.c1)
      id = c.c1.id
      assert_received {:roost_event, %Roost.Event{kind: :update, operation: :adjust, schema: Case, ids: [^id]}}
      {:ok, _} = @domain.discard(c.admin, c.c2)
      assert_received {:roost_event, %Roost.Event{kind: :delete, operation: :discard, schema: Case}}
      {:error, _} = @domain.fail_after_write(c.admin, c.c3)
      refute_received {:roost_event, %Roost.Event{operation: :fail_after_write}}
    end

    test "the manifest shows the schema, kind, where and custom marker", _c do
      m = Roost.manifest(@domain)

      assert %{kind: :delete, schema: Case, where: {:op, :!=, _}, custom: %{run: true, transaction: true}} =
               Roost.Manifest.operation(m, :discard)
    end

    test "a body whose result does not match returns: rolls back", c do
      assert_raise ArgumentError, ~r/liar: result does not match/, fn -> @domain.liar(c.admin, c.c1) end
      assert version(c.c1.id) == 1
      assert_raise ArgumentError, ~r/misreport: result does not match/, fn -> @domain.misreport(c.admin, c.c1) end
      assert version(c.c1.id) == 1
      refute_received {:roost_event, _}
    end
  end
end

defmodule Roost.OnTest.Compile do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  defp domain(body, name \\ "Roost.OnTest.Bad") do
    Code.compile_string("""
    defmodule #{name} do
      use Roost.Domain, repo: Roost.Test.SqliteRepo
      #{body}
    end
    """)
  end

  test "allow: is required, transaction?: false is refused, kind: is :update or :delete" do
    for {opts, message} <- [
          {"on: Roost.OnTest.Case", ~r/needs allow:/},
          {"on: Roost.OnTest.Case, allow: true, transaction?: false", ~r/unknown options \[:transaction\?\]/},
          {"on: Roost.OnTest.Case, allow: true, kind: :create", ~r/kind: must be :update or :delete/},
          {"on: Roost.OnTest.Case, allow: true, set: [version: 1]", ~r/unknown options \[:set\]/}
        ] do
      assert_raise ArgumentError, message, fn ->
        domain("defoperation f(_scope, t, _args), #{opts} do Roost.update(t, []) end")
      end
    end

    assert_raise ArgumentError, ~r/needs allow:/, fn ->
      domain("defoperation g(_scope, _args), returns: :ok do {:ok, :ok} end")
    end
  end

  test "an on: operation that no permit names warns" do
    warning =
      capture_io(:stderr, fn ->
        domain(
          "defoperation nobody(_scope, t, _args), on: Roost.OnTest.Case, allow: true do Roost.update(t, []) end",
          "Roost.OnTest.Unpermitted"
        )
      end)

    assert warning =~ "nobody: no permit in Roost.OnTest.Case names it"
  end
end
