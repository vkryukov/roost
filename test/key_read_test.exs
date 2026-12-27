# A read by a field: which keys are a miss. SQLite, and PostgreSQL with ROOST_PG=1.
defmodule Roost.KeyReadTest.BlankNil do
  @moduledoc "A key type that casts a blank string to nil."
  use Ecto.Type
  def type, do: :string
  def cast(""), do: {:ok, nil}
  def cast(value) when is_binary(value), do: {:ok, value}
  def cast(_), do: :error
  def load(value), do: {:ok, value}
  def dump(value), do: {:ok, value}
end

defmodule Roost.KeyReadTest.CodedCase do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:code, Roost.KeyReadTest.BlankNil)
  end

  permit :read, actor.role == :admin
end

defmodule Roost.KeyReadTest.Invalid do
  use ExUnit.Case, async: false

  test "a by: lookup needs an exact key even if a custom type can cast it" do
    assert Roost.Test.CompileError.message("""
           use Roost.Domain, repo: Roost.Test.SqliteRepo
           read :by_code, Roost.KeyReadTest.CodedCase, by: :code
           """) =~ "expected an exact key"
  end
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.KeyReadTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.Test.Desk.Case

    read :by_status, Case, by: :status
    read :card, Case, by: :id, where: status == :open, load: [:agent, can: [:retitle_case]]
    read :by_due, Case, by: :due_on
    update :retitle_case, Case, accept: [:subject]
    transition :close_case, Case, :status, from: :open, to: :closed
    update :give, Case, accept: [:agent_id], ability: :retitle_case

    defoperation give_and_load(scope, args), allow: true, args: [id: :integer, agent_id: :integer], returns: Case do
      with {:ok, row} <- give(scope, args.id, %{agent_id: args.agent_id}), do: {:ok, load(scope, row, [:agent])}
    end

    defoperation give_and_read(scope, args), allow: true, args: [id: :integer, agent_id: :integer] do
      with {:ok, row} <- give(scope, args.id, %{agent_id: args.agent_id}), do: card(scope, row.id)
    end
  end

  defmodule Module.concat(Roost.KeyReadTest, name) do
    use ExUnit.Case, async: false
    alias Roost.Test.Desk.Case
    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.KeyReadTest.Domain, name)

    setup do
      Roost.Test.DeskSeed.seed(@repo)
    end

    test "a declared where: and load: apply with the read policy, tenant and mask", c do
      assert {:ok, card} = @domain.card(c.agent, to_string(c.c1.id))
      assert card.agent.name == "Ada"
      assert card.can.retitle_case
      assert card.notes == nil
      assert {:ok, %{notes: "secret"}} = @domain.card(c.admin, c.c1.id)
      assert {:error, :not_found} = @domain.card(c.ben_scope, c.c1.id)
      assert {:error, :not_found} = @domain.card(c.admin, c.c5.id)

      for bad <- [nil, c.c1, [load: [:notes]], {:id, c.c1.id}, "bad"],
          do: assert({:error, :not_found} = @domain.card(c.admin, bad))
    end

    test "every read by a field applies one key rule", c do
      @repo.update!(Ecto.Changeset.change(@repo.get!(Case, c.c1.id, trusted: true), due_on: ~D[2026-12-20], code: ""))
      id = c.c1.id
      assert {:ok, %{id: ^id}} = @domain.by_due(c.admin, ~D[2026-12-20])
      assert {:ok, %{id: ^id}} = @domain.by_due(c.admin, "2026-12-20")
      assert {:error, :not_found} = @domain.by_due(c.admin, ~D[2026-12-21])
      assert {:error, :not_found} = @domain.by_due(c.admin, "not a date")
      assert {:error, :not_found} = @domain.by_status(c.agent, "unknown")

      assert {:error, :not_found} = @domain.card(c.admin, nil)
      assert {:error, :not_found} = @domain.card(c.admin, Integer.pow(2, 63))
    end

    test "a body that loads onto the row it wrote keeps the write; one that reads it back may undo it", c do
      owner = fn -> @repo.get!(Case, c.c1.id, trusted: true).agent_id end
      args = %{id: c.c1.id, agent_id: c.ben.id}
      assert {:ok, %{agent: %{name: "Ada"}}} = @domain.give_and_load(c.agent, %{args | agent_id: c.ada.id})

      # The agent may no longer see the case once it is Ben's.
      assert {:error, :not_found} = @domain.give_and_read(c.agent, args)
      assert owner.() == c.ada.id
      assert {:ok, %Roost.NotVisible{}} = @domain.give_and_load(c.agent, args)
      assert owner.() == c.ben.id
    end

    test "load/3 keeps the markers of a list in their places", c do
      gone = %Roost.NotVisible{id: c.c2.id}
      deleted = {:deleted, c.c3.id}
      {:ok, row} = @domain.card(c.admin, c.c1.id)
      assert [^gone, %{agent: %{name: "Ada"}}, ^gone] = @domain.load(c.admin, [gone, row, gone], [:agent])
      assert [^deleted, %{agent: %{name: "Ada"}}, ^gone] = @domain.load(c.admin, [deleted, row, gone], [:agent])
      assert @domain.load(c.admin, [gone, deleted], [:agent]) == [gone, deleted]
      assert @domain.load(c.admin, gone, [:agent]) == gone
      assert @domain.load(c.admin, deleted, [:agent]) == deleted
      assert @domain.load(c.admin, [], [:agent]) == []
    end

    test "a transition without target: takes one row", c do
      assert {:ok, %Case{status: :closed}} = @domain.close_case(c.agent, c.c1.id)

      for target <- [[c.c2], [c.c2.id], [where: {:lit, true}]] do
        assert_raise ArgumentError, ~r/target: :one/, fn -> @domain.close_case(c.admin, target) end
      end
    end
  end
end
