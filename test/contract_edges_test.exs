defmodule Roost.ContractEdgesTest.Row do
  use Roost.Schema

  schema "desk_cases" do
    field(:subject, :string)
    field(:scratch, :integer, virtual: true)
    timestamps(inserted_at_writable: :insert)
    derive :copy, :string, subject
  end

  permit :all, true
end

defmodule Roost.ContractEdgesTest.Document do
  use Roost.Schema

  schema "documents" do
    embeds_one :detail, Detail do
      field(:name, :string)
    end
  end

  permit [:edit, :add], true

  def change(row, params) do
    row
    |> Ecto.Changeset.cast(params, [])
    |> Ecto.Changeset.cast_embed(:detail, with: &Ecto.Changeset.cast(&1, &2, [:name]))
  end

  def deferred(row, params) do
    send(self(), :built)

    row
    |> Ecto.Changeset.cast(params, [])
    |> Ecto.Changeset.prepare_changes(fn cs ->
      Ecto.Changeset.cast_embed(cs, :detail,
        with: fn detail, input ->
          detail |> Ecto.Changeset.cast(input, [:name]) |> Ecto.Changeset.validate_length(:name, min: 3)
        end
      )
    end)
  end
end

defmodule Roost.ContractEdgesTest.Declarations do
  use ExUnit.Case, async: false
  alias Roost.Test.CompileError

  test "the name of an enum member cannot select a different member" do
    assert CompileError.message("""
           use Roost.Schema
           schema "jobs" do
             field :states, {:array, Ecto.Enum}, values: [queued: "Q", sent: "S"]
           end
           """) == "compiled"

    assert CompileError.message("""
           use Roost.Schema
           schema "jobs" do
             field :states, {:array, Ecto.Enum}, values: [queued: "sent", sent: "S"]
           end
           """) =~ ~s("sent" casts to :queued)

    assert CompileError.domain("""
           @state Ecto.ParameterizedType.init(Ecto.Enum, values: [queued: "sent", sent: "S"])
           defoperation plan(_scope, args), allow: true, args: [job: {:map, [states: {:array, @state}]}] do
             {:ok, args}
           end
           """) =~ ~s("sent" casts to :queued)
  end

  test "enum choices have nonblank names distinct from JSON booleans and null" do
    for reserved <- [nil, false, true, :" "] do
      assert CompileError.message("""
             use Roost.Schema
             schema "jobs" do
               field :state, Ecto.Enum, values: [:queued, #{inspect(reserved)}]
             end
             """) =~ "enum choices"
    end
  end

  test "an Elixir dependency must be loadable by name" do
    assert CompileError.message("""
           use Roost.Schema
           schema "rows" do
             field :n, :integer
             derive :plus, :integer, n + arg.x, args: [x: [type: :integer, required: true]]
             derive :copy, :integer, from: [:plus], with: &__MODULE__.copy/2
           end
           def copy(row, _), do: row.plus
           """) =~ "can't be blank"
  end

  test "a result module must be a struct or an Ecto type, also inside a map" do
    for {type, expected} <- [
          {"String", "unknown result type"},
          {"{:map, [ids: {:array, Enum}]}", "unknown result type"},
          {"Ecto.UUID", "compiled"},
          {"Date", "compiled"}
        ] do
      message =
        CompileError.domain("""
        defoperation get(_scope, _args), allow: true, returns: #{type} do
          {:ok, nil}
        end
        """)

      assert message =~ expected, message
    end
  end

  test "nil is not a visibility condition" do
    assert CompileError.message("""
           use Roost.Schema
           schema "rows" do
             field :n, :integer
           end
           hide :n, unless: nil
           """) =~ "expected a boolean"
  end

  test "a declared can load cannot name a create" do
    assert CompileError.domain("""
           alias Roost.ContractEdgesTest.Row
           create :insert, Row, accept: [:subject]
           read :rows, Row, load: [can: [:insert]]
           """) =~ "existing row"
  end

  test "a declaration cannot order by an ordinary virtual field" do
    assert CompileError.domain("read :rows, Roost.ContractEdgesTest.Row, order_by: [:scratch]") =~ "no field scratch"
  end
end

for {repo, name, tags} <- [{Roost.Test.SqliteRepo, Sqlite, []}, {Roost.Test.PgRepo, Postgres, [postgres: true]}] do
  defmodule Module.concat(Roost.ContractEdgesTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.ContractEdgesTest.Document
    create :add, Document, changeset: &Document.change/2
    create :deferred, Document, changeset: &Document.deferred/2, ability: :add
    update :edit, Document, changeset: &Document.change/2
  end

  defmodule Module.concat(Roost.ContractEdgesTest, name) do
    use ExUnit.Case, async: false
    alias Roost.Test.QueryCount
    alias Roost.Test.Desk.Case
    alias Roost.ContractEdgesTest.Row
    @repo repo
    @domain Module.concat(Roost.ContractEdgesTest.Domain, name)
    @desk Module.concat(Roost.Test.Desk, name)
    @moduletag tags
    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    test "can checks on existing rows agree with the create exclusion in explain", c do
      assert_raise ArgumentError, ~r/create/, fn -> Roost.explain(@desk, c.admin, :open_case, c.c1) end
      assert_raise ArgumentError, ~r/existing row/, fn -> @desk.can?(c.admin, :open_case, c.c1) end
      assert_raise ArgumentError, ~r/existing row/, fn -> @desk.list_cases(c.admin, load: [can: [:open_case]]) end
    end

    test "empty loads do no work", c do
      assert {0, []} = QueryCount.count(@repo, fn -> @desk.load(c.admin, [], [:label]) end)
      assert {0, row} = QueryCount.count(@repo, fn -> @desk.load(c.admin, c.c1, []) end)
      assert row == c.c1
    end

    test "a missing key cannot be reloaded", c do
      assert {0, _} =
               QueryCount.count(@repo, fn ->
                 assert_raise ArgumentError, ~r/load.*primary key/, fn ->
                   @desk.load(c.admin, [c.c1, %Case{}], [:label])
                 end
               end)
    end

    test "runtime loads cannot supply arguments to an Elixir calculation", c do
      assert {0, _} =
               QueryCount.count(@repo, fn ->
                 assert_raise ArgumentError, ~r/hours_left.*arguments/, fn ->
                   @desk.list_cases(c.admin, load: [hours_left: [n: 2]])
                 end
               end)
    end

    test "only derived virtual fields can supply a page key", c do
      for page <- [[limit: 1], [limit: 1, after: Base.url_encode64("[1,1]", padding: false)]] do
        assert_raise ArgumentError, ~r/no field scratch/, fn ->
          Roost.page(@repo, c.admin, Row, order_by: [:scratch], page: page)
        end
      end

      first = Roost.page(@repo, c.admin, Row, order_by: [:copy], page: [limit: 1])
      assert first.after
      second = Roost.page(@repo, c.admin, Row, order_by: [:copy], page: [limit: 1, after: first.after])
      assert hd(first.entries).id != hd(second.entries).id
    end

    test "a nested error found in prepare_changes is retained without rebuilding the input", c do
      params = %{"detail" => %{"name" => "x"}}
      assert {:error, failed} = @domain.deferred(c.admin, params)
      assert_received :built
      refute_received :built
      assert %{detail: %{name: [_]}} = Ecto.Changeset.traverse_errors(failed, &elem(&1, 0))
    end

    test "a nested change or clear cannot become a scalar update", c do
      invalid = @domain.changeset(:edit, c.admin, %{"detail" => "invalid"})
      refute invalid.valid?
      assert [detail: {"is invalid", _}] = invalid.errors

      for params <- [%{detail: %{name: "new"}}, %{"detail" => nil}] do
        assert {0, _} =
                 QueryCount.count(@repo, fn ->
                   assert @domain.changeset(:add, c.admin, params).valid?
                   preview = @domain.changeset(:edit, c.admin, params)
                   refute preview.valid?
                   assert [detail: {"cannot change an embed in a guarded update", _}] = preview.errors
                   assert {:error, %Ecto.Changeset{action: :update} = cs} = @domain.edit(c.admin, 1, params)
                   assert cs.errors == preview.errors
                 end)
      end
    end

    test "automatic renewal leaves insert-only timestamps alone", c do
      assert {:ok, row} = Roost.update(@repo, c.admin, Row, :edit, c.c1.id, set: [subject: "changed"])
      assert row.inserted_at == c.c1.inserted_at
      assert row.updated_at != c.c1.updated_at

      assert_raise ArgumentError, ~r/not writable/, fn ->
        Roost.update_query(c.admin, Row, :edit, c.c1.id, set: [inserted_at: nil])
      end
    end
  end
end
