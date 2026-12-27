# contains and lower. What the property tests cannot: other letters than A to Z, LIKE's wildcards, and
# where the two may stand.
defmodule Roost.TextTest.Note do
  use Roost.Schema

  schema "notes" do
    field(:n, :integer)
    field(:s, :string)
  end

  permit :all, true
end

defmodule Roost.TextTest do
  use ExUnit.Case, async: true
  import Roost.Expr, only: [expr: 1]
  alias Roost.Test.CompileError

  defp domain(body), do: CompileError.domain("alias Roost.TextTest.Note\n" <> body)

  test "they print as the source that builds them" do
    e = expr(not contains(lower(name), "a" <> lower(arg.text)))
    assert Roost.Expr.format(e) == ~s|not contains(lower(name), "a" <> lower(arg.text))|
  end

  test "a derived field with arguments may still be called lower" do
    assert expr(lower(than: 3)) == {:call, :lower, [than: 3]}
  end

  for {label, body, message} <- [
        {"a number", "read :x, Note, where: contains(n, \"1\")", "cannot search :integer with binary"},
        {"lower of a number", "read :x, Note, where: lower(n) == \"a\"", "lower takes text, got :integer"},
        {"a missing literal", "read :x, Note, where: contains(s, nil)", "compares with nil"},
        {"lower in a create", "create :x, Note, accept: [], args: [a: :string], set: [s: lower(arg.a)]",
         "lower() is the database's"},
        {"lower in a gate", "defoperation x(_s, _a), allow: lower(actor.name) == \"a\" do\n{:ok, 1}\nend",
         "a gate reads only facts"}
      ] do
    test "refused: " <> label do
      assert domain(unquote(body)) =~ unquote(message)
    end
  end

  test "an update may set lower(...) of its own column" do
    assert domain("update :x, Note, set: [s: lower(s)]") == "compiled"
  end
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.TextTest, name) do
    use ExUnit.Case, async: false
    import Roost.Expr, only: [expr: 1]
    alias Roost.Test.Desk.Case

    @moduletag tags
    @repo repo

    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    defp named(c, subject, e) do
      {:ok, _} = Roost.update(@repo, c.admin, Case, :retitle_case, c.c1.id, set: [subject: subject])
      Roost.all(@repo, c.admin, Case, where: [expr(id == ^c.c1.id), e], only: :any?)
    end

    test "a text is searched letter for letter", c do
      for {subject, part, holds?} <- [
            {"100% sure", "0%", true},
            {"100 sure", "0%", false},
            {"a_b", "_", true},
            {"acb", "a_b", false},
            {"a\\b", "\\", true},
            {"Printer", "print", false},
            {"Élan vital", "Élan", true},
            {"Élan vital", "élan", false},
            {"🙂 fine", "🙂", true},
            {"aaa", "aa", true},
            {"it's", "'", true},
            {"abc", "", true},
            {"abc", "abcd", false}
          ] do
        assert {subject, part, named(c, subject, expr(contains(subject, ^part)))} == {subject, part, holds?}
        assert {subject, part, named(c, subject, expr(not contains(subject, ^part)))} == {subject, part, not holds?}
        # The part as a value of the row.
        assert {subject, part, named(c, part, expr(contains(^subject, subject)))} == {subject, part, holds?}
      end
    end

    test "lower on both sides ignores the case of A to Z, and never hides an exact match", c do
      search = &expr(contains(lower(subject), lower(^&1)))
      assert named(c, "Printer on FIRE", search.("PRINTER"))
      assert named(c, "Printer on FIRE", search.("on fire"))
      assert named(c, "Élan vital", search.("Élan"))
      assert named(c, "Élan vital", search.("Élan VITAL"))
      refute named(c, "Printer", search.("prunter"))
    end

    # SQLite knows none, PostgreSQL those of its locale. The one difference the documentation tells of.
    test "other letters are the database's affair", c do
      knows? = @repo.query!("SELECT lower('É')").rows == [["é"]]
      assert named(c, "Élan", expr(contains(lower(subject), lower("élan")))) == knows?
    end

    test "a write is guarded by contains", c do
      write = &Roost.update(@repo, c.admin, Case, :retitle_case, c.c1.id, where: &1, set: [subject: "new"])
      assert {:error, :not_found} = write.(expr(contains(subject, "zzz")))
      # Text of a related row, which an UPDATE reads in an EXISTS.
      assert {:error, :not_found} = write.(expr(contains(agent.name, "zzz")))
      assert {:ok, %Case{subject: "new"}} = write.(expr(contains(lower(agent.name), lower(agent.name))))
    end
  end
end
