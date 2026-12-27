for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.NegationTest, name) do
    use ExUnit.Case, async: false
    import Roost.Expr
    alias Roost.Test.Agg.Item
    alias Roost.Test.Desk.Case
    @moduletag tags
    @repo repo
    @postgres tags[:postgres] == true
    @scope %{actor: %{role: :admin}, tenant: 1}

    test "a negated condition is always a boolean when used as a value" do
      @repo.delete_all(Item, trusted: true)
      for flag <- [nil, false, true], do: @repo.insert!(%Item{tenant_id: 1, public: flag})
      flags = fn e -> Enum.map(Roost.all(@repo, @scope, Item, where: e, order_by: [:id]), & &1.public) end
      assert flags.(expr(not public)) == [nil, false]
      assert flags.(expr(not (not public))) == [true]
      assert flags.(expr(is_nil(not (not public)))) == []
      assert flags.(expr(not (not public) == false)) == [nil, false]
      assert flags.(expr(not (public and n in [1, 2]))) == [nil, false, true]
      assert flags.(expr(not (public or n in [1, 2.0]))) == [nil, false]
      assert flags.(expr(not (public or is_nil(n)))) == []
      assert flags.(expr(not if(public, do: false, else: nil))) == [nil, false, true]
      assert flags.(expr(not (not (public or is_nil(n))))) == [nil, false, true]
      assert flags.(expr(not (false and actor.never_needed))) == [nil, false, true]
      assert_raise ArgumentError, fn -> flags.(expr(not (not n))) end
    end

    test "a live-row policy still admits a partial index" do
      {sql, params} = @repo.to_sql(:all, Roost.query(@scope, Case))

      # DDL and the planner preference are confined to this transaction.
      assert {:error, :checked} =
               @repo.transaction(fn ->
                 # Earlier updates can make PostgreSQL defer using a new index until commit.
                 @repo.query!("CREATE TEMPORARY TABLE desk_cases AS SELECT * FROM desk_cases")
                 @repo.query!("CREATE INDEX roost_live_rows ON desk_cases(tenant_id) WHERE deleted_at IS NULL")

                 explain =
                   if @postgres do
                     @repo.query!("SET LOCAL enable_seqscan = off")
                     "EXPLAIN "
                   else
                     "EXPLAIN QUERY PLAN "
                   end

                 rows = @repo.query!(explain <> sql, params).rows
                 assert inspect(rows) =~ "roost_live_rows", inspect({sql, rows})
                 @repo.rollback(:checked)
               end)
    end
  end
end
