# A create with conflict:, beyond what test/property_test.exs generates: keys, tenants, two callers at
# once, and what is refused when the domain compiles.
defmodule Roost.ConflictTest.Schemas do
  defmodule Setting do
    use Roost.Schema, tenant: :org_id, id: :uuid

    schema "conflict_settings" do
      field(:org_id, :integer)
      field(:user_id, :integer, required: true)
      field(:name, :string, required: true, source: :label)
      field(:value, :string)
      field(:seen, :integer, default: 0)
      field(:born, :string, writable: :insert)
      has_many(:copies, __MODULE__, foreign_key: :id)
      timestamps()
    end

    unique [:user_id, :name]
    unique :value, where: "value IS NOT NULL", name: "conflict_settings_partial"

    permit :read, true
    permit :all, user_id == actor.id
    forbid [:save, :keep], value == "locked"
  end

  # Its key is its own, so another tenant's row can have it.
  defmodule Day do
    use Roost.Schema, tenant: :org_id
    @primary_key {:day, :date, autogenerate: false}

    schema "conflict_days" do
      field(:org_id, :integer)
      field(:note, :string)
    end

    permit :all, true
  end

  # A key of two columns, and rules that the scope alone decides, unless a caller is neither.
  defmodule Count do
    use Roost.Schema
    @primary_key false

    schema "conflict_counts" do
      field(:owner_id, :integer, primary_key: true)
      field(:day, :date, primary_key: true)
      field(:n, :integer, default: 1)
      field(:note, :string)
      field(:draft, :string, virtual: true)
    end

    permit :all, scope.internal?
    permit [:read, :tally, :cap, :put], owner_id == actor.id
    forbid :read, scope.blind?
    hide :note, unless: scope.internal? and not scope.shy?
  end
end

for {repo, name} <- [{Roost.Test.SqliteRepo, Sqlite}, {Roost.Test.PgRepo, Postgres}] do
  defmodule Module.concat(Roost.ConflictTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.ConflictTest.Schemas.{Count, Day, Setting}

    @key [:owner_id, :day]
    create :put, Count, changeset: &__MODULE__.draft/2
    create :tally, Count, accept: @key ++ [:n, :note], conflict: @key, replace: [n: n + new.n]
    create :claim, Count, accept: @key ++ [:n, :note], conflict: @key, ability: :put, returns: :outcome
    create :first, Count, accept: @key ++ [:n], conflict: @key
    create :most, Count, accept: @key ++ [:n], conflict: @key, replace: [:n], where: n < new.n, returns: :outcome

    create :cap, Count,
      accept: @key ++ [:n],
      args: [cap: [type: :integer, required: true]],
      conflict: @key,
      replace: [n: n + new.n],
      ensure: n <= arg.cap

    def draft(data, params), do: Ecto.Changeset.cast(data, params, @key ++ [:n, :note, :draft])

    create :save, Setting, accept: [:user_id, :name, :value, :seen], conflict: [:user_id, :name], replace: [:value]

    create :latest, Setting,
      accept: [:user_id, :name, :value, :seen],
      conflict: [:user_id, :name],
      replace: [:value, :seen],
      where: exists(copies, seen < parent(new.seen))

    create :signup, Setting,
      accept: [:user_id, :name, :value],
      conflict: [:user_id, :name],
      ability: :keep,
      returns: :outcome

    create :keep, Setting, accept: [:user_id, :name, :value], conflict: [:user_id, :name]
    create :open_day, Day, accept: [:day, :note], conflict: [:day]
    create :note_day, Day, accept: [:day, :note], conflict: [:day], replace: [:note]

    create :late, Setting,
      changeset: &__MODULE__.lower/2,
      conflict: [:user_id, :name],
      ability: :save

    def lower(data, params) do
      data
      |> Ecto.Changeset.cast(params, [:user_id, :name])
      |> Ecto.Changeset.prepare_changes(&Ecto.Changeset.update_change(&1, :name, fn n -> String.downcase(n) end))
    end
  end
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.ConflictTest, name) do
    use ExUnit.Case, async: false
    alias Roost.ConflictTest.Schemas.{Count, Day, Setting}
    alias Roost.Test.QueryCount
    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.ConflictTest.Domain, name)
    @ann %{tenant: 1, actor: %{id: 1}}
    @bob %{tenant: 1, actor: %{id: 2}}
    @day ~D[2026-12-23]
    # Decided without a row, or not.
    @app %{tenant: nil, actor: %{id: 1}, internal?: true, blind?: false, shy?: false}
    @user %{@app | internal?: false}

    setup do
      for s <- [Setting, Day, Count], do: @repo.delete_all(s, trusted: true)
      :ok
    end

    defp rows(schema), do: @repo.all(schema, trusted: true)

    test "parent restores the incoming row in a conflict guard" do
      fields = %{user_id: 1, name: "theme", value: "dark", seen: 2}
      assert {:ok, original} = @domain.latest(@ann, fields)
      assert {:ok, ^original} = @domain.latest(@ann, %{fields | value: "pale", seen: 1})
      assert {:ok, %{value: "light", seen: 3}} = @domain.latest(@ann, %{fields | value: "light", seen: 3})
    end

    test "the row is written once and only the fields of replace: change" do
      {:ok, first} = @domain.save(@ann, %{user_id: 1, name: "theme", value: "dark", seen: 1})
      {:ok, second} = @domain.save(@ann, %{user_id: 1, name: "theme", value: "light", seen: 9})
      assert {second.id, second.value, second.seen} == {first.id, "light", 1}
      # Left out is what a new row would have: nothing.
      {:ok, third} = @domain.save(@ann, %{user_id: 1, name: "theme"})
      assert {third.id, third.value} == {first.id, nil}
      assert [_] = rows(Setting)
    end

    test "without replace: the row is kept, and answered as the caller reads it" do
      {:ok, first} = @domain.keep(@ann, %{user_id: 1, name: "theme", value: "dark"})
      assert {:ok, ^first} = @domain.keep(@ann, %{user_id: 1, name: "theme", value: "light"})
    end

    test "a caller can tell insertion from keeping, without another query or a less protected answer" do
      input = %{owner_id: 1, day: @day, note: "private"}
      {plain, {:ok, row}} = QueryCount.count(@repo, fn -> @domain.first(@app, input) end)
      {kept, {:ok, ^row}} = QueryCount.count(@repo, fn -> @domain.first(@app, input) end)
      @repo.delete_all(Count, trusted: true)
      assert {^plain, {:ok, {:written, new}}} = QueryCount.count(@repo, fn -> @domain.claim(@app, input) end)
      assert {^kept, {:ok, {:kept, ^new}}} = QueryCount.count(@repo, fn -> @domain.claim(@app, input) end)
      assert {:ok, {:kept, %{note: nil}}} = @domain.claim(@user, input)
      hidden = %{@user | blind?: true}
      assert {:ok, {:kept, %Roost.NotVisible{id: id}}} = @domain.claim(hidden, input)
      assert id == %{owner_id: 1, day: @day}
      assert {:ok, {:written, %Roost.NotVisible{}}} = @domain.claim(hidden, %{input | day: Date.add(@day, 1)})
    end

    test "an outcome never describes a row the caller cannot write" do
      params = %{user_id: 1, name: "invite", value: "first"}
      assert {:ok, {:written, row}} = @domain.signup(@ann, params)
      assert {:ok, {:kept, ^row}} = @domain.signup(@ann, %{params | value: "second"})
      assert {:error, :not_allowed} = @domain.signup(@bob, params)
      assert {:ok, {:written, another}} = @domain.signup(%{@ann | tenant: 2}, params)
      assert row.id != another.id
    end

    test "one query checks the row and what a caller can read on both insert and retry" do
      input = %{owner_id: 1, day: @day, note: "private"}
      claim = fn -> @domain.claim(@user, input) end

      # BEGIN, INSERT, one SELECT and COMMIT. The read masks the note and
      # leaves no internal permission check on the public row.
      assert {4, {:ok, {:written, row}}} = QueryCount.count(@repo, claim)
      assert row.note == nil
      assert %Roost.NotLoaded{field: :can} = row.can
      assert {4, {:ok, {:kept, ^row}}} = QueryCount.count(@repo, claim)
      assert [%Count{note: "private"}] = rows(Count)
    end

    test "a row is replaced or kept only by a caller who may write it as it is" do
      {:ok, _} = @domain.save(@ann, %{user_id: 1, name: "theme", value: "locked"}) |> refused()
      @repo.insert!(%Setting{org_id: 1, user_id: 1, name: "theme", value: "locked"}, trusted: true)
      before = rows(Setting)
      # The row the caller sends is allowed; the one that is there is not.
      assert {:error, :not_allowed} = @domain.save(@ann, %{user_id: 1, name: "theme", value: "mine"})
      assert {:error, :not_allowed} = @domain.keep(@ann, %{user_id: 1, name: "theme", value: "mine"})
      assert {:error, :not_allowed} = @domain.save(@bob, %{user_id: 1, name: "theme", value: "his"})
      assert rows(Setting) == before
    end

    defp refused({:error, :not_allowed}), do: {:ok, :refused}

    test "the same value under another tenant is another row, and its key is out of reach" do
      other = %{@ann | tenant: 2}
      {:ok, mine} = @domain.save(@ann, %{user_id: 1, name: "theme", value: "a"})
      {:ok, theirs} = @domain.save(other, %{user_id: 1, name: "theme", value: "b"})
      assert mine.id != theirs.id

      day = ~D[2026-12-22]
      {:ok, _} = @domain.note_day(@ann, %{day: day, note: "ours"})
      assert {:error, :not_allowed} = @domain.note_day(other, %{day: day, note: "theirs"})
      assert {:error, :not_allowed} = @domain.open_day(other, %{day: day})
      assert [%{org_id: 1, note: "ours"}] = rows(Day)
      assert {:ok, %{note: "ours"}} = @domain.open_day(@ann, %{day: day, note: "new"})
    end

    test "what a callback makes of the value just before the insert is what is looked up" do
      {:ok, first} = @domain.save(@ann, %{user_id: 1, name: "theme", value: "a"})
      assert {:ok, ^first} = @domain.late(@ann, %{user_id: 1, name: "THEME"})
    end

    test "another unique value is still an error on its field" do
      {:ok, _} = @domain.save(@ann, %{user_id: 1, name: "a", value: "same"})
      assert {:error, %{errors: [value: _]}} = @domain.save(@ann, %{user_id: 1, name: "b", value: "same"})
    end

    test "a key of several columns names the row, and an expression reads both rows" do
      for scope <- [@app, @user] do
        @repo.delete_all(Count, trusted: true)
        p = %{owner_id: 1, day: @day, n: 2}
        assert {:ok, %Count{n: 2}} = @domain.tally(scope, p)
        assert {:ok, %Count{n: 5}} = @domain.tally(scope, %{p | n: 3})
        assert {:ok, %Count{n: 1}} = @domain.tally(scope, %{p | day: Date.add(@day, 1), n: 1})
        assert [%{n: 5}, %{n: 1}] = Enum.sort_by(rows(Count), & &1.day, Date)
      end

      assert {:error, :not_allowed} = @domain.tally(%{@user | actor: %{id: 2}}, %{owner_id: 1, day: @day})
      # A marker names the row by its whole key.
      assert {:ok, %Roost.NotVisible{id: %{owner_id: 1, day: @day}}} =
               @domain.tally(%{@app | blind?: true}, %{owner_id: 1, day: @day})
    end

    test "a guarded replacement tells the writer from a caller who found a better value" do
      p = %{owner_id: 1, day: @day, n: 5}
      assert {:ok, {:written, %{n: 5}}} = @domain.most(@app, p)
      assert {:ok, {:kept, %{n: 5}}} = @domain.most(@app, %{p | n: 3})
      assert {:ok, {:written, %{n: 7}}} = @domain.most(@app, %{p | n: 7})
    end

    test "ensure: with an argument caps the first row and every later one" do
      p = %{owner_id: 1, day: @day, n: 3, cap: 5}
      assert {:error, :ensure_failed} = @domain.cap(@app, %{p | n: 6})
      assert rows(Count) == []
      assert {:ok, %{n: 3}} = @domain.cap(@app, p)
      assert {:error, :ensure_failed} = @domain.cap(@app, p)
      assert [%{n: 3}] = rows(Count)
      assert {:error, %{errors: [cap: _]}} = @domain.cap(@app, Map.delete(p, :cap))
    end

    # What the caller sees is the same whether the scope decides it or a query does.
    test "a write answers what a read would" do
      p = %{owner_id: 1, day: @day, n: 1, note: "x", draft: "not stored"}

      for {scope, note} <- [{@app, "x"}, {%{@app | shy?: true}, nil}, {@user, nil}] do
        @repo.delete_all(Count, trusted: true)
        {:ok, row} = @domain.put(scope, p)
        assert [^row] = Roost.all(@repo, scope, Count)
        assert {row.note, row.draft} == {note, nil}
      end
    end

    test "no statement is asked whose answer the scope already gives" do
      count = fn fun ->
        {all, _} = QueryCount.count(@repo, fn -> {:ok, _} = fun.() end)
        all
      end

      p = %{owner_id: 1, day: @day, n: 1}
      # One statement, and no transaction around it.
      assert count.(fn -> @domain.tally(@app, p) end) == 1
      assert count.(fn -> @domain.tally(@app, p) end) == 1
      assert count.(fn -> @domain.tally(%{@app | blind?: true}, p) end) == 1
      # Nor one that could only be undone.
      nobody = %{@user | actor: %{id: nil}}
      assert {0, {:error, :not_allowed}} = QueryCount.count(@repo, fn -> @domain.tally(nobody, p) end)
      # Begin, the insert, the row that is there, commit.
      assert count.(fn -> @domain.first(@app, p) end) == 4
      # The write and read rules look at the row in one SELECT.
      assert count.(fn -> @domain.tally(@user, p) end) == 4
    end

    test "a refused write without a transaction answers as in one" do
      p = %{user_id: 1, name: "a", value: "v"}
      {:ok, _} = @domain.save(@ann, p)
      assert {:error, %Ecto.Changeset{}} = @domain.save(@ann, %{p | name: "b"})

      assert {:error, :undone} =
               @repo.transaction(fn -> @domain.tally(@app, %{owner_id: 9, day: @day}) && @repo.rollback(:undone) end)

      assert rows(Count) == []
    end

    if name == Postgres do
      test "callers at once are all counted, and never past a cap" do
        p = %{owner_id: 1, day: @day, n: 1, cap: 5}

        at_once = fn op ->
          1..12
          |> Task.async_stream(fn _ -> apply(@domain, op, [@app, p]) end, max_concurrency: 12)
          |> Enum.map(&elem(&1, 1))
        end

        assert Enum.all?(at_once.(:tally), &match?({:ok, _}, &1))
        assert [%{n: 12}] = rows(Count)
        @repo.delete_all(Count, trusted: true)
        assert Enum.count(at_once.(:cap), &match?({:ok, _}, &1)) == 5
        assert [%{n: 5}] = rows(Count)
      end

      test "a nil meets a nil where the index is NULLS NOT DISTINCT" do
        {:ok, a} = @domain.late(@ann, %{user_id: 1})
        {:ok, b} = @domain.late(@ann, %{user_id: 1})
        assert a.id != b.id

        index = "conflict_settings_org_id_user_id_label_index"
        columns = "on conflict_settings (org_id, user_id, label)"
        @repo.delete_all(Setting, trusted: true)
        @repo.query!("drop index #{index}")
        @repo.query!("create unique index #{index} #{columns} nulls not distinct")

        on_exit(fn ->
          @repo.delete_all(Setting, trusted: true)
          @repo.query!("drop index #{index}")
          @repo.query!("create unique index #{index} #{columns}")
        end)

        {:ok, a} = @domain.late(@ann, %{user_id: 1})
        assert {:ok, ^a} = @domain.late(@ann, %{user_id: 1})
      end

      test "exactly one concurrent caller inserted the row" do
        answers =
          1..12
          |> Task.async_stream(fn _ -> @domain.signup(@ann, %{user_id: 1, name: "join"}) end, max_concurrency: 12)
          |> Enum.map(fn {:ok, {:ok, result}} -> result end)

        assert [winner] = for({:written, row} <- answers, do: row)
        assert List.duplicate(winner, 11) == for({:kept, row} <- answers, do: row)
      end

      test "exactly one concurrent caller takes over the row" do
        input = %{owner_id: 1, day: @day, n: 5}
        assert {:ok, {:written, _}} = @domain.most(@app, input)

        answers =
          1..12
          |> Task.async_stream(fn _ -> @domain.most(@app, %{input | n: 7}) end, max_concurrency: 12)
          |> Enum.map(fn {:ok, {:ok, result}} -> result end)

        assert [%{n: 7} = winner] = for({:written, row} <- answers, do: row)
        assert List.duplicate(winner, 11) == for({:kept, row} <- answers, do: row)
      end

      test "callers at once make one row, and each gets it" do
        for op <- [:keep, :save], round <- 1..5 do
          params = %{user_id: 1, name: "#{op}#{round}", value: nil}

          ids =
            1..8
            |> Task.async_stream(fn _ -> apply(@domain, op, [@ann, params]) end, max_concurrency: 8)
            |> Enum.map(fn {:ok, {:ok, row}} -> row.id end)

          assert [_] = Enum.uniq(ids)
        end
      end
    end
  end
end

defmodule Roost.ConflictTest do
  use ExUnit.Case, async: true
  alias Roost.Test.CompileError

  defp compile(opts),
    do: CompileError.domain("alias Roost.ConflictTest.Schemas.Setting\ncreate :x, Setting, " <> opts)

  for {label, opts, message} <- [
        {"fields that are not unique", "accept: [:value, :name], conflict: [:name]", "nor a unique of"},
        {"a unique value of some rows only", "accept: [:value], conflict: [:value]", "nor a unique of"},
        {"where: without replace:", "accept: [:user_id, :name], conflict: [:user_id, :name], where: name == \"a\"",
         "it needs replace:"},
        {"a field replaced twice",
         "accept: [:user_id, :name, :value], conflict: [:user_id, :name], replace: [:value, value: \"x\"]",
         "written twice"},
        {"new. of a field that is not accepted",
         "accept: [:user_id, :name], conflict: [:user_id, :name], replace: [seen: seen + new.seen]", "not in accept:"},
        {"new. read through parent in a conflict guard",
         "accept: [:user_id, :name, :value], conflict: [:user_id, :name], replace: [:value], " <>
           "where: exists(copies, seen < parent(new.seen))", "not in accept:"},
        {"new. in ensure:", "accept: [:name], ensure: new.name == \"a\"", "only its replace: and where: read it"},
        {"a value of another type", "accept: [:user_id, :name], conflict: [:user_id, :name], replace: [seen: new.name]",
         "expected :integer"},
        {"an argument nobody reads", "accept: [:name], args: [k: :integer]", "nothing reads the arguments"},
        {"outcome without a conflict", "accept: [:name], returns: :outcome", "needs conflict:"},
        {"outcome with unconditional replacement",
         "accept: [:user_id, :name, :value], conflict: [:user_id, :name], replace: [:value], returns: :outcome",
         "where:"},
        {"other create result", "accept: [:name], returns: :integer", "returns:"},
        {"no field", "accept: [:name], conflict: []", "names the fields"},
        {"replace: alone", "accept: [:value], replace: [:value]", "replace: needs conflict:"},
        {"replace: of nothing", "accept: [:user_id, :name], conflict: [:user_id, :name], replace: []",
         "replaces nothing"},
        {"replace: of the same field", "accept: [:user_id, :name], conflict: [:user_id, :name], replace: [:name]",
         "are the same in both rows"},
        {"a field that is not accepted", "accept: [:name, :value], conflict: [:user_id, :name]", "not in accept:"},
        {"a field an update may not write",
         "accept: [:user_id, :name, :born], conflict: [:user_id, :name], replace: [:born]", "not writable in an update"}
      ] do
    test "refused: " <> label do
      assert compile(unquote(opts)) =~ unquote(message)
    end
  end
end
