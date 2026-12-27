defmodule Roost.OperationTest.Explicit do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:agent_id, :integer)
    field(:notes, :string)
    derive :mine?, :boolean, expr(agent_id == actor.id)
  end

  permit :read, actor.role == :agent and mine?
  permit :read, expr(actor.role == :admin)
  forbid :read, expr(scope.blocked?)
  hide :notes, unless: expr(actor.role == :admin)
end

defmodule Roost.OperationTest.Short do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:agent_id, :integer)
    field(:notes, :string)
    predicate :mine?, agent_id == actor.id
  end

  permit :read, actor.role == :agent and mine?
  rule = expr(actor.role == :admin)
  permit :read, rule
  forbid :read, scope.blocked?
  hide :notes, unless: actor.role == :admin
end

defmodule Roost.OperationTest.Tell do
  def handle_event(event), do: send(self(), {:told, event.operation})
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.OperationTest.Domain, name) do
    use Roost.Domain, repo: repo, notify: [Roost.OperationTest.Tell]
    import Ecto.Query, only: [from: 2]
    alias Roost.Test.Desk.Case

    defoperation stats(scope, args),
      allow: scope.reporting?,
      args: [number: [type: :integer, min: 1, required: true]],
      returns: {:map, [numbers: {:array, :integer}, available: :boolean]} do
      send(self(), {:checked, scope.reporting?, repo().in_transaction?()})
      {:ok, %{numbers: [args.number], available: true}}
    end

    defoperation aliased(_scope, _args), allow: actor.operator?, returns: :ok do
      {:ok, :ok}
    end

    defoperation report(_scope, _args), allow: actor.operator?, returns: {:one_of, [:ready, :waiting]} do
      {:ok, :ready}
    end

    defoperation leak(_scope, _args), allow: scope.reporting?, returns: {:map, [count: :integer]} do
      repo().delete_all(Case, trusted: true)
      {:ok, %{count: 1, private: "should never escape"}}
    end

    defoperation in_steps(_scope, args),
      allow: scope.reporting?,
      transaction: false,
      args: [id: [type: :integer, required: true], answer: :string],
      returns: :ok do
      send(self(), {:in_transaction?, repo().in_transaction?()})
      {:ok, _} = transact(fn -> {:ok, repo().delete_all(from(c in Case, where: c.id == ^args.id), trusted: true)} end)
      if args.answer == "no", do: {:error, :too_late}, else: {:ok, if(args.answer, do: args.answer, else: :ok)}
    end

    defoperation internal(_scope, _args), allow: true, returns: {:array, Case} do
      {:ok, repo().all(Case, trusted: true)}
    end

    defoperation price(_scope, _args), allow: true, returns: :decimal do
      {:ok, Decimal.new("12.50")}
    end

    defoperation today(_scope, _args), allow: true, returns: :date, do: {:ok, ~D[2026-12-18]}

    defoperation stamp(_scope, _args), allow: true, returns: :utc_datetime do
      {:ok, DateTime.utc_now() |> DateTime.truncate(:second)}
    end

    defoperation day_counts(_scope, _args), allow: true, returns: {:map, [day: :date, count: :integer]} do
      {:ok, %{day: ~D[2026-12-18], count: 3}}
    end

    defoperation echo_id(_scope, args), allow: true, args: [id: :uuid, ids: {:array, :uuid}], returns: :uuid do
      {:ok, args.id}
    end
  end

  defmodule Module.concat(Roost.OperationTest, name) do
    use ExUnit.Case, async: false
    alias Roost.OperationTest.{Explicit, Short}
    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.OperationTest.Domain, name)

    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    test "equivalent declarations compile to identical data, rules and SQL", c do
      for what <- [:rules, :hidden, :derives], do: assert(Explicit.__roost__(what) == Short.__roost__(what))
      assert Roost.Rules.list(Explicit) == Roost.Rules.list(Short)
      scope = %{actor: c.agent.user, tenant: 1, blocked?: false}
      sql = fn schema -> Ecto.Adapters.SQL.to_sql(:all, @repo, Roost.build(scope, schema)) end
      assert sql.(Explicit) == sql.(Short)
      assert [nil, nil] == Enum.map(Roost.all(@repo, scope, Short), & &1.notes)
      assert [] == Roost.all(@repo, %{scope | blocked?: true}, Short)
      assert [] == Roost.all(@repo, put_in(scope.actor.id, nil), Short)
      assert Enum.all?(Roost.all(@repo, %{scope | actor: c.admin.user}, Short), &(&1.notes == "secret"))
    end

    test "caller gate precedes casting and the private implementation" do
      for scope <- [%{reporting?: false}, %{reporting?: nil}] do
        assert {:error, :not_allowed} = @domain.stats(scope, %{reporting?: true})
      end

      assert {:error, %Ecto.Changeset{}} = @domain.stats(%{reporting?: true}, %{number: 0})
      refute_received {:checked, _, _}
      assert {:ok, %{numbers: [7]}} = @domain.stats(%{reporting?: true}, %{"number" => "7"})
      assert_received {:checked, true, true}
      refute function_exported?(@domain, :__roost_body_stats__, 2)
      assert {:error, :not_allowed} = @domain.report(%{actor: nil})
      assert {:ok, :ok} = @domain.aliased(%Roost.Test.Desk.Scope{user: %{operator?: true}})
      assert {:ok, :ready} = @domain.report(%Roost.Test.Desk.Scope{user: %{operator?: true}})
    end

    test "extra fields fail inside the transaction and roll back", c do
      assert_raise ArgumentError, ~r/leak: result does not match/, fn -> @domain.leak(%{reporting?: true}) end
      assert @repo.get!(Short, c.c1.id, trusted: true)
    end

    test "without the transaction the body commits in steps, and an error undoes nothing", c do
      scope = %{reporting?: true}
      assert {:error, :not_allowed} = @domain.in_steps(%{reporting?: false}, %{id: c.c1.id})
      assert {:error, %Ecto.Changeset{}} = @domain.in_steps(scope, %{})
      refute_received {:in_transaction?, _}

      assert {:error, :too_late} = @domain.in_steps(scope, %{id: c.c1.id, answer: "no"})
      assert_received {:in_transaction?, false}
      refute_received {:told, _}
      refute @repo.get(Short, c.c1.id, trusted: true)

      assert_raise ArgumentError, ~r/in_steps: result does not match/, fn ->
        @domain.in_steps(scope, %{id: 0, answer: "what"})
      end
    end

    test "its event is delivered when the body returns, or with the caller's transaction", c do
      scope = %{reporting?: true}
      assert {:ok, :ok} = @domain.in_steps(scope, %{id: c.c1.id})
      assert_received {:told, :in_steps}

      @domain.transact(fn ->
        assert {:ok, :ok} = @domain.in_steps(scope, %{id: 0})
        refute_received {:told, _}
        {:ok, nil}
      end)

      assert_received {:told, :in_steps}

      {:error, :undone} =
        @domain.transact(fn -> with({:ok, _} <- @domain.in_steps(scope, %{id: 0}), do: {:error, :undone}) end)

      refute_received {:told, _}
    end

    test "a declaration's result is data, and a list of structs is returned as it is" do
      assert %{allow: {:scope, [:reporting?]}, returns: {:map, _}} =
               Roost.Manifest.operation(Roost.manifest(@domain), :stats)

      assert {:ok, [%Roost.Test.Desk.Case{} | _]} = @domain.internal(%{})
    end

    test "an argument and a result declared with the same spelling have the same type" do
      op = Roost.Manifest.operation(Roost.manifest(@domain), :echo_id)
      assert op.returns == Ecto.UUID
      assert [%{name: :id, type: Ecto.UUID}, %{name: :ids, type: {:array, Ecto.UUID}}] = op.args
      id = Ecto.UUID.generate()
      assert {:ok, ^id} = @domain.echo_id(%{}, %{id: id})
    end
  end
end

defmodule Roost.DeclarationTest do
  use ExUnit.Case, async: false

  import Roost.Expr, only: [expr: 1]

  defmodule Repo do
    def in_transaction?, do: false

    def get_dynamic_repo, do: __MODULE__

    def transact(fun, opts) do
      send(self(), {:options, opts})
      fun.()
    end
  end

  test "transact/2 gives its options to the Repo" do
    assert {:ok, 1} = Roost.Transaction.transact(Repo, fn -> {:ok, 1} end, timeout: 50)
    assert_received {:options, [timeout: 50]}
  end

  test "a printed rule keeps the grouping of spliced alternative identities" do
    mine = expr(user_id == actor.id or token_hash == scope.token_hash)
    rule = expr(^mine and not is_nil(token_hash) and coalesce(active?, false))

    assert Roost.Expr.format(rule) ==
             "(user_id == actor.id or token_hash == scope.token_hash) and not is_nil(token_hash) and coalesce(active?, false)"
  end

  test "conditional expiry and aggregate arithmetic survive policy inspection" do
    live =
      expr(
        cond do
          pending? -> inserted_at > ago(14, :day)
          true -> expires_at > now()
        end
      )

    assert Roost.Expr.format(live) == "if(pending?, do: inserted_at > ago(14, :day), else: expires_at > now())"

    assert Roost.Expr.format(expr(count(entries) + 2 * weight <= arg.cap)) ==
             "count(entries) + 2 * weight <= arg.cap"
  end

  test "binary data cannot be passed off as a JSON string" do
    assert_raise ArgumentError, ~r/result does not match/, fn ->
      Roost.Operation.check!(%{name: :label, returns: :string}, <<255>>)
    end
  end

  defp check(type, value) do
    op = Roost.Operation.new(:custom, :typed, nil, [allow: true, returns: type], run: :internal)
    Roost.Operation.check!(op, value)
  end

  test "results use the argument types and are checked without casting" do
    uuid = Ecto.UUID.generate()

    for {type, good, cast_only} <- [
          {:date, ~D[2026-12-18], "2026-12-18"},
          {:utc_datetime, DateTime.utc_now(), "2026-12-18T10:00:00Z"},
          {:float, 1.5, "1.5"},
          {:decimal, Decimal.new("1.50"), "1.50"},
          {:uuid, uuid, String.upcase(uuid)},
          {{:array, :date}, [~D[2026-12-18]], ["2026-12-18"]}
        ] do
      assert check(type, good) == nil
      assert_raise ArgumentError, ~r/typed: result does not match/, fn -> check(type, cast_only) end
    end

    assert_raise ArgumentError, ~r/result does not match/, fn -> check(:float, 1) end
    assert_raise ArgumentError, ~r/result does not match/, fn -> check(:uuid, Ecto.UUID.bingenerate()) end
    assert_raise ArgumentError, ~r/result does not match/, fn -> check(:utc_datetime, ~N[2026-12-18 10:00:00]) end
  end

  test "a visibility marker names a row by its exact key" do
    alias Roost.Test.Agg.Pair
    alias Roost.Test.Desk.Case
    hidden = fn id -> %Roost.NotVisible{id: id} end

    assert check(Case, hidden.(1)) == nil
    assert check(Pair, hidden.(%{n: 1, cost: 2})) == nil

    for id <- [nil, "1", 9_223_372_036_854_775_808] do
      assert_raise ArgumentError, ~r/result does not match/, fn -> check({:array, Case}, [hidden.(id)]) end
    end

    for id <- [1, %{}, %{n: 1}, %{n: 1, cost: "2"}, %{n: 1, cost: 2, extra: 3}] do
      assert_raise ArgumentError, ~r/result does not match/, fn -> check(Pair, hidden.(id)) end
    end
  end

  test "a result that does not match says where, and not what it was" do
    type = {:map, [rows: {:array, {:map, [id: :integer, at: [type: :date, null: true]]}}]}

    for {result, message} <- [
          {%{rows: [%{id: 1}, %{id: "secret"}]}, "rows.1.id is not :integer but a string"},
          {%{rows: [%{id: 1, at: "secret"}]}, "rows.0.at is not :date but a string"},
          {%{rows: [%{at: nil}]}, "rows.0.id is missing"},
          {%{rows: [], more: "secret"}, ":more is not declared"},
          {nil, "it is not {:map"}
        ] do
      error = assert_raise ArgumentError, fn -> check(type, result) end
      assert error.message =~ "typed: result does not match its returns: " <> message
      refute error.message =~ "secret"
    end
  end

  test "a keyword map, a map of one type, a struct and an Ecto type module check different shapes" do
    fields = {:map, [day: :date, count: :integer]}
    assert check(fields, %{day: ~D[2026-12-18], count: 1}) == nil
    assert_raise ArgumentError, ~r/does not match/, fn -> check(fields, %{a: 1, b: 2}) end
    assert check({:map, :integer}, %{a: 1, b: 2}) == nil
    assert_raise ArgumentError, ~r/does not match/, fn -> check({:map, :integer}, %{day: ~D[2026-12-18], count: 1}) end
    assert check(Roost.Test.Desk.Case, %Roost.Test.Desk.Case{}) == nil
    assert_raise ArgumentError, ~r/does not match/, fn -> check(Roost.Test.Desk.Case, %{}) end
    assert check(Ecto.UUID, Ecto.UUID.generate()) == nil
    assert_raise ArgumentError, ~r/does not match/, fn -> check(Ecto.UUID, "not a uuid") end
  end

  test "a checked operation cannot share a name with an unchecked function" do
    assert_raise ArgumentError, ~r/conflicts with an existing function/, fn ->
      Code.compile_string("""
      defmodule Roost.DeclarationTest.Conflict do
        use Roost.Domain, repo: Roost.Test.SqliteRepo
        def stats(_, _), do: :unchecked
        defoperation stats(_scope, _args), allow: true, returns: :integer do
          {:ok, 1}
        end
      end
      """)
    end
  end

  test "no named operation can be shadowed by a local clause of either arity" do
    for {form, arities} <- [
          {"read :act, Case", 1..2},
          {"read :act, Case, by: :id", 2..3},
          {"read :act, Case, args: [v: :integer], where: version == arg.v", 2..3},
          {"read :act, Case, by: :id, args: [v: :integer], where: version == arg.v", 3..4},
          {"create :act, Case, accept: [:subject]", 1..2},
          {"update :act, Case, accept: [:subject]", 2..3},
          {"transition :act, Case, :status, from: :open, to: :closed", 2..3},
          {"delete :act, Case", 2..3}
        ],
        arity <- arities do
      args = Enum.join(List.duplicate("_", arity), ", ")

      result =
        Roost.Test.CompileError.domain("""
        alias Roost.Test.Desk.Case
        #{form}
        def act(#{args}), do: :unchecked
        """)

      assert result =~ "conflicts with an existing function act/#{arity}"
    end
  end

  test "a declaration cannot claim a generated helper" do
    for name <- [:changeset, :transact, :__roost__] do
      assert Roost.Test.CompileError.domain("read #{inspect(name)}, Roost.Test.Desk.Case") =~
               "conflicts with an existing function"
    end
  end

  test "rejects a gate given twice and repeated result fields" do
    for {allow, result, expected} <- [
          {"true, allow: true", ":integer", ~r/\[:allow\] are given twice/},
          {"true", "{:map, [a: :integer, a: :integer]}", ~r/result: \[:a\] are given twice/}
        ] do
      assert_raise ArgumentError, expected, fn ->
        Code.compile_string("""
        defmodule Roost.DeclarationTest.Malformed do
          use Roost.Domain, repo: Roost.Test.SqliteRepo
          defoperation stats(_scope, _args), allow: #{allow}, returns: #{result} do
            {:ok, 1}
          end
        end
        """)
      end
    end
  end

  test "an atom or other truthy literal cannot accidentally authorize a row" do
    for {inside, outside} <- [
          {"", "permit :read, :admin"},
          {"", "permit :read, actor.operator? and :admin"},
          {"", "permit :read, actor.operator? or :admin"},
          {"", "permit :read, if(scope.flag?, do: true, else: :admin)"},
          {"predicate :mine?, :admin", ""},
          {"", ~s(hide :secret, unless: "admin")}
        ] do
      assert Roost.Test.CompileError.message("""
               use Roost.Schema
               schema "nodes" do
                 field :secret, :string
                 #{inside}
               end
               #{outside}
             """) =~ ~r/boolean condition|cannot combine/
    end
  end

  test "a predicate cycle through a relationship is rejected" do
    source = """
    defmodule Roost.DeclarationTest.Cycle do
      use Roost.Schema
      schema "nodes" do
        belongs_to :parent, __MODULE__
        predicate :open?, parent.open?
      end
    end
    """

    {pid, ref} = spawn_monitor(fn -> Code.compile_string(source) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, {%ArgumentError{message: message}, _}}, 5_000
    assert message =~ "cyclic reference"
  end
end
