# The one table of options, in Roost.Options: what each declaration takes, and what it refuses because
# it would do nothing or fail on every call.
defmodule Roost.OptionsTest.Note do
  use Roost.Schema, tenant: :org_id

  defmodule Address do
    use Ecto.Schema

    embedded_schema do
      field(:street, :string)
    end
  end

  schema "notes" do
    field(:org_id, :integer)
    field(:n, :integer)
    field(:t, :integer)
    field(:s, :string)
    field(:born, :string, writable: :insert)
    field(:kept, :string, writable: :never)
    embeds_one(:address, Address)
  end

  unique :n

  permit :all, true
end

defmodule Roost.OptionsTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO
  alias Roost.Options
  alias Roost.Test.CompileError

  test "a named write needs one primary key, a list read doesn't" do
    assert CompileError.domain("delete :drop, nil") =~ "not a Roost schema"
    assert CompileError.domain("read :rows, nil") =~ "not a Roost schema"

    for schema <- [Roost.Test.Agg.Keyless, Roost.Test.Agg.Pair] do
      assert CompileError.domain("read :rows, #{inspect(schema)}") == "compiled"
      assert CompileError.domain("delete :drop, #{inspect(schema)}") =~ "one primary key"
    end
  end

  test "kernel writes check explicit errors: before opening a transaction or using a target" do
    for {target, mode, message} <- [
          {1, :bogus, ~r/errors: must be/},
          {1, nil, ~r/errors: must be/},
          {[1], :opaque, ~r/errors:.*one row/},
          {[where: true], :readable, ~r/errors:.*one row/},
          {%Roost.Query{schema: Note}, :detailed, ~r/errors:.*one row/}
        ],
        action <- [:update, :delete] do
      opts = [errors: mode]
      assert_raise ArgumentError, message, fn -> apply(Roost, action, [nil, %{}, Note, :drop, target, opts]) end
      assert_raise ArgumentError, message, fn -> apply(Roost, action, [%Roost.Target{target: target}, opts]) end
    end
  end

  def one(cs), do: cs
  def two(data, _params), do: Ecto.Changeset.change(data)

  # A declaration of each form that has only what it needs.
  @forms [
    list: "read :x, Note",
    one: "read :x, Note, by: :id",
    create: "create :x, Note, accept: [:n, :t]",
    update: "update :x, Note, accept: [:n]",
    transition: "transition :x, Note, :s, from: \"a\", to: \"b\"",
    soft_delete: "delete :x, Note, set: [s: \"gone\"]",
    delete: "delete :x, Note",
    custom: "defoperation x(_scope, _args), allow: true",
    custom_write: "defoperation x(_scope, _target, _args), on: Note, allow: true"
  ]

  # Each option as a declaration may write it. What it needs beside it comes along.
  @values [
    by: "by: :id",
    from: "from: \"c\"",
    to: "to: \"d\"",
    on: "on: Note",
    kind: "kind: :delete",
    allow: "allow: true",
    accept: "accept: [:n]",
    changeset: "changeset: &Roost.OptionsTest.two/2",
    validate: "validate: &Roost.OptionsTest.one/1, args: [k: :integer]",
    args: "args: [k: :integer], where: n == arg.k",
    where: "where: n > 1",
    set: "set: [t: 2]",
    ensure: "ensure: n > 1",
    conflict: "conflict: [:n]",
    replace: "replace: [:t], conflict: [:n]",
    target: "target: :any",
    errors: "errors: :detailed",
    ability: "ability: :edit",
    load: "load: [can: []]",
    order_by: "order_by: [desc: :n]",
    limit: "limit: 3",
    returns: "returns: :integer",
    transaction: "transaction: false",
    description: "description: \"What it does.\""
  ]

  defp body(form, declaration),
    do: declaration <> if(form in [:custom, :custom_write], do: " do\n{:ok, 1}\nend", else: "")

  # In a create a condition is about the row that is there, and ensure: about the new one.
  defp fit(:create, :returns, _), do: "returns: :outcome, conflict: [:n]"
  defp fit(:create, :where, text), do: text <> ", replace: [:t], conflict: [:n]"
  defp fit(:create, :set, _text), do: "set: [s: \"new\"]"
  defp fit(:create, :args, text), do: String.replace(text, "where:", "ensure:")
  defp fit(form, :load, text) when form in [:custom, :custom_write], do: text <> ", returns: Note"
  defp fit(_form, _option, text), do: text

  defp compile(form, declaration), do: CompileError.domain("alias Roost.OptionsTest.Note\n" <> body(form, declaration))

  test "the table names every option" do
    all = for {form, _} <- @forms, option <- Options.of(form), uniq: true, do: option
    assert Enum.sort(all) == Enum.sort(Keyword.keys(@values))
  end

  for {form, declaration} <- @forms do
    test "#{form} takes what the table says and refuses the rest" do
      check_options(unquote(form), unquote(declaration))
    end
  end

  defp check_options(form, declaration) do
    assert compile(form, declaration) == "compiled"

    for {option, text} <- @values, not (declaration =~ ~r/\b#{Regex.escape("#{option}")}: /) do
      # The neighbour an option needs may itself be one the form lacks, so leave it out there.
      alone? = {option, form} in [validate: :create, validate: :update, args: :custom]
      text = if alone?, do: hd(String.split(text, ", ")), else: text

      answer = compile(form, declaration <> ", " <> fit(form, option, text))
      both = option == :changeset and form in [:create, :update]
      turns = {form, option} in [list: :by, delete: :set]

      cond do
        both -> assert answer =~ "accept: would be ignored"
        turns or option in Options.of(form) -> assert {option, answer} == {option, "compiled"}
        true -> assert {option, answer =~ "x: "} == {option, true}
      end
    end
  end

  for {label, declaration, message} <- [
        {"an option twice", "update :x, Note, where: n > 1, where: n > 2, set: [n: 1]", "[:where] are given twice"},
        {"an unknown option", "update :x, Note, wher: n > 1, set: [n: 1]", "unknown options [:wher]"},
        {"an update of nothing", "update :x, Note, where: n > 1", "it would write nothing"},
        {"an update of an empty list", "update :x, Note, set: [], accept: []", "it would write nothing"},
        {"a create without input", "create :x, Note, ability: :edit", "its input would be ignored"},
        {"transaction: true", "defoperation x(_scope, _args), allow: true, transaction: true do\n{:ok, 1}\nend",
         "can only be false"},
        {"errors: for many rows", "delete :x, Note, target: :many, errors: :opaque", "target: :many never names one"},
        {"validate: of nothing", "update :x, Note, set: [n: 1], validate: &Roost.OptionsTest.one/1",
         "validate: has nothing to look at"},
        {"validate: of the wrong arity", "update :x, Note, accept: [:n], validate: &Roost.OptionsTest.two/2",
         "validate: takes a function of arity 1"},
        {"changeset: of the wrong arity", "create :x, Note, changeset: &Roost.OptionsTest.one/1",
         "changeset: takes a function of arity 2"},
        {"a create that sets what it accepts", "create :x, Note, accept: [:n], set: [n: 1]",
         "[:n] would be written twice"},
        {"a create that only sets", "create :x, Note, set: [n: 1]", "accept: [] takes none"},
        {"a set: that reads a new row", "create :x, Note, accept: [:t], set: [n: t + 1]", "a create has no row yet"},
        {"a set: that reads what a create would add",
         "create :x, Note, accept: [:n], set: [t: new.n], conflict: [:n], replace: [:t]",
         "only its replace: and where:"},
        {"a read with no use for an argument", "read :x, Note, args: [k: :integer]", "nothing reads"},
        {"a create validates fields only",
         "create :x, Note, accept: [], args: [k: :integer], validate: &Roost.OptionsTest.one/1", "nothing reads"},
        {"an argument nobody reads", "update :x, Note, args: [k: :integer, j: :integer], set: [n: arg.k]",
         "nothing reads the arguments [:j]"},
        {"an argument that validate: does not get",
         "update :x, Note, args: [k: :integer], accept: [:n], validate: &Roost.OptionsTest.one/1",
         "nothing reads the arguments [:k]"},
        {"an argument declared twice", "update :x, Note, args: [k: :integer, k: :string], set: [n: arg.k]",
         "each name once"},
        {"a field accepted twice", "update :x, Note, accept: [:n, :n]", "[:n] would be written twice"},
        {"accept: of one name", "update :x, Note, accept: :n", "accept: takes a list of fields"},
        {"accept: of strings", "update :x, Note, accept: [\"n\"]", "accept: takes a list of fields"},
        {"set: of names", "update :x, Note, set: [:n]", "set: takes a list of field: value"},
        {"a key of two fields", "read :x, Note, by: [:id, :n]", "by: takes a name"},
        {"a key that is an embed", "read :x, Note, by: :address", "is an embed"},
        {"a sort by a number", "read :x, Note, order_by: 5", "order_by: takes field names"},
        {"an order of one row", "read :x, Note, by: :id, order_by: [asc: :n]", "no order and no limit"},
        {"a transition from nowhere", "transition :x, Note, :s, from: [], to: \"a\"", "from: takes a state"},
        {"a transition without an end", "transition :x, Note, :s, from: \"a\"", "needs to:"},
        {"a target with no such value", "update :x, Note, set: [n: 1], target: :all", "must be :one, :many or :any"}
      ] do
    test "refused: " <> label do
      assert compile(:update, unquote(declaration)) =~ unquote(message)
    end
  end

  describe "a field that cannot be written so" do
    for {label, declaration, message} <- [
          {"the tenant is accepted", "create :x, Note, accept: [:org_id]", "is the tenant field"},
          {"the tenant is set", "update :x, Note, set: [org_id: 2]", "is the tenant field"},
          {"an update accepts the primary key", "update :x, Note, accept: [:id]", "is the primary key"},
          {"an update sets the primary key", "delete :x, Note, set: [id: 2]", "is the primary key"},
          {"an embed is accepted", "create :x, Note, accept: [:address]", "is an embed"},
          {"an update accepts an insert-only field", "update :x, Note, accept: [:born]", "not writable in an update"},
          {"a set: of an insert-only field", "update :x, Note, set: [born: \"x\"]", "not writable in an update"},
          {"a create sets a read-only field", "create :x, Note, accept: [], set: [kept: \"x\"]", "is not writable"},
          {"a create sets the tenant", "create :x, Note, accept: [], set: [org_id: 1]", "is the tenant field"},
          {"a create accepts a read-only field", "create :x, Note, accept: [:kept]", "is not writable"}
        ] do
      test label do
        assert compile(:update, unquote(declaration)) =~ unquote(message)
      end
    end

    test "while a create may take the primary key and an insert-only field" do
      assert compile(:create, "create :x, Note, accept: [:id, :born]") == "compiled"
      assert compile(:create, "create :x, Note, accept: [], set: [id: 1, born: \"x\"]") == "compiled"
    end

    test "a kernel update refuses the same" do
      for {field, why} <- [
            id: ~r/primary key/,
            org_id: ~r/tenant field/,
            born: ~r/not writable/,
            nope: ~r/has no field/
          ] do
        assert_raise ArgumentError, why, fn ->
          Roost.update(Roost.Test.SqliteRepo, %{tenant: 1}, Roost.OptionsTest.Note, :edit, 1, set: [{field, 2}])
        end
      end
    end
  end

  test "a list of conditions held in an attribute: where: takes it flat, ensure: takes none" do
    list = fn text, rest -> compile(:update, "@w #{text}\nupdate :x, Note, set: [t: 1], #{rest}") end
    assert list.("[expr(n > 1), expr(n > 2)]", "where: @w") == "compiled"
    assert list.("[expr(n > 1), expr(n > 2)]", "ensure: @w") =~ "ensure: expected an expression"
    assert list.("[]", "ensure: @w") =~ "ensure: expected an expression"
    assert list.("[expr(n > 1), nil]", "where: @w") =~ "where: expected an expression"
    assert list.("[expr(n > 1), [expr(n > 2)]]", "where: @w") =~ "where: expected an expression"
  end

  test "a create whose changeset writes a read-only field is refused, not stored without it" do
    cs = Ecto.Changeset.change(struct(Roost.OptionsTest.Note), kept: "x")

    assert_raise ArgumentError, ~r/kept is not writable/, fn ->
      Roost.insert(Roost.Test.SqliteRepo, %{tenant: 1}, Roost.OptionsTest.Note, :edit, cs)
    end
  end

  defmodule Twice do
    use Roost.Domain, repo: Roost.Test.SqliteRepo
    create :both, Roost.OptionsTest.Note, changeset: &__MODULE__.cast_n/2, set: [n: 1]
    def cast_n(data, params), do: Ecto.Changeset.cast(data, params, [:n])
  end

  test "a changeset that writes what set: gives raises, as in an update" do
    assert_raise ArgumentError, ~r/both: set: gives \[:n\] more than one value/, fn ->
      Twice.both(%{tenant: 1, actor: %{}}, %{n: 2})
    end
  end

  test "the documentation of Roost.Domain prints the table" do
    {:docs_v1, _, _, _, %{"en" => doc}, _, _} = Code.fetch_docs(Roost.Domain)
    assert doc =~ Options.markdown()
    assert Options.markdown() =~ "| `by:` |  | needed |"
    refute capture_io(fn -> IO.puts(Options.markdown()) end) =~ "nil"
  end
end
