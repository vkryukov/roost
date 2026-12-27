# Bare expressions in declared positions: the same trees as expr(...), verified at compile time.

defmodule Roost.DeclaredTest.Row do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:subject, :string)
    field(:status, Ecto.Enum, values: [:open, :closed], default: :open)
    field(:priority, Ecto.Enum, values: [:low, :normal, :high, :urgent], default: :normal)
    field(:sla_hours, :integer, default: 24)
    field(:version, :integer, default: 1)
    field(:meta, :map, source: :code)
    field(:closed_at, :utc_datetime)
    field(:deleted_at, :utc_datetime)
    timestamps()

    derive :explicit_late?, :boolean, expr(status == :open and inserted_at < ago(sla_hours, :hour))
    derive :bare_late?, :boolean, status == :open and inserted_at < ago(sla_hours, :hour)
    derive :explicit_over?, :boolean, expr(sla_hours > arg.max), args: [max: [type: :integer, default: 10]]
    derive :bare_over?, :boolean, sla_hours > arg.max, args: [max: [type: :integer, default: 10]]
  end

  permit [:read, :bump, :close, :retitle, :remove, :open, :literals, :explicit_literals, :map_literal],
         actor.role == :admin
end

defmodule Roost.DeclaredTest.Ops do
  def plain_code, do: "XY-1"
end

defmodule Roost.DeclaredTest.Explicit do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  alias Roost.DeclaredTest.Row
  alias Roost.Test.Desk.Priority

  read :list, Row, where: expr(status == :open), order_by: [desc: expr(coalesce(subject, "none")), asc: :id]
  read :both, Row, where: [expr(status == :open), expr(priority != :urgent)]
  create :open, Row, accept: [:subject], ensure: expr(subject != "forbidden")
  update :bump, Row, where: [expr(status == :open), expr(priority != :urgent)], set: [version: expr(version + 1)]
  update :retitle, Row, accept: [:subject], ensure: expr(subject != "forbidden")

  transition :close, Row, :status,
    from: :open,
    to: :closed,
    where: [expr(priority != :urgent), expr(version > 0)],
    set: [closed_at: expr(now()), version: expr(version + 1)]

  delete :remove, Row, set: [deleted_at: expr(now())]

  update :explicit_literals, Row,
    set: [version: -1, status: :closed, priority: Priority.one_step_up(), subject: Roost.DeclaredTest.Ops.plain_code()]
end

defmodule Roost.DeclaredTest.Bare do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  alias Roost.DeclaredTest.Row
  alias Roost.Test.Desk.Priority

  read :list, Row, where: status == :open, order_by: [desc: coalesce(subject, "none"), asc: :id]
  read :both, Row, where: [status == :open, priority != :urgent]
  create :open, Row, accept: [:subject], ensure: subject != "forbidden"
  update :bump, Row, where: [status == :open, priority != :urgent], set: [version: version + 1]
  update :retitle, Row, accept: [:subject], ensure: subject != "forbidden"

  transition :close, Row, :status,
    from: :open,
    to: :closed,
    where: [priority != :urgent, version > 0],
    set: [closed_at: now(), version: version + 1]

  delete :remove, Row, set: [deleted_at: now()]

  import Roost.DeclaredTest.Ops

  update :literals, Row, set: [version: -1, status: :closed, priority: Priority.one_step_up(), subject: plain_code()]
  update :map_literal, Row, accept: [:meta]
end

defmodule Roost.DeclaredTest do
  use ExUnit.Case, async: false
  import Roost.Expr
  import Roost.Test.DeskSeed, only: [scope: 1]

  alias Roost.DeclaredTest.{Bare, Explicit, Row}
  @repo Roost.Test.SqliteRepo

  setup do
    seeded = Roost.Test.DeskSeed.seed(@repo)
    Map.put(seeded, :rows, Enum.map([:c1, :c2, :c3, :c4], &@repo.get!(Row, seeded[&1].id, trusted: true)))
  end

  defp op(domain, name), do: domain.__roost__(:operation, name)
  defp derive(name), do: Roost.Schema.derived(Row, name)

  test "importing expressions leaves the ordinary Elixir string conversion alone" do
    status = :open
    assert to_string(status) == "open"
  end

  test "a printed rule reads back as the same condition" do
    for e <- [
          expr((status == :open) in [true]),
          expr((sla_hours < 24) in [false]),
          expr((not overdue?) in [true]),
          expr(sla_hours in [65, 66, 67]),
          expr(sla_hours < 24 == (status == :open)),
          expr(status not in [:open, :closed])
        ] do
      source = Roost.Expr.format(e)
      {rebuilt, _} = source |> Code.string_to_quoted!() |> Roost.Expr.build() |> Code.eval_quoted()
      assert {source, rebuilt} == {source, e}
    end
  end

  test "every declared position builds the tree expr(...) builds" do
    assert %{derive(:explicit_late?) | name: nil} == %{derive(:bare_late?) | name: nil}
    assert %{derive(:explicit_over?) | name: nil} == %{derive(:bare_over?) | name: nil}

    for name <- [:list, :both, :open, :bump, :retitle, :close, :remove],
        do: assert(op(Explicit, name) == op(Bare, name), "#{name} differs")
  end

  test "a literal set: value stays the Elixir term it was" do
    assert op(Bare, :literals).set == op(Explicit, :explicit_literals).set
    assert op(Bare, :map_literal).accept == [:meta]

    assert op(Bare, :literals).set == [
             version: -1,
             status: :closed,
             priority: Roost.Test.Desk.Priority.one_step_up(),
             subject: "XY-1"
           ]
  end

  test "literal set: values write the same row as before", c do
    [c1 | _] = c.rows
    assert {:ok, row} = Bare.literals(c.admin, c1)
    assert {row.version, row.status, row.priority, row.subject} == {-1, :closed, :normal, "XY-1"}
  end

  test "a where: list on a read applies every filter in the SQL", c do
    {sql, _} = Ecto.Adapters.SQL.to_sql(:all, @repo, Roost.build(c.admin, Row, where: op(Bare, :both).where))
    assert sql =~ "\"status\" = CAST(? AS TEXT)"
    assert sql =~ "\"priority\" != CAST(? AS TEXT)"
    assert c.admin |> Bare.both() |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([c.c1.id, c.c2.id, c.c3.id])
  end

  test "a where: list on an update and a transition applies every condition", c do
    [c1, _, _, c4] = c.rows

    for name <- [:bump, :close] do
      assert Bare.can?(c.admin, name, c4) == false
      assert Bare.can?(c.admin, name, c1) == true
    end

    assert Bare.bump(c.admin, c4) == {:error, :not_allowed}
    assert {:ok, %{version: 2}} = Bare.bump(c.admin, c1)
    assert Bare.close(c.admin, c4) == {:error, :not_allowed}
    assert {:ok, %{status: :closed}} = Bare.close(c.admin, c1)
  end

  test "mix roost.rules prints a where: list as one condition" do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    Mix.Tasks.Roost.Rules.run(["Roost.DeclaredTest.Bare"])
    assert_received {:mix_shell, :info, [printed]}

    assert printed =~
             "Roost.DeclaredTest.Bare.bump  update Roost.DeclaredTest.Row  ability :bump  target :one  where status == :open and priority != :urgent  set: [version: version + 1]\n"

    assert printed =~ "accept: [:subject]"
    assert Roost.Manifest.operation(Roost.manifest(Bare), :bump).set == [version: expr(version + 1)]

    assert printed =~ "where status in [:open] and priority != :urgent and version > 0  transition"
  end

  test "the compiler refuses a term that is not an expression" do
    assert_raise ArgumentError, ~r/expected an expression/, fn ->
      Roost.Compiler.pred(Ecto.Queryable.to_query(Row), %Roost.Compiler{schema: Row}, [expr(status == :open)])
    end

    assert_raise ArgumentError, ~r/expected an expression/, fn ->
      Roost.all(@repo, scope(%{id: 0, role: :admin}), Row, where: [[expr(status == :open)]])
    end
  end

  # Compile-time failures happen in the compiling process or in the checker it spawns.
  defp compile_error(body) do
    source = """
    defmodule Roost.DeclaredTest.Broken#{System.unique_integer([:positive])} do
      use Roost.Domain, repo: Roost.Test.SqliteRepo
      alias Roost.Test.Desk.Case, as: Ticket
    #{body}
    end
    """

    {message, _log} =
      ExUnit.CaptureLog.with_log(fn ->
        {pid, ref} = spawn_monitor(fn -> Code.compile_string(source) end)
        assert_receive {:DOWN, ^ref, :process, ^pid, {%ArgumentError{message: message}, _}}, 5_000
        message
      end)

    message
  end

  test "a domain expression naming a missing field fails at compile time" do
    message = compile_error("update :bump_case, Ticket, where: priorty != :urgent, set: [priority: :high]")
    assert message =~ "Roost.Test.Desk.Case has no field priorty"

    assert compile_error("read :r, Ticket, order_by: [asc: missing]") =~
             "order_by: Roost.Test.Desk.Case has no field missing"

    assert compile_error("update :bump_case, Ticket, set: [version: versoin + 1]") =~ "has no field versoin"
  end

  test "a literal where: is not a condition" do
    assert compile_error("read :r, Ticket, where: :open") =~ "expected a boolean condition, got :open"

    assert compile_error("update :bump_case, Ticket, set: [version: 1], ensure: 1") =~
             "expected a boolean condition, got 1"
  end

  test "Elixir nested inside a declared expression must be spliced" do
    assert compile_error("read :r, Ticket, where: status == Priority.default()") =~ "splice its value with ^"
    assert compile_error("@step 1\nupdate :bump_case, Ticket, set: [version: version + @step]") =~ "with ^(@step)"
    assert compile_error("x = %{y: 1}\nread :r, Ticket, where: version == x.y") =~ "with ^(x.y)"
  end
end
