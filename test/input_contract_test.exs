defmodule Roost.InputContractTest.Rep do
  use Roost.Schema

  schema "reps" do
    field(:name, :string, required: true, default: "")
    field(:team, :string, required: true, default: "support")
  end

  permit :all, true
end

defmodule Roost.InputContractTest.Domain do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  alias Roost.InputContractTest.Rep

  create :make, Rep, accept: [:name, :team]
  update :edit, Rep, accept: [:name]

  read :suggest, Rep,
    args: [q: [type: :string, required: true, blank: true, default: ""]],
    where: contains(name, arg.q),
    limit: 8

  def increment(cs), do: Ecto.Changeset.update_change(cs, :n, &(&1 + 1))

  delete :remove, Rep, args: [n: :integer], validate: &__MODULE__.increment/1, where: id == arg.n

  defoperation direct(_scope, _args), allow: true, transaction: false, do: {:ok, :ok}

  defoperation check(_scope, _args),
    allow: true,
    args: [
      name: [type: :string, required: true, default: ""],
      space: [type: :string, required: true, default: "  "],
      teams: [type: {:array, :string}, required: true, default: []],
      options: [type: :map, required: true, default: %{}],
      note: [type: :string, default: ""]
    ],
    returns: :ok do
    {:ok, :ok}
  end
end

defmodule Roost.InputContractTest do
  use ExUnit.Case, async: true
  alias Roost.InputContractTest.{Domain, Rep}
  alias Roost.Test.CompileError

  for {declaration, problem} <- [
        {"load: [:name], returns: :integer", "load: needs returns:"},
        {"load: [:name], returns: {:array, {:array, Roost.InputContractTest.Rep}}", "load: needs returns:"},
        {"args: [q: [type: :string, type: :integer]]", "[:type] are given twice"},
        {"args: [q: {:map, [name: :integer, name: :string]}]", "[:name] are given twice"},
        {"args: [q: [type: :integer, blank: :keep]]", "blank: takes a boolean"},
        {"args: [q: [type: :integer, null: 1]]", "null: takes a boolean"},
        {"returns: {:map, [q: [type: :integer, null: :yes]]}", "null: takes a boolean"},
        {"args: [q: {:array, {:map, [code: :strng]}}]", "unknown argument type :strng"},
        {"args: [q: {:one_of, []}]", "one_of"},
        {~s|args: [q: {:one_of, [:yes, :" "]}]|, "one_of"},
        {"returns: {:one_of, [:yes, nil]}", "one_of"},
        {"args: [q: {:one_of, [:one, :one]}]", "one_of"},
        {~S(args: [q: [type: :integer, default: "2"]]), "default:"},
        {"args: [q: [type: :integer, default: 0, min: 1]]", "default:"},
        {"args: [q: [type: {:map, [note: [type: :string, null: true], lang: :string]}, default: %{}]]",
         ".q: default: is missing :lang"},
        {"args: [q: {:map, [lang: [type: {:one_of, [:en, :es]}, default: :xx]]}]", "default:"}
      ] do
    test "checks the declaration before the first call: #{declaration}" do
      message =
        CompileError.domain("""
        defoperation x(_scope, _args), allow: true, #{unquote(declaration)}, do: {:ok, 1}
        """)

      assert message =~ unquote(problem), message
    end
  end

  test "the same aliases and choices work inside typed maps of inputs and results" do
    specs = Roost.Args.specs([labels: {:map, {:one_of, [:open, :closed]}}], true)
    assert {:ok, %{labels: %{"first" => :open}}} = Roost.Args.cast(specs, %{labels: %{"first" => "open"}})
    assert {:error, _} = Roost.Args.cast(specs, %{labels: %{"first" => "bad"}})
    assert Roost.Args.result({:map, {:array, :uuid}}) == {:map, {:array, Ecto.UUID}}
  end

  test "the defaults of derived arguments are checked too" do
    assert CompileError.message("""
           use Roost.Schema
           schema "counters" do
             field :n, :integer
             derive :above, :boolean, n > arg.min, args: [min: [type: :integer, default: "2"]]
           end
           """) =~ "default:"
  end

  test "defaults must fit the expressions that use them" do
    large = 9_223_372_036_854_775_808

    for {type, value, condition} <- [{:integer, large, "id >= arg.n"}, {{:array, :integer}, [large], "id in arg.n"}] do
      assert CompileError.domain("""
             read :large, #{inspect(Rep)},
               args: [n: [type: #{inspect(type)}, required: true, default: #{inspect(value)}]],
               where: #{condition}
             """) =~ "default:"
    end

    assert CompileError.message("""
           use Roost.Schema
           schema "counters" do
             field :n, :integer
             derive :above, :boolean, n > arg.min, args: [min: [type: :integer, default: #{large}]]
           end
           """) =~ "default:"

    assert CompileError.domain("""
           defoperation big(_scope, args), allow: true,
             args: [n: [type: :integer, default: #{large}]], do: {:ok, args.n}
           """) == "compiled"
  end

  test "a preview and a call check the final argument after validation" do
    params = %{n: 9_223_372_036_854_775_807}
    preview = Domain.changeset(:remove, %{}, params)
    assert [n: {"is invalid", [validation: :expression]}] = preview.errors
    assert {:error, failed} = Domain.remove(%{}, 1, params)
    assert failed.errors == preview.errors
    assert failed.changes == preview.changes
  end

  test "allowing blanks is local to the argument, including inside an object" do
    fields = [note: [type: :string, required: true, blank: true], name: [type: :string, required: true]]
    specs = Roost.Args.specs([item: {:map, fields}], true)
    assert {:ok, %{item: %{note: "", name: "Ada"}}} = Roost.Args.cast(specs, %{item: %{note: "", name: "Ada"}})

    for {input, field} <- [{%{note: "", name: ""}, "name"}, {%{note: nil, name: "Ada"}, "note"}] do
      assert {:error, cs} = Roost.Args.cast(specs, %{item: input})
      assert Roost.Json.errors(cs) == [item: "#{field} can't be blank"]
    end
  end

  test "a declared blank can supply a required search argument on every surface" do
    assert Domain.changeset(:suggest, %{}).valid?
    assert %{"required" => [], "properties" => %{"q" => %{"default" => ""}}} = input(:suggest)
    assert %{limit: 8, args: [%{blank: true}]} = Roost.Manifest.operation!(Domain, :suggest)
  end

  test "the manifest says whether an operation wraps its body in a transaction" do
    assert %{kind: :action, custom: %{run: true, transaction: false}} = Roost.Manifest.operation!(Domain, :direct)
    assert %{kind: :action, custom: %{run: true, transaction: true}} = Roost.Manifest.operation!(Domain, :check)
    assert %{kind: :read, custom: %{run: false, transaction: nil}} = Roost.Manifest.operation!(Domain, :suggest)
  end

  test "an operation with no arguments still honors Ecto's invalid input" do
    refute Domain.changeset(:direct, %{}, :invalid).valid?
    assert {:error, %Ecto.Changeset{valid?: false}} = Domain.direct(%{}, :invalid)
    assert {:ok, :ok} = Domain.direct(%{})
  end

  test "one parameter cannot be both an accepted field and an argument" do
    for type <- [:string, :integer] do
      assert Roost.Test.CompileError.domain("""
             update :edit, #{inspect(Rep)}, accept: [:name], args: [name: #{inspect(type)}], where: not is_nil(arg.name)
             """) =~ "[:name] are given in both accept: and args:"
    end
  end

  test "an empty string default does not satisfy a required create field" do
    assert {:error, cs} = Domain.make(%{}, %{})
    assert [name: {"can't be blank", [validation: :required]}] = cs.errors

    assert input(:make) == %{
             "type" => "object",
             "required" => ["name"],
             "properties" => %{
               "name" => %{"type" => "string"},
               "team" => %{"type" => "string", "default" => "support"}
             }
           }

    assert Domain.changeset(:edit, %{}, %{}).valid?
    assert %{"required" => [], "properties" => %{"name" => %{"type" => "string"}}} = input(:edit)
  end

  test "required arguments need a default Ecto considers present" do
    assert {:error, cs} = Domain.check(%{}, %{})
    assert [name: {"can't be blank", [validation: :required]}] = cs.errors

    assert %{"required" => ["name"], "properties" => props} = input(:check)
    assert props["name"] == %{"type" => "string"}
    assert props["space"]["default"] == "  "
    assert props["teams"]["default"] == []
    assert props["options"]["default"] == %{}
    assert props["note"]["default"] == ""
  end

  defp input(name), do: Domain |> Roost.manifest() |> Roost.Manifest.operation(name) |> Roost.Json.input()
end
