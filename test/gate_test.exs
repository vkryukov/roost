# `allow:` on a defoperation: true, or a condition on the caller.
defmodule Roost.GateTest.Domain do
  use Roost.Domain, repo: Roost.Test.SqliteRepo

  defoperation admin_only(_scope, args),
    allow: actor.role == :admin,
    args: [n: [type: :integer, min: 1]],
    returns: :integer do
    {:ok, repo().aggregate(Roost.Test.Desk.Case, :count, trusted: true) + args.n}
  end

  defoperation staff(_scope, _args), allow: actor.role in [:admin, :rep], returns: :ok do
    {:ok, :ok}
  end

  defoperation internal(_scope, _args), allow: scope.internal? and not actor.suspended?, returns: :ok do
    {:ok, :ok}
  end

  defoperation senior(_scope, _args), allow: actor.level >= 3 and actor.role in [:admin, :rep], returns: :ok do
    {:ok, :ok}
  end

  defoperation known(_scope, _args), allow: if(coalesce(actor.level, 0) + 1 > 2, do: true, else: false), returns: :ok do
    {:ok, :ok}
  end

  defoperation current(_scope, _args), allow: actor.until > scope.from, returns: :ok do
    {:ok, :ok}
  end
end

defmodule Roost.GateTest do
  use ExUnit.Case, async: false
  alias Roost.GateTest.Domain
  alias Roost.Test.{CompileError, QueryCount, SqliteRepo}

  defp scope(actor, facts \\ %{}), do: Map.merge(%{actor: actor, tenant: 1}, facts)

  test "a condition admits its callers and denies others before any SQL or argument cast" do
    assert {:ok, _} = Domain.admin_only(scope(%{role: :admin}), %{n: 1})

    assert {0, {:error, :not_allowed}} =
             QueryCount.count(SqliteRepo, fn -> Domain.admin_only(scope(%{role: :rep}), %{n: 1}) end)

    assert {:error, :not_allowed} = Domain.admin_only(scope(%{role: :rep}), %{n: 0})
    assert {:error, %Ecto.Changeset{}} = Domain.admin_only(scope(%{role: :admin}), %{n: 0})
    assert {:ok, :ok} = Domain.staff(scope(%{role: :rep}))
    assert {:error, :not_allowed} = Domain.staff(scope(%{role: :guest}))
  end

  test "a condition means what it means in a rule" do
    assert {:ok, :ok} = Domain.internal(scope(%{suspended?: false}, %{internal?: true}))
    assert {:ok, :ok} = Domain.senior(scope(%{role: :rep, level: 3}))
    assert {:ok, :ok} = Domain.known(scope(%{level: 2}))
    assert {:error, :not_allowed} = Domain.known(scope(%{level: nil}))

    assert_raise ArgumentError, ~r/internal allow.*scope.internal\?/, fn ->
      Domain.internal(scope(%{suspended?: false}, %{internal?: "false"}))
    end

    for {actor, facts} <- [
          {%{suspended?: true}, %{internal?: true}},
          {%{suspended?: false}, %{internal?: false}},
          {%{suspended?: false}, %{internal?: nil}}
        ],
        do: assert({:error, :not_allowed} = Domain.internal(scope(actor, facts)))

    for actor <- [%{role: :rep, level: 2}, %{role: :rep, level: nil}, %{role: nil, level: 3}, nil],
        do: assert({:error, :not_allowed} = Domain.senior(scope(actor)))
  end

  test "a fact the scope does not have raises, as in a rule, and admits no one" do
    assert_raise ArgumentError, ~r/reads :role, which is missing/, fn -> Domain.staff(scope(%{})) end
    assert_raise ArgumentError, ~r/reads :suspended\?, which/, fn -> Domain.internal(scope(%{}, %{internal?: true})) end
  end

  test "a comparison that only the database can make raises" do
    facts = %{from: ~U[2026-01-01 00:00:00Z]}

    assert_raise ArgumentError, ~r/check it in the body/, fn ->
      Domain.current(scope(%{until: ~U[2027-01-01 00:00:00Z]}, facts))
    end

    assert {:error, :not_allowed} = Domain.current(scope(%{until: nil}, facts))
  end

  test "the manifest keeps the condition" do
    ops = Roost.manifest(Domain).operations
    allow = fn name -> Enum.find(ops, &(&1.name == name)).allow end
    assert allow.(:admin_only) == {:op, :==, [{:actor, [:role]}, {:lit, :admin}]}
    assert Roost.Expr.format(allow.(:staff)) == "actor.role in [:admin, :rep]"
  end

  test "a condition that operations share is a function" do
    assert Code.eval_string("""
           defmodule Roost.GateTest.Shared do
             use Roost.Domain, repo: Roost.Test.SqliteRepo
             defoperation go(_scope, _args), allow: Roost.GateTest.staff(), returns: :ok do
               {:ok, :ok}
             end
           end
           Roost.GateTest.Shared.go(%{actor: %{role: :rep}, tenant: 1})
           """)
           |> elem(0) == {:ok, :ok}
  end

  require Roost.Expr
  def staff, do: Roost.Expr.expr(actor.role in [:admin, :rep])

  @takes "takes true or a condition on the caller"

  for {label, allow, expected} <- [
        {"a name", ":admin", @takes},
        {"false", "false", @takes},
        {"nil", "nil", @takes},
        {"a list", "[:admin]", @takes},
        {"a value that is no expression", "String.length(\"x\")", @takes},
        {"a condition on a row", "rep_id == actor.id", "has rep_id, and a gate reads only facts of the scope"},
        {"an argument", "arg.n == 1", "a gate reads only facts of the scope"},
        {"the time", "actor.until > now()", "has now(), and a gate"},
        {"related rows", "actor.admin or exists(cases, true)", "a gate reads only facts"}
      ] do
    test "refused: " <> label do
      assert CompileError.message("""
             use Roost.Domain, repo: Roost.Test.SqliteRepo
             defoperation go(_scope, _args), allow: #{unquote(allow)}, returns: :ok do
               {:ok, :ok}
             end
             """) =~ unquote(expected)
    end
  end
end
