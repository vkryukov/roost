# What every JSON surface takes from core.
defmodule Roost.JsonTest.Thing do
  use Roost.Schema

  schema "things" do
    field(:name, :string, required: true, min_length: 2, max_length: 9, format: ~r/^[a-z]+$/)
    field(:code, :string, format: ~r/^[a-z]+$/i)
    field(:n, :integer, min: 1, max: 5, default: 2)
    field(:step, :integer, in: 1..3)
    field(:price, :decimal, min: Decimal.new("0.5"))
    field(:kind, Ecto.Enum, values: [big: 10, small: 20])
    field(:due, :utc_datetime)
    field(:tags, {:array, :string}, min_length: 1)
    field(:sizes, {:array, Ecto.Enum}, values: [:s, :m])
    field(:meta, {:map, :integer})
    field(:state, :string, required: true, default: "new", format: ~r/\A[a-z]+\z/)
    field(:odd, :string, format: ~r/^(?<x>a)++$/)
    field(:secret, :string)
  end

  permit :all, true
end

defmodule Roost.JsonTest.Domain do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  alias Roost.JsonTest.Thing

  read :things, Thing, order_by: [desc: :n]
  create :make, Thing, accept: [:name, :code, :n, :step, :price, :kind, :due, :tags, :sizes, :meta, :state, :odd]
  update :edit, Thing, accept: [:name], args: [k: [type: :integer, required: true]], where: n == arg.k

  update :recode, Thing, accept: [:code]

  @people {:array, {:map, [prefix: [type: :string, required: true, max_length: 5], age: :integer]}}

  defoperation annotate(_scope, args),
    allow: true,
    args: [day: :date, note: [type: :string, null: true], people: @people, level: {:one_of, [:open, :shut]}],
    returns: {:array, :any} do
    {:ok, args |> Map.keys() |> Enum.sort()}
  end

  defoperation which(_scope, args),
    allow: true,
    args: [level: [type: {:one_of, [:open, :shut]}, required: true]],
    returns: {:one_of, [:open, :shut]} do
    {:ok, args.level}
  end

  defoperation choose(_scope, args),
    allow: true,
    transaction: false,
    args: [choice: [type: {:map, [kind: [type: Thing.__schema__(:type, :kind), required: true]]}, required: true]],
    returns: :string do
    {:ok, to_string(args.choice.kind)}
  end

  defoperation greet(_scope, args), allow: true, args: [people: @people], returns: {:array, :any} do
    {:ok, args.people}
  end

  defoperation count(_scope, _args), allow: true, args: [day: :date], returns: {:map, [day: :date, n: :integer]} do
    {:ok, %{day: ~D[2026-01-01], n: 1}}
  end
end

defmodule Roost.JsonTest do
  use ExUnit.Case, async: true
  alias Roost.Json

  defp op(name), do: Roost.Manifest.operation(Roost.manifest(Roost.JsonTest.Domain), name)

  test "the input of a create has every field with its type and constraints" do
    assert Json.input(op(:make)) == %{
             "type" => "object",
             "required" => ["name"],
             "properties" => %{
               "name" => %{"type" => "string", "minLength" => 2, "maxLength" => 9, "pattern" => "^[a-z]+$"},
               # A pattern with an option is left out rather than misstated.
               "code" => %{"type" => "string"},
               "odd" => %{"type" => "string"},
               "n" => %{"type" => "integer", "minimum" => 1, "maximum" => 5, "default" => 2},
               "step" => %{"type" => "integer", "enum" => [1, 2, 3]},
               # Sent as a string, which has no minimum.
               "price" => %{"type" => "string", "format" => "decimal"},
               "kind" => %{"type" => "string", "enum" => ["big", "small"]},
               "due" => %{"type" => "string", "format" => "date-time"},
               "tags" => %{"type" => "array", "items" => %{"type" => "string"}, "minItems" => 1},
               "sizes" => %{
                 "type" => "array",
                 "items" => %{"type" => "string", "enum" => ["s", "m"]}
               },
               "meta" => %{"type" => "object", "additionalProperties" => %{"type" => "integer"}},
               "state" => %{"type" => "string", "pattern" => "^[a-z]+$", "default" => "new"}
             }
           }
  end

  test "an update requires its required arguments and no accepted field" do
    assert %{"required" => ["k"], "properties" => %{"name" => _, "k" => %{"type" => "integer"}}} = Json.input(op(:edit))
  end

  test "null is in a schema only where it clears something" do
    assert %{"code" => %{"type" => ["string", "null"]}} = Json.input(op(:recode))["properties"]
    note = Json.input(op(:annotate))["properties"]
    assert %{"note" => %{"type" => ["string", "null"]}, "day" => %{"type" => "string"}} = note
  end

  test "a body tells an argument that was left out from one that is nil" do
    alias Roost.JsonTest.Domain
    assert {:error, %Ecto.Changeset{valid?: false}} = Domain.annotate(%{}, :invalid)
    assert Domain.annotate(%{}, %{}) == {:ok, [:day, :level, :people]}
    assert Domain.annotate(%{}, %{day: nil, note: nil}) == {:ok, [:day, :level, :note, :people]}
    assert Domain.annotate(%{}, %{"note" => "x"}) == {:ok, [:day, :level, :note, :people]}
  end

  test "an argument can be one of some atoms" do
    alias Roost.JsonTest.Domain
    assert Json.input(op(:annotate))["properties"]["level"] == %{"type" => "string", "enum" => ["open", "shut"]}
    assert Domain.which(%{}, %{level: "shut"}) == {:ok, :shut}
    assert Domain.which(%{}, %{level: :open}) == {:ok, :open}
    assert {:error, cs} = Domain.which(%{}, %{level: "ajar"})
    assert Json.errors(cs) == [level: "is invalid"]
  end

  test "an object describes its inputs like the operation, down to integer-backed Ecto enums" do
    choice = op(:choose)
    assert [%{type: {:object, [%{name: :kind, required: true, type: {:enum, [:big, :small]}}]}}] = choice.args
    input = Json.input(choice)["properties"]["choice"]
    assert input["required"] == ["kind"]
    assert input["properties"]["kind"] == Json.input(op(:make))["properties"]["kind"]
    assert {:ok, "big"} = Roost.JsonTest.Domain.choose(%{}, %{"choice" => %{"kind" => "big"}})
  end

  test "an argument can be an object with fields of its own" do
    alias Roost.JsonTest.Domain

    assert Json.input(op(:annotate))["properties"]["people"] == %{
             "type" => "array",
             "items" => %{
               "type" => "object",
               "required" => ["prefix"],
               "additionalProperties" => false,
               "properties" => %{
                 "prefix" => %{"type" => "string", "maxLength" => 5},
                 "age" => %{"type" => "integer"}
               }
             }
           }

    assert Domain.greet(%{}, %{people: [%{"prefix" => "ann", "age" => "7"}, %{prefix: "bob"}]}) ==
             {:ok, [%{prefix: "ann", age: 7}, %{prefix: "bob", age: nil}]}

    for {people, message} <- [
          {[%{prefix: "ann"}, %{age: 1}], "prefix can't be blank"},
          {[%{prefix: "too long"}], "prefix should be at most 5 character(s)"},
          {[%{prefix: "ann", nme: 1}], "has no field nme"},
          {["ann"], "is invalid"}
        ] do
      assert {:error, cs} = Domain.greet(%{}, %{people: people})
      assert Json.errors(cs) == [people: message]
    end
  end

  test "a result is described only when it says what JSON it is" do
    assert Json.result(op(:count).returns) == %{
             "type" => "object",
             "properties" => %{"day" => %{"type" => "string", "format" => "date"}, "n" => %{"type" => "integer"}},
             "required" => ["day", "n"],
             "additionalProperties" => false
           }

    assert Json.result({:one_of, [:ready, :waiting]}) == %{"enum" => ["ready", "waiting"]}
    assert Json.result(:ok) == %{"const" => "ok"}
    assert Json.nullable(Json.result(:ok)) == %{"enum" => ["ok", nil]}
    assert Json.result({:map, :float}) == %{"type" => "object", "additionalProperties" => %{"type" => "number"}}

    for type <- [:any, :map, Roost.JsonTest.Thing, {:array, Roost.JsonTest.Thing}],
        do: assert_raise(ArgumentError, ~r/explicit JSON result shape/, fn -> Json.result(type) end)
  end

  test "values are JSON, and a struct never shows its fields" do
    value = %{
      at: ~U[2026-01-01 10:00:00Z],
      on: ~D[2026-01-01],
      price: Decimal.new("1.50"),
      kind: :big,
      rows: [nil, true, 1.5, %{a: :b}],
      lazy: %Roost.NotLoaded{field: :x}
    }

    assert value |> Json.encode() |> JSON.encode!() |> JSON.decode!() == %{
             "at" => "2026-01-01T10:00:00Z",
             "on" => "2026-01-01",
             "price" => "1.50",
             "kind" => "big",
             "rows" => [nil, true, 1.5, %{"a" => "b"}],
             "lazy" => nil
           }

    assert Json.encode({:deleted, 1}) == %{"id" => 1, "deleted" => true}
    assert Json.encode([%Roost.NotVisible{id: 1}]) == [%{"id" => 1, "visible" => false}]

    thing = %Roost.JsonTest.Thing{secret: "s3cret"}

    for value <- [thing, [thing], %{a: thing}, {:error, 1}] do
      error = assert_raise ArgumentError, ~r/has no JSON form/, fn -> Json.encode(value) end
      refute error.message =~ "s3cret"
    end

    cs = Ecto.Changeset.add_error(Ecto.Changeset.change(thing), :name, "not %{thing}, %{list}", thing: thing, list: [1])
    assert Json.errors(cs) == [name: "not thing, [1]"]
  end

  test "errors are text with their numbers filled in" do
    {:error, cs} = Roost.JsonTest.Domain.make(%{}, %{name: "x", n: 9})
    assert {:name, "should be at least 2 character(s)"} in Json.errors(cs)
    assert {:n, "must be less than or equal to 5"} in Json.errors(cs)
  end

  test "the manifest gives a read's own order" do
    assert op(:things).order_by == [desc: :n]
    assert Roost.Domain.domain?(Roost.JsonTest.Domain)
    refute Roost.Domain.domain?(Roost.JsonTest.Thing)
  end
end
