# parent(...) in the condition of exists or of an aggregate: the row whose related rows they are. What it means
# is compared with the model in test/property_test.exs; here is what it is for, and what is refused.
defmodule Roost.ParentTest.Member do
  use Roost.Schema

  schema "desk_cases" do
    field(:thread_id, :id, source: :version)
    field(:person, :integer, source: :agent_id)
    field(:last_seq, :integer, source: :tenant_id)
    timestamps()

    predicate :me?, person == actor.id
  end

  permit :read, me?
end

defmodule Roost.ParentTest.Message do
  use Roost.Schema

  schema "agg_items" do
    field(:thread_id, :id, source: :bin_id)
    field(:seq, :integer, source: :n)
    field(:draft, :boolean, source: :public)
    field(:score, :integer, source: :cost)
    has_many(:members, Roost.ParentTest.Member, foreign_key: :thread_id, references: :thread_id)

    # A participant sees what was said until it left, and all of it while it is there.
    predicate :heard?, exists(members, me? and (is_nil(last_seq) or parent(seq) <= last_seq))
    derive :missed_by, :integer, count(members, last_seq < parent(seq))
    derive :rivals, :integer, count(members, last_seq == parent(score))
  end

  permit :read, heard?
  permit :mark, heard? and not draft
  hide :score, unless: actor.id == 2
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.ParentTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.ParentTest.Message

    read :messages, Message, order_by: [:seq]
    update :mark, Message, set: [draft: true], target: :any, errors: :detailed
  end

  defmodule Module.concat(Roost.ParentTest, name) do
    use ExUnit.Case, async: false
    import Roost.Expr, only: [expr: 1]
    alias Roost.ParentTest.{Member, Message}

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.ParentTest.Domain, name)

    setup do
      Roost.Test.DeskSeed.seed(@repo)
      for s <- [Member, Message], do: @repo.delete_all(s, trusted: true)
      # Ann is in the thread. Bob left after the second message. Eve is in another one.
      for {who, thread, last} <- [{1, 7, nil}, {2, 7, 2}, {3, 8, nil}],
          do: @repo.insert!(%Member{person: who, thread_id: thread, last_seq: last})

      for n <- 1..4, do: @repo.insert!(%Message{thread_id: 7, seq: n, score: 2, draft: false})
      :ok
    end

    defp as(id), do: %{actor: %{id: id}, tenant: nil}
    defp seen(id, opts \\ []), do: as(id) |> @domain.messages(opts) |> Enum.map(& &1.seq)

    test "a rule compares the related row with the row itself" do
      assert seen(1) == [1, 2, 3, 4]
      assert seen(2) == [1, 2]
      assert seen(3) == []
      assert Enum.map(@domain.messages(as(2), page: [limit: 1]).entries, & &1.seq) == [1]
      assert @repo.aggregate(Roost.query(as(2), Message), :count) == 2
    end

    test "and guards a write, of one row or many" do
      [one, _, three, _] = @domain.messages(as(1))
      assert {:ok, %Message{draft: true}} = @domain.mark(as(2), one.id)
      assert {:error, :not_found} = @domain.mark(as(2), three.id)
      refute @domain.can?(as(2), :mark, three.id)
      assert {:ok, 1} = @domain.mark(as(2), where: expr(seq > 0))
      assert {:ok, 2} = @domain.mark(as(1), where: expr(seq > 0))
    end

    test "an aggregate counts for each row, one row or all of them" do
      # Bob, the one who left, missed the last two. Ann sees only her own membership, and she missed none.
      trusted = Enum.map(@repo.all(Message, trusted: true), & &1.id)
      assert Enum.map(@domain.messages(as(1), load: [:missed_by]), & &1.missed_by) == [0, 0, 0, 0]
      assert Enum.map(@domain.messages(as(2), load: [:missed_by]), & &1.missed_by) == [0, 0]
      assert length(trusted) == 4
      assert seen(1, where: expr(count(members, is_nil(last_seq) or last_seq > parent(seq)) == 1)) == [1, 2, 3, 4]
    end

    test "a column that is hidden from the caller is hidden in parent() too" do
      # Bob sees the score 2, which is where he left. For Ann it is nil and equals nothing.
      assert Enum.map(@domain.messages(as(2), load: [:rivals]), &{&1.score, &1.rivals}) == [{2, 1}, {2, 1}]
      assert seen(2, where: expr(exists(members, last_seq == parent(score)))) == [1, 2]
      assert seen(1, where: expr(exists(members, is_nil(parent(score))))) == [1, 2, 3, 4]
      assert seen(1, where: expr(exists(members, parent(score) >= 0))) == []
    end
  end
end

defmodule Roost.ParentTest.Refused do
  use ExUnit.Case, async: true
  import Roost.Expr, only: [expr: 1]
  alias Roost.Test.Model.{Item, Parent}

  defp check(schema, e, use \\ :read), do: Roost.Check.run(schema, e, use, "here")

  test "each reference points back to the row where the expression began" do
    rule =
      expr(
        exists(
          tickets,
          sum(notes.size, author.id == parent(agent.id) and parent(parent(active?))) > arg.limit
        )
      )

    assert Roost.Expr.references(rule) == [
             {:ref, [:tickets, :notes], :size},
             {:ref, [:tickets, :notes, :author], :id},
             {:ref, [:tickets, :agent], :id},
             {:ref, [], :active?},
             {:arg, [:limit]}
           ]
  end

  test "outside of exists and aggregates there is no parent()" do
    assert_raise ArgumentError, ~r/parent\(n\) is about the row that an exists or an aggregate belongs to/, fn ->
      check(Item, expr(parent(n) == 1))
    end

    # One step too many.
    assert_raise ArgumentError, ~r/is outside of one/, fn ->
      check(Parent, expr(exists(items, parent(parent(n)) == 1)))
    end

    # A gate has no row at all.
    assert_raise ArgumentError, ~r/a gate reads only facts/, fn -> check(nil, expr(parent(n) == 1), :gate) end
  end

  test "it is typed as the parent's column" do
    assert %{type: :boolean} = check(Parent, expr(exists(items, n == parent(score))))

    assert_raise ArgumentError, ~r/cannot compare :string with :integer/, fn ->
      check(Parent, expr(exists(items, s == parent(score))))
    end

    assert_raise ArgumentError, ~r/has no field weightless/, fn ->
      check(Parent, expr(exists(items, n == parent(weightless))))
    end
  end

  test "a derived field has no parent of its own" do
    source = """
    defmodule Roost.ParentTest.Bad do
      use Roost.Schema
      schema "model_items" do
        field :n, :integer
        predicate :later?, n > parent(score)
      end
    end
    """

    {pid, ref} = spawn_monitor(fn -> Code.compile_string(source) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, {%ArgumentError{message: message}, _}}, 5_000
    assert message =~ "outside of one"
  end

  test "a relationship and a derived field may be called parent" do
    assert expr(parent.title == "a") == {:op, :==, [{:ref, [:parent], :title}, {:lit, "a"}]}
    assert expr(parent(min: 1)) == {:call, :parent, [min: 1]}

    assert expr(exists(items, parent.score > parent(score))) ==
             {:exists, :items, {:op, :>, [{:ref, [:parent], :score}, {:parent, {:ref, [], :score}}]}}
  end
end
