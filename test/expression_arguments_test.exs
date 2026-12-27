defmodule Roost.ExpressionArgumentsTest.Validation do
  def rewrite(changeset) do
    Ecto.Changeset.update_change(changeset, :name, fn
      "rewrite" -> "bad\0text"
      name -> name
    end)
  end
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.ExpressionArgumentsTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.ExpressionArgumentsTest.Validation
    alias Roost.Test.Agg.{Bin, Item}

    update :renumber, Item, set: [n: arg.number], args: [number: :integer], ability: :edit

    update :show, Item, where: n >= arg.floor, args: [floor: :integer], accept: [:public], ability: :edit

    update :verify_date, Item, set: [n: 7], ensure: day != arg.day, args: [day: :date], ability: :edit

    update :rename, Bin, set: [name: arg.name], args: [name: :string], validate: &Validation.rewrite/1

    delete :discard, Item, where: n in arg.values, args: [values: {:array, :integer}], ability: :edit

    defoperation custom(_scope, t, args),
      on: Item,
      allow: true,
      ability: :edit,
      where: n >= arg.floor,
      args: [floor: :integer, opaque: {:array, :string}] do
      send(self(), :body_called)
      with {:ok, _} <- Roost.update(t, set: [n: 5]), do: {:ok, args.opaque}
    end

    defoperation echo(_scope, args), allow: true, args: [number: :integer], returns: :integer do
      {:ok, args.number}
    end
  end

  defmodule Module.concat(Roost.ExpressionArgumentsTest, name) do
    use ExUnit.Case, async: false
    alias Ecto.Changeset
    alias Roost.Test.Agg.{Bin, Item}
    alias Roost.Test.QueryCount

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.ExpressionArgumentsTest.Domain, name)
    @scope %{actor: %{role: :admin}, tenant: 1}
    @overflow 9_223_372_036_854_775_808

    setup do
      @repo.delete_all(Item, trusted: true)
      @repo.delete_all(Bin, trusted: true)
      bin = @repo.insert!(%Bin{tenant_id: 1, name: "before"})
      item = @repo.insert!(%Item{tenant_id: 1, bin_id: bin.id, n: 3, day: ~D[2026-01-01]})
      %{bin: bin, item: item}
    end

    test "arguments of where, set, and ensure fail before the transaction", %{item: item} do
      for {operation, params, field} <- [
            {:renumber, %{number: Integer.to_string(@overflow)}, :number},
            {:renumber, %{number: -@overflow - 1}, :number},
            {:show, %{floor: @overflow, public: true}, :floor},
            {:verify_date, %{day: "0000-01-01"}, :day},
            {:verify_date, %{day: Date.new!(10_000, 1, 1)}, :day},
            {:discard, %{values: [3, nil, @overflow]}, :values}
          ] do
        assert {0, {:error, %Changeset{valid?: false, errors: errors}}} =
                 QueryCount.count(@repo, fn -> apply(@domain, operation, [@scope, item.id, params]) end)

        assert errors[field] == {"is invalid", [validation: :expression]}
      end

      assert {:ok, 4} =
               @domain.transact(fn ->
                 assert {:error, %Changeset{}} = @domain.renumber(@scope, item.id, %{number: @overflow})
                 assert {:ok, %Item{n: n}} = @domain.renumber(@scope, item.id, %{number: "4"})
                 {:ok, n}
               end)

      assert {:ok, %Item{n: 7}} = @domain.verify_date(@scope, item.id, %{day: "2026-01-02"})
      assert {:ok, %Item{public: true}} = @domain.show(@scope, item.id, %{floor: 7, public: true})
      assert {:ok, {:deleted, id}} = @domain.discard(@scope, item.id, %{values: [nil, 7]})
      assert id == item.id
    end

    test "string validation applies to the value that validate leaves", %{bin: bin} do
      for name <- ["bad\0text", "rewrite"] do
        assert %Changeset{valid?: false, errors: [name: {"is invalid", [validation: :expression]}]} =
                 @domain.changeset(:rename, @scope, %{name: name})

        assert {0, {:error, %Changeset{}}} =
                 QueryCount.count(@repo, fn -> @domain.rename(@scope, bin.id, %{name: name}) end)
      end

      assert {:ok, %Bin{name: "after"}} = @domain.rename(@scope, bin.id, %{name: "after"})
    end

    test "a custom body receives Ecto-only values and does not run with an invalid declared guard", %{item: item} do
      opaque = ["opaque\0text"]

      assert {0, {:error, %Changeset{errors: [floor: {"is invalid", [validation: :expression]}]}}} =
               QueryCount.count(@repo, fn -> @domain.custom(@scope, item.id, %{floor: @overflow, opaque: opaque}) end)

      refute_received :body_called
      assert {:ok, ^opaque} = @domain.custom(@scope, item.id, %{floor: 2, opaque: opaque})
      assert_received :body_called
      assert @domain.echo(@scope, %{number: @overflow}) == {:ok, @overflow}

      assert {:error, %Changeset{errors: [floor: {"is invalid", [validation: :expression]}]}} =
               Roost.explain(@domain, @scope, :show, item, %{floor: @overflow})
    end
  end
end
