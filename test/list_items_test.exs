# items: holds each item of a list to constraints of its own, in an argument and in a field.
defmodule Roost.ListItemsTest.Doc do
  use Roost.Schema

  schema "docs" do
    field(:tags, {:array, :string}, max_length: 3, items: [min_length: 2, format: ~r/\A[a-z]+\z/])
  end

  permit :all, true
end

defmodule Roost.ListItemsTest.Domain do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  create :make, Roost.ListItemsTest.Doc, accept: [:tags]

  defoperation find(_scope, args),
    allow: true,
    args: [
      names: [type: {:array, :string}, blank: true, required: true, max_length: 2, items: [max_length: 4]],
      grid: [type: {:array, {:array, :integer}}, items: [max_length: 2, items: [min: 1]]]
    ],
    returns: {:array, :string} do
    {:ok, args.names}
  end
end

defmodule Roost.ListItemsTest do
  use ExUnit.Case, async: true
  alias Roost.ListItemsTest.{Doc, Domain}
  alias Roost.Test.CompileError

  defp errors({:error, cs}), do: Roost.Json.errors(cs)

  test "an argument's items are checked, and the first that does not fit is named" do
    assert {:ok, ["abcd", ""]} = Domain.find(%{}, %{names: ["abcd", ""]})
    assert [names: "item 2 should be at most 4 character(s)"] = errors(Domain.find(%{}, %{names: ["a", "abcde"]}))
    # The list's own limit is about the list.
    assert [names: "should have at most 2 item(s)"] = errors(Domain.find(%{}, %{names: ["a", "b", "c"]}))
  end

  test "lists in a list" do
    assert {:ok, _} = Domain.find(%{}, %{names: [], grid: [[1, 2], []]})

    assert [grid: "item 2 should have at most 2 item(s)"] =
             errors(Domain.find(%{}, %{names: [], grid: [[1], [1, 2, 3]]}))

    assert [grid: "item 1.2 must be greater than or equal to 1"] =
             errors(Domain.find(%{}, %{names: [], grid: [[1, 0]]}))
  end

  test "a field's items are checked by every operation that accepts it" do
    assert %{valid?: true} = Domain.changeset(:make, %{}, %{tags: ["ab", "cd"]})
    assert %{valid?: true} = Domain.changeset(:make, %{}, %{})

    assert [tags: "item 1 should be at least 2 character(s)"] =
             errors({:error, Domain.changeset(:make, %{}, %{tags: ["a", "B"]})})

    assert [tags: "item 2 has invalid format"] = errors({:error, Domain.changeset(:make, %{}, %{tags: ["ab", "BC"]})})
  end

  test "a surface describes them" do
    op = &Roost.Manifest.operation(Roost.manifest(Domain), &1)

    assert %{"names" => %{"type" => "array", "maxItems" => 2, "items" => %{"type" => "string", "maxLength" => 4}}} =
             Roost.Json.input(op.(:find))["properties"]

    assert %{"items" => %{"type" => "string", "minLength" => 2, "pattern" => "^[a-z]+$"}, "maxItems" => 3} =
             Roost.Json.input(op.(:make))["properties"]["tags"]

    assert Doc |> Roost.Schema.constraints(:tags) |> Keyword.has_key?(:items)
  end

  test "what could not hold is refused" do
    args = &CompileError.domain("defoperation x(_scope, _args), allow: true, args: [a: [#{&1}]] do\n{:ok, 1}\nend")
    assert args.("type: :string, items: [max_length: 2]") =~ "about the items of a list"
    assert args.("type: {:array, :string}, items: []") =~ "items: takes some of"
    assert args.("type: {:array, :string}, items: [required: true]") =~ "items: takes some of"
    assert args.("type: {:array, :string}, items: [max_length: -1]") =~ "max_length: does not take -1"
  end
end
