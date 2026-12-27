# What an application says about its operations, once, for every surface that shows them.
defmodule Roost.DescriptionTest do
  use ExUnit.Case, async: true
  alias Roost.{Args, Json, Manifest}

  defmodule Note do
    use Roost.Schema

    schema "notes" do
      field(:title, :string, required: true, description: "A short title.")
      field(:body, :string)
    end

    permit :all, true
  end

  defmodule Notes do
    use Roost.Domain, repo: Roost.Test.SqliteRepo

    create :write_note, Note, accept: [:title, :body], description: "Writes a note."
    read :list_notes, Note

    defoperation find(_scope, args),
      allow: true,
      description: "Finds people.",
      args: [
        query: [type: :string, required: true, description: "The start of a name."],
        note: [type: :string, blank: true]
      ],
      returns:
        {:map,
         [
           people: {:array, {:map, [name: :string, seen: [type: :date, null: true, description: "Last seen."]]}},
           hint: [type: {:one_of, [:more, :none]}, null: true]
         ]} do
      {:ok, args.query |> result() |> Map.merge(if(args.note == "", do: %{hint: :none}, else: %{}))}
    end

    defp result("bad"), do: %{people: [%{name: nil}]}
    defp result("extra"), do: %{people: [], more: 1}
    defp result(_), do: %{people: [%{name: "Ann"}, %{name: "Bo", seen: ~D[2026-01-01]}]}
  end

  @scope %{actor: nil, tenant: nil}
  defp op(name), do: Manifest.operation(Roost.manifest(Notes), name)

  test "a description reaches the manifest and the JSON Schema of the input" do
    assert %{description: "Writes a note.", accept: [%{description: "A short title."}, %{description: nil}]} =
             op(:write_note)

    assert %{"title" => %{"description" => "A short title."}, "body" => body} =
             Json.input(op(:write_note))["properties"]

    refute Map.has_key?(body, "description")
    assert Json.input(op(:find))["properties"]["query"]["description"] == "The start of a name."
    assert op(:list_notes).description == nil
  end

  test "a description must say something" do
    assert Roost.Test.CompileError.domain(
             ~S|defoperation x(_scope, _args), allow: true, description: " " do {:ok, 1} end|
           ) =~ "description: takes a sentence or more of text"
  end

  test "a result field may be nil or left out when it says so" do
    assert {:ok, %{people: [%{name: "Ann"}, _]}} = Notes.find(@scope, %{query: "a"})
    assert_raise ArgumentError, ~r/result does not match/, fn -> Notes.find(@scope, %{query: "bad"}) end
    assert_raise ArgumentError, ~r/result does not match/, fn -> Notes.find(@scope, %{query: "extra"}) end

    assert {:map, fields} = op(:find).returns
    assert fields[:hint] == [type: {:one_of, [:more, :none]}, null: true]

    assert {:array, {:map, [name: :string, seen: [type: :date, null: true, description: "Last seen."]]}} =
             fields[:people]

    schema = Json.result(op(:find).returns)
    assert schema["required"] == ["people"]
    assert schema["properties"]["hint"] == %{"enum" => ["more", "none", nil]}

    assert %{"required" => ["name"], "properties" => %{"seen" => seen}} = schema["properties"]["people"]["items"]
    assert seen == %{"type" => ["string", "null"], "format" => "date", "description" => "Last seen."}
  end

  test "an argument can tell a blank from nothing" do
    specs = Args.specs(name: [type: :string, blank: true], note: :string, tags: [type: {:array, :string}, blank: true])
    assert Args.cast(specs, %{"name" => "", "note" => ""}) == {:ok, %{name: "", note: nil, tags: nil}}
    assert Args.cast(specs, %{"tags" => ["", "a"]}) == {:ok, %{name: nil, note: nil, tags: ["", "a"]}}
    assert {:ok, %{hint: :none}} = Notes.find(@scope, %{query: "a", note: ""})

    given = Args.specs(code: [type: :string, blank: true, required: true])
    for blank <- ["", " "], do: assert(Args.cast(given, %{"code" => blank}) == {:ok, %{code: blank}})
    assert {:error, %{errors: [code: {"is invalid", _}]}} = Args.cast(given, %{"code" => 1})
    assert {:error, %{errors: [code: _]}} = Args.cast(given, %{"code" => nil})
  end
end
