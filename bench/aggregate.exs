defmodule Roost.AggregateBench.Parent do
  use Roost.Schema, tenant: :tenant_id

  schema "bench_parents" do
    field(:tenant_id, :integer)
    field(:sort_key, :integer)
    field(:active, :boolean)
    has_many(:children, Roost.AggregateBench.Child, foreign_key: :parent_id)

    derive :billable_count, :integer, count(children, billable)
    derive :sum_cost, :integer, sum(children.cost, billable)
    derive :minimum_cost, :integer, min(children.cost, billable)
  end

  permit :read, active
  permit :escalate, billable_count >= 3 and sum_cost > 0
end

defmodule Roost.AggregateBench.Child do
  use Roost.Schema, tenant: :tenant_id

  schema "bench_children" do
    field(:tenant_id, :integer)
    field(:public, :boolean)
    field(:shown, :boolean)
    field(:billable, :boolean)
    field(:cost, :integer)
    belongs_to(:parent, Roost.AggregateBench.Parent)
  end

  permit :read, public
  hide :cost, unless: shown
end

defmodule Roost.AggregateBench do
  alias Ecto.Adapters.SQL
  alias Roost.AggregateBench.Parent
  alias Roost.Test.{PgRepo, SqliteRepo}

  @scope %{tenant: 1}
  @fields [:billable_count, :sum_cost, :minimum_cost]
  @socket_dir System.get_env("ROOST_PG_SOCKET_DIR", "/tmp")
  @warmups 2
  @capture_event [:roost, :bench, :query]

  def run!(args) do
    {opts, [], []} = OptionParser.parse(args, strict: [db: :string, runs: :integer, plans: :string])
    runs = Keyword.get(opts, :runs, 11)
    if runs < 3 or rem(runs, 2) == 0, do: raise(ArgumentError, "--runs must be odd and at least 3")

    backends =
      case Keyword.get(opts, :db, "both") do
        "both" -> [:sqlite, :postgres]
        "sqlite" -> [:sqlite]
        "postgres" -> [:postgres]
        _ -> raise ArgumentError, "--db must be sqlite, postgres, or both"
      end

    path = Keyword.get(opts, :plans)
    if path, do: File.write!(path, "")

    Enum.each(backends, fn backend ->
      with_database(backend, fn repo -> run_backend(repo, backend, runs, path) end)
    end)
  end

  defp with_database(:sqlite, run) do
    {:ok, _} = SqliteRepo.start_link(database: ":memory:", pool_size: 1, telemetry_prefix: [:roost, :bench], log: false)

    try do
      run.(SqliteRepo)
    after
      SqliteRepo.stop()
    end
  end

  defp with_database(:postgres, run) do
    config = [
      database: "roost_bench_aggregate_#{System.pid()}",
      socket_dir: @socket_dir,
      username: System.get_env("ROOST_PG_USER", System.get_env("USER")),
      pool_size: 1,
      telemetry_prefix: [:roost, :bench],
      log: false
    ]

    :ok = Ecto.Adapters.Postgres.storage_up(config)

    try do
      {:ok, _} = PgRepo.start_link(config)

      try do
        run.(PgRepo)
      after
        PgRepo.stop()
      end
    after
      :ok = Ecto.Adapters.Postgres.storage_down(config)
    end
  end

  defp run_backend(repo, backend, runs, path) do
    :ok = :telemetry.attach(__MODULE__, @capture_event, &__MODULE__.capture/4, self())

    try do
      version = query!(repo, version_sql(backend)).rows
      IO.puts(inspect({backend, version}))

      IO.puts(
        "backend\tprofile\tcase\tshape\trows\tchild_references\tmedian_ms\tmin_ms\tmax_ms\tpg_explain_median_ms\tpg_shared_hits"
      )

      for profile <- [:uniform, :skewed] do
        seed!(repo, profile)
        verify_edges!(repo, backend)

        for spec <- scenarios() do
          {queries, rows} = verified_queries!(repo, backend, spec)
          timings = time_queries(repo, backend, queries, runs)

          for {name, {sql, params}} <- queries do
            {ms, min, max} = summary(Map.fetch!(timings, name))
            {plan, server_ms, hits} = explain(repo, backend, {sql, params})

            if path do
              File.write!(
                path,
                [
                  "\n=== #{backend} #{profile} #{spec.name} #{name} ===\n",
                  sql,
                  "\n",
                  inspect(params),
                  "\n",
                  plan,
                  "\n"
                ],
                [:append]
              )
            end

            refs = length(Regex.scan(~r/(?:"bench_children"|\bbench_children\b)/, sql))

            IO.puts(
              Enum.join([backend, profile, spec.name, name, length(rows), refs, ms, min, max, server_ms, hits], "\t")
            )
          end
        end
      end
    after
      :telemetry.detach(__MODULE__)
    end
  end

  defp version_sql(:sqlite), do: "SELECT sqlite_version()"
  defp version_sql(:postgres), do: "SELECT version()"

  defp seed!(repo, profile) do
    query!(repo, "DROP TABLE IF EXISTS bench_children")
    query!(repo, "DROP TABLE IF EXISTS bench_parents")

    query!(repo, """
    CREATE TABLE bench_parents (
      id integer PRIMARY KEY, tenant_id integer NOT NULL, sort_key integer NOT NULL, active boolean NOT NULL
    )
    """)

    query!(repo, """
    CREATE TABLE bench_children (
      id integer PRIMARY KEY, tenant_id integer NOT NULL, parent_id integer NOT NULL,
      public boolean NOT NULL, shown boolean NOT NULL, billable boolean NOT NULL, cost integer
    )
    """)

    query!(repo, """
    WITH RECURSIVE series(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM series WHERE n < 10007)
    INSERT INTO bench_parents
    SELECT n, CASE WHEN n = 10007 THEN 2 ELSE 1 END, n, n <> 10006 FROM series
    """)

    query!(repo, """
    WITH RECURSIVE series(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM series WHERE n < 99984)
    INSERT INTO bench_children
    SELECT n, 1, #{owner(profile)}, n % 5 <> 0, n % 19 <> 0, n % 7 <> 0,
           CASE WHEN n % 13 <> 0 THEN n % 100 END
    FROM series
    """)

    query!(repo, """
    INSERT INTO bench_children VALUES
      (99985, 1, 10002, TRUE, TRUE, TRUE, NULL),
      (99986, 1, 10002, TRUE, TRUE, TRUE, NULL),
      (99987, 1, 10003, TRUE, TRUE, TRUE, 20),
      (99988, 1, 10003, TRUE, FALSE, TRUE, 2),
      (99989, 1, 10003, FALSE, FALSE, TRUE, -7),
      (99990, 2, 10003, TRUE, TRUE, TRUE, -100),
      (99991, 1, 10003, TRUE, FALSE, FALSE, -99),
      (99992, 1, 10004, TRUE, TRUE, TRUE, 9),
      (99993, 1, 10004, FALSE, FALSE, TRUE, -4),
      (99994, 1, 10004, TRUE, FALSE, FALSE, -99),
      (99995, 2, 10004, TRUE, TRUE, TRUE, -80),
      (99996, 1, 10005, TRUE, FALSE, TRUE, NULL),
      (99997, 1, 10006, TRUE, TRUE, TRUE, 10),
      (99998, 1, 10006, TRUE, TRUE, TRUE, 10),
      (99999, 1, 10006, TRUE, TRUE, TRUE, 10),
      (100000, 2, 10007, TRUE, TRUE, TRUE, 100)
    """)

    query!(repo, "CREATE INDEX bench_parent_sort ON bench_parents (tenant_id, sort_key, id)")
    query!(repo, "CREATE INDEX bench_child_parent ON bench_children (tenant_id, parent_id)")
    query!(repo, "ANALYZE bench_parents")
    query!(repo, "ANALYZE bench_children")

    assert_equal!(100_000, query!(repo, "SELECT COUNT(*) FROM bench_children").rows |> hd() |> hd(), "child count")
  end

  # Use the same total row count and about 60% of children on the first 1% of parents in the skewed profile.
  # Multiplier and stride vary which flags a parent sees across its children.
  defp owner(:uniform), do: "1 + ((n * 391 + (n / 10000) * 17) % 10000)"

  defp owner(:skewed) do
    "CASE WHEN n <= 60000 THEN 1 + ((n * 39 + (n / 100) * 17) % 100) " <>
      "ELSE 101 + ((n * 391 + (n / 9900) * 17) % 9900) END"
  end

  defp scenarios do
    [
      read(:page_count, fields: [:billable_count], order: :sort_key, limit: 20),
      read(:page_multi, order: :sort_key, limit: 20),
      read(:page_offset, order: :sort_key, limit: 20, offset: 9000),
      read(:page_cold, filters: [{:sort_key, :>, 100}], order: :sort_key, limit: 20),
      read(:page_by_count, order: :billable_count, limit: 20),
      read(:selective_1pct, filters: [{:sort_key, :<=, 100}], order: :sort_key),
      read(:selective_25pct, filters: [{:sort_key, :<=, 2500}], order: :sort_key),
      read(:selective_repeat, filters: [{:sort_key, :<=, 100}, {:billable_count, :>=, 7}], order: :billable_count),
      read(:one_hot, filters: [{:id, :==, 1}]),
      read(:one_cold, filters: [{:id, :==, 501}]),
      %{name: :ability_hot, ability_id: 1},
      %{name: :ability_cold, ability_id: 501},
      read(:report_count, fields: [:billable_count], order: :sort_key),
      read(:report_multi, order: :sort_key)
    ]
  end

  defp read(name, opts) do
    %{name: name, fields: @fields, order: nil, filters: [], limit: nil, offset: nil}
    |> Map.merge(Map.new(opts))
  end

  defp verify_edges!(repo, backend) do
    spec = read(:edge_reads, filters: [{:id, :>, 10000}], order: :minimum_cost)
    {_, rows} = verified_queries!(repo, backend, spec)

    assert_equal!(
      [
        [10004, 1, 10004, true, 1, 9, 9],
        [10001, 1, 10001, true, 0, 0, nil],
        [10002, 1, 10002, true, 2, 0, nil],
        [10003, 1, 10003, true, 2, nil, nil],
        [10005, 1, 10005, true, 1, nil, nil]
      ],
      rows,
      "edge reads in null-last minimum order"
    )

    for {id, allowed?} <- [{10001, false}, {10002, false}, {10003, true}, {10004, false}, {10006, true}, {10007, false}] do
      {_, rows} = verified_queries!(repo, backend, %{name: :edge_ability, ability_id: id})
      assert_equal!(allowed?, rows != [], "edge ability #{id}")
    end
  end

  defp verified_queries!(repo, backend, spec) do
    {expected, grouped} = capture_query!(repo, spec)
    alternatives = [:correlated, :fused_grouped] ++ if(backend == :postgres, do: [:lateral], else: [])
    queries = [{:roost, grouped} | Enum.map(alternatives, &{&1, {alternative_sql(&1, spec), []}})]

    for {name, {sql, params}} <- queries do
      rows = normalize_rows(query!(repo, sql, params, backend).rows, spec)
      assert_equal!(expected, rows, "#{backend} #{spec.name} #{name}")
    end

    {queries, expected}
  end

  defp capture_query!(repo, %{ability_id: id}) do
    {allowed?, query} =
      capture_query!(repo, fn -> Roost.can?(repo, @scope, Parent, :escalate, id) end, :ability)

    {if(allowed?, do: [[1]], else: []), query}
  end

  defp capture_query!(repo, spec) do
    order_by =
      case spec.order do
        nil -> []
        :sort_key -> [:sort_key, :id]
        :billable_count -> [desc: :billable_count, asc: :id]
        :minimum_cost -> [desc_nulls_last: :minimum_cost, asc: :id]
      end

    filters = for {field, op, value} <- spec.filters, do: {:op, op, [{:ref, [], field}, {:lit, value}]}
    opts = [where: filters, order_by: order_by, load: spec.fields, limit: spec.limit, offset: spec.offset]
    {rows, query} = capture_query!(repo, fn -> Roost.all(repo, @scope, Parent, opts) end, :read)

    rows =
      Enum.map(rows, fn row -> Enum.map([:id, :tenant_id, :sort_key, :active | spec.fields], &Map.fetch!(row, &1)) end)

    {rows, query}
  end

  defp capture_query!(repo, run, kind) do
    # Attached only during the benchmark. The handler matches the exact repo and protected parent source.
    Process.put({__MODULE__, :capture}, repo)
    result = run.()
    Process.delete({__MODULE__, :capture})

    query =
      receive do
        {__MODULE__, sql, params} -> {sql, params}
      after
        0 -> raise "no SQL captured for #{kind}"
      end

    receive do
      {__MODULE__, _, _} -> raise "more than one SQL query captured for #{kind}"
    after
      0 -> {result, query}
    end
  end

  def capture(_event, _measurements, metadata, pid) do
    if metadata.repo == Process.get({__MODULE__, :capture}) and metadata.source == "bench_parents" do
      send(pid, {__MODULE__, metadata.query, metadata.params})
    end
  end

  defp alternative_sql(shape, %{ability_id: id}) do
    {aggregates, join} = aggregate_sql(shape, [:billable_count, :sum_cost], :trusted)

    "SELECT TRUE FROM bench_parents p #{join} WHERE p.tenant_id = 1 AND p.id = #{id} " <>
      "AND #{aggregates.billable_count} >= 3 AND #{aggregates.sum_cost} > 0 LIMIT 1"
  end

  defp alternative_sql(shape, spec) do
    {aggregates, join} = aggregate_sql(shape, spec.fields, :scoped)
    projected = Enum.map_join(spec.fields, ", ", &"#{Map.fetch!(aggregates, &1)} AS #{&1}")

    predicates =
      Enum.map_join(spec.filters, "", fn {field, op, value} ->
        column = Map.get(aggregates, field, "p.#{field}")
        sql_op = if op == :==, do: "=", else: to_string(op)
        " AND #{column} #{sql_op} #{value}"
      end)

    order =
      case spec.order do
        nil -> ""
        :sort_key -> " ORDER BY p.sort_key, p.id"
        :billable_count -> " ORDER BY billable_count DESC, p.id"
        :minimum_cost -> " ORDER BY minimum_cost DESC NULLS LAST, p.id"
      end

    offset = if spec.offset, do: " OFFSET #{spec.offset}", else: ""
    limit = if spec.limit, do: " LIMIT #{spec.limit}", else: ""

    "SELECT p.id, p.tenant_id, p.sort_key, p.active, #{projected} FROM bench_parents p #{join} " <>
      "WHERE p.tenant_id = 1 AND p.active#{predicates}#{order}#{limit}#{offset}"
  end

  defp aggregate_sql(:correlated, fields, mode) do
    expressions =
      Map.new(fields, fn field ->
        value = aggregate_value(field, mode)
        sql = "(SELECT #{value} FROM bench_children c WHERE #{child_filter(mode)} AND c.parent_id = p.id)"
        {field, sql}
      end)

    {expressions, ""}
  end

  defp aggregate_sql(shape, fields, mode) when shape in [:lateral, :fused_grouped] do
    projected = Enum.map_join(fields, ", ", &"#{aggregate_value(&1, mode)} AS #{&1}")
    child = "FROM bench_children c WHERE #{child_filter(mode)}"

    join =
      case shape do
        :lateral ->
          "LEFT JOIN LATERAL (SELECT #{projected} #{child} AND c.parent_id = p.id) a ON TRUE"

        :fused_grouped ->
          "LEFT JOIN (SELECT c.parent_id, #{projected} #{child} GROUP BY c.parent_id) a ON a.parent_id = p.id"
      end

    expressions =
      Map.new(fields, fn
        :billable_count -> {:billable_count, "COALESCE(a.billable_count, 0)"}
        :sum_cost when mode == :trusted -> {:sum_cost, "COALESCE(a.sum_cost, 0)"}
        field -> {field, "a.#{field}"}
      end)

    # A missing group and a masked group both make a scoped sum column NULL inside the grouped
    # control. Coalesce only when the joined key is absent.
    expressions =
      if shape == :fused_grouped and mode == :scoped and :sum_cost in fields do
        Map.put(expressions, :sum_cost, "CASE WHEN a.parent_id IS NULL THEN 0 ELSE a.sum_cost END")
      else
        expressions
      end

    {expressions, join}
  end

  defp child_filter(:scoped), do: "c.tenant_id = 1 AND c.public AND c.billable"
  defp child_filter(:trusted), do: "c.tenant_id = 1 AND c.billable"

  defp aggregate_value(:billable_count, _), do: "COUNT(*)"

  defp aggregate_value(field, mode) do
    value = if field == :sum_cost, do: "COALESCE(SUM(c.cost), 0)", else: "MIN(c.cost)"

    if mode == :scoped do
      "CASE WHEN MAX(CASE WHEN c.shown THEN 0 ELSE 1 END) = 1 THEN NULL ELSE #{value} END"
    else
      value
    end
  end

  defp normalize_rows([[true]], %{ability_id: _}), do: [[1]]
  defp normalize_rows(rows, %{ability_id: _}), do: rows

  defp normalize_rows(rows, _spec) do
    for [id, tenant_id, sort_key, active | derived] <- rows do
      [id, tenant_id, sort_key, active in [true, 1] | derived]
    end
  end

  defp time_queries(repo, backend, queries, runs) do
    variants = length(queries)

    for round <- 0..(@warmups + runs - 1), reduce: %{} do
      timings ->
        {earlier, later} = Enum.split(queries, rem(round, variants))

        Enum.reduce(later ++ earlier, timings, fn {name, {sql, params}}, acc ->
          {ns, _} = :timer.tc(fn -> query!(repo, sql, params, backend) end, :nanosecond)

          if round < @warmups do
            acc
          else
            Map.update(acc, name, [ns], &[ns | &1])
          end
        end)
    end
  end

  defp explain(repo, :sqlite, {sql, params}) do
    plan = query!(repo, "EXPLAIN QUERY PLAN #{sql}", params).rows
    {Enum.map_join(plan, "\n", &inspect/1), "", ""}
  end

  defp explain(repo, :postgres, {sql, params}) do
    results =
      for _ <- 1..5 do
        %{rows: rows} = query!(repo, "EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, SETTINGS ON) #{sql}", params, :postgres)
        plan = Enum.map_join(rows, "\n", &hd/1)
        [_, ms] = Regex.run(~r/Execution Time: ([0-9.]+) ms/, plan)

        execution_plan =
          rows
          |> Enum.map(&hd/1)
          |> Enum.take_while(&(not String.starts_with?(&1, "Planning")))
          |> Enum.join("\n")

        hits =
          case Regex.run(~r/^  Buffers: shared hit=(\d+)/m, execution_plan) do
            [_, hits] -> hits
            nil -> "0"
          end

        {String.to_float(ms), plan, hits}
      end

    {ms, plan, hits} = results |> Enum.sort_by(&elem(&1, 0)) |> Enum.at(2)
    {plan, ms, hits}
  end

  defp summary(samples) do
    sorted = Enum.sort(samples)
    {milliseconds(Enum.at(sorted, div(length(sorted), 2))), milliseconds(hd(sorted)), milliseconds(List.last(sorted))}
  end

  defp milliseconds(ns), do: :erlang.float_to_binary(ns / 1_000_000, decimals: 3)

  defp query!(repo, sql, params \\ [], backend \\ :sqlite) do
    opts = [log: false, timeout: 60_000] ++ if(backend == :postgres, do: [prepare: :unnamed], else: [])
    SQL.query!(repo, sql, params, opts)
  end

  defp assert_equal!(expected, actual, label) do
    unless expected == actual do
      detail =
        case {expected, actual} do
          {a, b} when is_list(a) and is_list(b) ->
            "counts #{length(a)} vs #{length(b)}; first mismatch #{inspect(Enum.find(Enum.zip(a, b), fn {x, y} -> x != y end))}"

          _ ->
            "#{inspect(expected)} != #{inspect(actual)}"
        end

      raise "#{label}: #{detail}"
    end
  end
end

Roost.AggregateBench.run!(System.argv())
