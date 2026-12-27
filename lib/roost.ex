defmodule Roost do
  @moduledoc """
  The kernel: scoped reads, guarded writes and the pieces a domain is built from.

  Every function takes a scope. A call that takes a scope applies the tenant and the rules; a
  plain `Repo` call does exactly what Ecto does. Most applications call these through a
  `Roost.Domain` rather than directly.
  """
  import Ecto.Query, except: [update: 2, update: 3]
  alias Roost.Compiler, as: C
  alias Roost.{Expr, Options, Scope}

  # The root binding of every query Roost builds. Strict mode recognizes sealed queries by it.
  @root :roost
  @doc false
  def root, do: @root

  # ---------------------------------------------------------------------- reads

  @doc """
  The rows of `schema` this scope may read, as an Ecto.Query to build on.

  It is sealed: the restricted, masked query is a subquery. Code that composes with it can narrow
  it, join to it and aggregate over it, but cannot widen it (`or_where: true`) or read a hidden
  column. Whatever else that code joins is its own, trusted, choice.

  `where:` applies a scoped expression or a list of them inside the seal.
  `load:` makes derived fields columns of the sealed query. Load `can` and relationships through a
  domain read.
  Compose ordering, limits and offsets with Ecto on the returned query. To start from
  a named list read, pass it `only: :query`. It uses this same seal and keeps its own
  ability, filter, limit and offset.

  `lock: "FOR UPDATE"` locks the rows the composed query selects (PostgreSQL). Use it instead of
  Ecto's `lock:` around the query when the read rule, a mask or `where:` may follow a relationship:
  that is an outer join, which PostgreSQL in general refuses to lock. With this option those tests
  are subqueries, so only rows of `schema` are locked. A `load:` or `where:` that still needs a join
  raises `ArgumentError`. Rows of whatever you join around the query are locked too. The string goes
  into the SQL as it is: never build it from user input.
  """
  def query(scope, schema, opts \\ []) do
    Scope.once(scope, fn scope ->
      Options.call!(:query, opts)
      lock = opts[:lock]

      unless is_nil(lock) or is_binary(lock),
        do: raise(ArgumentError, "lock: takes a string such as \"FOR UPDATE\", got: #{inspect(lock)}")

      build_read(scope, schema, [only: :query] ++ opts, :read, nil, Roost.Query.merge_loads(schema, opts[:load]))
    end)
  end

  defp ctx(scope, schema), do: %C{schema: schema, as: @root, scope: scope, mode: :scoped}

  defp restricted(scope, schema, ability, opts \\ []),
    do: from(x in schema, as: ^@root) |> C.restrict(schema, @root, scope, ability, opts)

  @doc false
  # The query behind all/4 (unsealed unless only: :query): where:, order_by:, load:, limit: and offset: compiled from
  # expressions. Internal and trusted; exported so the SQL can be printed. The ability is an argument and
  # not an option: a domain passes its callers' options on, and none of them may choose the rule.
  def build(scope, schema, opts \\ [], ability \\ :read), do: elem(build(scope, schema, opts, ability, nil), 0)

  defp build(scope, schema, opts, ability, cursor) do
    Options.call!(:read, opts)
    loads = Roost.Query.merge_loads(schema, opts[:load])
    only = opts[:only] && Options.asked(schema, opts[:only])
    query = build_read(Scope.prepare(scope), schema, Keyword.put(opts, :only, only), ability, cursor, loads)
    {query, loads, only}
  end

  defp build_read(scope, schema, opts, ability, cursor, loads) do
    single =
      Enum.any?(List.wrap(opts[:where]), fn
        {:op, :==, [{:ref, [], key}, {:lit, _}]} -> schema.__schema__(:primary_key) == [key]
        _ -> false
      end)

    # A lock needs the row's own table alone in FROM, so what follows a relationship becomes EXISTS, as in a write.
    locked? = opts[:lock] != nil
    c = %{ctx(scope, schema) | correlate: single or locked?, dml: locked?}

    q =
      scope
      |> restricted(schema, ability, correlate: single or locked?, dml: locked?)
      |> filter_rows(c, opts[:where], if(cursor, do: :page, else: :read))
      |> filter_rows(c, cursor, :cursor)

    q =
      Enum.reduce(Roost.Query.order(opts[:order_by]), q, fn {dir, e}, q ->
        # The checker still verifies a folded key. It cannot separate any rows.
        case C.value(q, c, e, if(cursor, do: :page_order, else: :order)) do
          {q, {:const, _}} -> q
          {q, {:dyn, d, _}} -> order_by(q, ^[{dir, d}])
        end
      end)

    # SQLite requires LIMIT before OFFSET. Both adapters take a signed
    # 64-bit limit, so the largest such count leaves the slice unbounded.
    count = opts[:limit] || (opts[:offset] && 9_223_372_036_854_775_807)
    q = if count, do: limit(q, ^count), else: q
    q = if opts[:offset], do: offset(q, ^opts[:offset]), else: q

    # Any join keeps the existing plan. PostgreSQL can also probe skipped rows,
    # so count them against the 100 parents plus one row of cursor lookahead.
    short? = opts[:limit] in 1..101 and (opts[:offset] || 0) <= 101 - opts[:limit]
    c = if q.joins == [] and short?, do: %{c | correlate: true}, else: c

    case opts[:only] do
      :query -> seal(q, c, loads)
      nil -> Enum.reduce(loads, hide(q, c), &load(&2, c, &1, :open))
      {:one, f} -> select_only(q, c, [f])
      {:fields, fields} -> select_only(q, c, fields)
      # Repo.aggregate/3 wraps a limited query. Keep whole rows out of that subquery.
      :count -> select(q, %{one: 1})
      :any? -> q
    end
    |> locked(opts[:lock])
  end

  # Both Roost.query/3 and a named read end here. The caller's Ecto query
  # starts outside every restriction, field mask and slice of the source.
  defp seal(q, c, loads) do
    inner = Enum.reduce(loads, hide(q, c), &load(&2, c, &1, :sealed))

    if c.dml && inner.joins != [],
      do: raise(ArgumentError, "lock: cannot be combined with a load: or where: value that needs a join")

    from(x in subquery(inner))
  end

  defp locked(q, nil), do: q
  defp locked(q, sql) when is_binary(sql), do: %{q | lock: sql}

  defp locked(%{joins: [_ | _]}, _),
    do: raise(ArgumentError, "lock: cannot be combined with an order or a field that needs another table")

  defp locked(q, true), do: lock(q, "FOR UPDATE")
  defp locked(q, :skip_locked), do: lock(q, "FOR UPDATE SKIP LOCKED")

  # A lock that would hold nothing is a mistake that shows only when two callers meet.
  defp lockable!(_repo, nil), do: :ok

  defp lockable!(repo, _lock) do
    if repo.__adapter__() != Ecto.Adapters.Postgres,
      do: raise(ArgumentError, "lock: needs PostgreSQL; #{inspect(repo.__adapter__())} locks no rows")

    unless repo.in_transaction?(),
      do: raise(ArgumentError, "lock: holds until the transaction ends, and none is open; read inside transact/1")
  end

  # The columns and derived fields that were asked for, each masked as in a whole row.
  defp select_only(q, c, fields) do
    {q, selected} =
      Enum.reduce(fields, {q, %{}}, fn f, {q, selected} ->
        {q, v} =
          if d = Roost.Schema.derived(c.schema, f) do
            {q, v} = C.value(q, c, {:ref, [], f})
            {q, typed(v, d.type)}
          else
            case C.visible(q, c, f) do
              {q, true} -> {q, dynamic([], field(as(^@root), ^f))}
              {q, v} -> {q, typed(v, c.schema.__schema__(:type, f))}
            end
          end

        {q, Map.put(selected, f, v)}
      end)

    select(q, ^selected)
  end

  defp filter_rows(query, c, filters, use) do
    Enum.reduce(List.wrap(filters), query, fn filter, q ->
      # Bind only the operation's condition. Caller filters, masks, orders and
      # loads cannot accidentally capture an argument of the same name.
      {c, e} =
        case filter do
          {%Roost.Operation{kind: :read} = op, args} -> {%{c | specs: op.args, args: args}, op.where}
          e -> {c, e}
        end

      {q, d} = C.pred(q, c, e, use)
      C.where_(q, d)
    end)
  end

  @doc """
  Runs a scoped read. Options: `where:`, `order_by:`, `load:`, `limit:`, `offset:`, `only:`, `lock:`. `ability` is the
  rule that says which rows, as `ability:` of a declared read does. `only:` answers without rows and `lock:` locks
  them, as in `Roost.Domain`. With `only: :query` the result is a sealed Ecto source for the
  caller to run. The scope and argument values are bound when it is built.
  """
  def all(repo, scope, schema, opts \\ [], ability \\ :read) do
    Scope.once(scope, &read(repo, &1, schema, opts, ability, nil))
  end

  defp read(repo, scope, schema, opts, ability, cursor) do
    lockable!(repo, opts[:lock])
    {query, loads, only} = build(scope, schema, opts, ability, cursor)

    case only do
      :query -> query
      nil -> query |> repo.all(roost: true) |> finish(scope, schema, loads)
      :count -> repo.aggregate(query, :count, roost: true)
      :any? -> opts[:limit] != 0 and repo.exists?(query, roost: true)
      {:one, f} -> for row <- repo.all(query, roost: true), do: Map.fetch!(row, f)
      {:fields, _} -> repo.all(query, roost: true)
    end
  end

  @doc """
  Runs a scoped read of one row by a field. `{:ok, row}` or `{:error, :not_found}`. A key that
  does not cast to the field's type, or that is or casts to `nil`, is `{:error, :not_found}`.
  Options: `where:`, `load:`, `only:` and `lock:`. `ability` is as in `all/5`.
  """
  def get_by(repo, scope, schema, field, value, opts \\ [], ability \\ :read) do
    Options.call!(:key_read, opts)

    case key(schema, field, value) do
      {:ok, value} ->
        where = [{:op, :==, [{:ref, [], field}, {:lit, value}]} | List.wrap(opts[:where])]

        case all(repo, scope, schema, Keyword.merge(opts, where: where, limit: 2), ability) do
          [row] -> {:ok, row}
          [] -> {:error, :not_found}
          [_, _] -> raise ArgumentError, "more than one #{inspect(schema)} has #{field} == #{inspect(value)}"
        end

      :error ->
        {:error, :not_found}
    end
  end

  @doc false
  # The one key rule of every read by a field and every write target: the key casts to the
  # field's type and is not nil.
  def key(schema, field, value) do
    type = schema.__schema__(:type, field) || schema.__schema__(:virtual_type, field)

    Roost.Check.key!(type, "#{inspect(schema)}.#{field}")

    Roost.Check.cast_external(type, value)
  end

  # A mask must not add a column Ecto omits from the struct. Explicit
  # projections and conditions still consult every mask through C.visible.
  defp masks(schema) do
    for {name, _} <- schema.__roost__(:hidden), name in schema.__schema__(:query_fields), do: name
  end

  # Hidden columns are replaced in the SELECT itself, so the struct never holds the real value.
  defp hide(q, c) do
    Enum.reduce(masks(c.schema), q, fn name, q ->
      case C.visible(q, c, name) do
        {q, true} -> q
        {q, v} -> select_merge(q, ^%{name => typed(v, c.schema.__schema__(:type, name))})
      end
    end)
  end

  # can: [:close] -> %{close: true | false} for every row, from the write's rule; an operation
  # can add its precondition as can: [close: where_expr]. A domain passes {name, ability, where}
  # so the answer is keyed by the operation while the rule is the ability's.
  defp load(_q, _c, {:can, _}, :sealed),
    do: raise(ArgumentError, "Roost.query/3 loads derived fields, not can; load it through a domain read")

  defp load(q, c, {:can, abilities}, _mode) do
    {q, can} =
      Enum.reduce(List.wrap(abilities), {q, %{}}, fn item, {q, can} ->
        {key, ability, where} =
          case item do
            a when is_atom(a) -> {a, a, nil}
            {a, where} -> {a, a, where}
            {_key, _ability, _where} = spec -> spec
          end

        rule = C.policy(c.schema, ability, c.scope)
        e = if where, do: {:op, :and, [rule, where]}, else: rule
        {q, v} = C.value(q, %{c | mode: :trusted}, e, :rule)
        # Typed, or SQLite answers 0 and 1, and 0 is true in Elixir.
        {q, Map.put(can, key, dynamic([], type(^C.dyn(v, :boolean), :boolean)))}
      end)

    select_merge(q, ^%{can: can})
  end

  defp load(q, c, {name, nested}, mode) do
    case Roost.Schema.derived(c.schema, name) do
      nil when mode == :sealed ->
        raise ArgumentError, "Roost.query/3 loads derived fields, not the relationship #{name}"

      nil ->
        child = build_read(c.scope, nested.schema, Roost.Query.to_opts(nested), :read, nil, nested.load)
        preload(q, ^[{name, child}])

      %{with: nil} = d ->
        {q, v} = C.value(q, c, {:call, name, nested})
        select_merge(q, ^%{name => typed(v, d.type)})

      d when mode == :sealed ->
        raise ArgumentError, "#{d.name} is computed in Elixir, so it cannot be a column of Roost.query/3"

      d ->
        Roost.Schema.derive_args!(d, nested, "load")
        q
    end
  end

  # Ecto loads a computed value, such as the CASE of a mask, by the type it is told: an enum would stay text.
  defp typed(v, type), do: dynamic([], type(^C.dyn(v, type), ^type))

  # Walk the same merged request that produced the SQL, once per requested field.
  defp finish(rows, scope, schema, loads) when is_list(rows), do: Enum.map(rows, &finish(&1, scope, schema, loads))
  defp finish(nil, _scope, _schema, _loads), do: nil
  defp finish(%Ecto.Association.NotLoaded{} = r, _scope, _schema, _loads), do: r

  defp finish(row, scope, schema, loads) do
    Enum.reduce(loads, row, fn
      {:can, _}, row ->
        row

      {name, %Roost.Query{} = query}, row ->
        Map.update!(row, name, &finish(&1, scope, query.schema, query.load))

      {name, _args}, row ->
        if fun = Roost.Schema.derived(schema, name).with, do: Map.put(row, name, fun.(row, scope)), else: row
    end)
  end

  @doc """
  Loads more onto records already read: derived fields, relationships and `can`, read again
  through the same rules. A record the scope can no longer read is returned unchanged.

  Each call is a new read. It replaces only the requested fields and does not
  remember earlier arguments. To refresh a badge with the same threshold as
  its dependency, request both together: `[:badge, overloaded?: [max_open: 3]]`.

  A load needs a schema with one primary key. An empty load skips the query.
  Otherwise every record needs a non-nil key.
  """
  def load(_repo, _scope, _schema, [], _loads), do: []

  def load(_repo, _scope, schema, records, loads) when loads in [nil, []] do
    Roost.Schema.primary_key!(schema, "a load")
    records
  end

  def load(repo, scope, schema, records, loads) when is_list(records) do
    pk = Roost.Schema.primary_key!(schema, "a load")
    ids = Enum.map(records, &Map.fetch!(&1, pk))
    if nil in ids, do: raise(ArgumentError, "load needs a primary key on every #{inspect(schema)} record")
    fresh = repo |> all(scope, schema, where: in_ids(pk, ids), load: loads) |> Map.new(&{Map.fetch!(&1, pk), &1})

    keys =
      Enum.map(List.wrap(loads), fn
        {name, _} -> name
        name -> name
      end)

    Enum.map(records, fn r ->
      case Map.fetch(fresh, Map.fetch!(r, pk)) do
        {:ok, f} -> Map.merge(r, f |> Map.take(keys) |> keep_can(r))
        :error -> r
      end
    end)
  end

  def load(repo, scope, schema, record, loads), do: hd(load(repo, scope, schema, [record], loads))

  # Answers already on the record stay, beside the new ones.
  defp keep_can(%{can: new} = loaded, %{can: old}) when is_map(old) and not is_struct(old),
    do: %{loaded | can: Map.merge(old, new)}

  defp keep_can(loaded, _record), do: loaded

  defp ids_are(schema, ids) do
    case {schema.__schema__(:primary_key), ids} do
      {[pk], ids} -> in_ids(pk, ids)
      {_, [id]} -> for {f, v} <- id, do: {:op, :==, [{:ref, [], f}, {:lit, v}]}
    end
  end

  defp in_ids(pk, [id]), do: {:op, :==, [{:ref, [], pk}, {:lit, id}]}
  defp in_ids(pk, ids), do: {:op, :in, [{:ref, [], pk}, {:lit, ids}]}

  @doc "Whether the scope may perform `ability` (and its precondition `where`) on one row."
  def can?(repo, scope, schema, ability, record_or_id, where \\ nil) do
    Scope.once(scope, fn scope ->
      pk = Roost.Schema.primary_key!(schema, "can?")

      case key(schema, pk, id_of(schema, record_or_id)) do
        {:ok, id} ->
          c = %C{schema: schema, as: @root, scope: scope, mode: :trusted, correlate: true}

          q =
            scope
            |> restricted(schema, ability, correlate: true)
            |> where([x], field(x, ^pk) == ^id)

          {q, d} = C.pred(q, c, Expr.conjoin(where))
          repo.exists?(C.where_(q, d), roost: true)

        :error ->
          false
      end
    end)
  end

  @doc """
  Why the scope may or may not run `operation` of `domain` on one row, as a `Roost.Explanation`:
  which permits matched, which forbids fired, whether the precondition held, and for a
  `defoperation ..., on:` the gate.

  `operation` is a `read`, an `update`, `delete` or `transition`, or a `defoperation ..., on:`.
  The row is identified by primary key, or by a struct; a key that does not cast, or is `nil`,
  gives `exists?: false`. Roost casts `args` as declared and applies expression limits to
  arguments in `where:`. Invalid arguments return `{:error, %Ecto.Changeset{}}`. A `create`, a `defoperation`
  without `on:` and an unknown operation raise `ArgumentError`.

  For a write, `explain` evaluates the gate, the ability rule and the declared `where:`
  with the cast arguments. It skips `validate:` callbacks, which can change arguments
  during a write. Eligibility alone cannot predict whether a write will succeed.
  Unless that `where:` reads `arg.`, `allowed?` is what `can?/3` answers. A read is
  explained with the read's own rule, its declared `where:` compiled as the read compiles it
  (masked fields read as `nil`) and, for `by:`, whether the lookup field is visible. It says
  whether the row is eligible for the read, not what options, a `limit:` or pagination would
  return.

  One SQL statement, trusted. `explain` reveals facts about rows the scope may be unable to
  read: use it in development and tests, and never return its result to a caller.
  """
  def explain(domain, scope, operation, record_or_id, args \\ %{}),
    do: Roost.Explanation.explain(domain, scope, operation, record_or_id, args)

  # ----------------------------------------------------------------- pagination

  @doc """
  A keyset page needs one primary key. Pass `page: [limit: 20, after: cursor]` with the other
  read options. Roost appends the key to the `order_by:` fields as a tiebreak. Rows whose
  sort field is nil are paged too, where the database sorts them. Returns a `Roost.Page`; its
  `after` is the cursor of the next page, or nil. `limit:` and `offset:` beside `page:` raise. `ability` is as
  in `all/5`.
  """
  def page(repo, scope, schema, opts, ability \\ :read) do
    Options.call!(:paged_read, opts)
    {page, opts} = Keyword.pop(opts, :page, [])
    Options.call!(:page, page)
    limit = page[:limit]

    for key <- [:limit, :offset],
        opts[key] != nil,
        do: raise(ArgumentError, "#{key}: does not combine with page:, which has its own limit: and after:")

    unless is_integer(limit) and limit > 0,
      do: raise(ArgumentError, "page: needs limit: with a positive integer, got: #{inspect(limit)}")

    pk = Roost.Schema.primary_key!(schema, "a page")

    order =
      opts[:order_by]
      |> List.wrap()
      |> Enum.map(fn
        {dir, f} when is_atom(f) -> {dir, f}
        f when is_atom(f) -> {:asc, f}
        other -> raise ArgumentError, "a paged read sorts by field names, got #{inspect(other)}"
      end)

    order = if List.keymember?(order, pk, 1), do: order, else: order ++ [asc: pk]

    for {_, f} <- order, do: Roost.Schema.query_field!(schema, f, "a page cursor")

    derived_keys =
      for {_, f} <- order, d = Roost.Schema.derived(schema, f) do
        if d.with, do: raise(ArgumentError, "#{f} is computed in Elixir, so a read cannot sort by it")
        f
      end

    loads = List.wrap(opts[:load])

    for {name, args} <- loads, name in derived_keys, args != [] do
      raise ArgumentError, "cannot load #{name} with arguments while paging by its default value"
    end

    loads = loads ++ (derived_keys -- loads)

    keyset =
      if cursor = page[:after], do: [keyset(repo, pk, order, Roost.Page.decode!(schema, order, cursor))], else: []

    opts = Keyword.merge(opts, order_by: order, load: loads, limit: limit + 1)
    rows = Scope.once(scope, &read(repo, &1, schema, opts, ability, keyset))

    {entries, rest} = Enum.split(rows, limit)
    next = if rest != [], do: Roost.Page.encode(order, List.last(entries))
    %Roost.Page{entries: entries, after: next, more?: rest != []}
  end

  # (a > x) or (a == x and b > y) or ...
  defp keyset(repo, pk, order, values) do
    pairs = Enum.zip(order, values)

    pairs
    |> Enum.with_index()
    |> Enum.map(fn {{{dir, f}, v}, i} ->
      later = if f == pk, do: past(dir, f, v), else: later(nulls_first?(repo, dir), dir, f, v)

      pairs
      |> Enum.take(i)
      |> Enum.reduce(later, fn {{_, g}, w}, acc -> {:op, :and, [same(g, w), acc]} end)
    end)
    |> Enum.reduce(&{:op, :or, [&2, &1]})
  end

  # Rows that sort after the value v of field f. Comparisons are two-valued, so a nil on either
  # side needs its own test or those rows would silently leave the listing.
  defp later(true = _nulls_first, _dir, f, nil), do: {:op, :not, [same(f, nil)]}
  defp later(false, _dir, _f, nil), do: {:lit, false}
  defp later(true, dir, f, v), do: past(dir, f, v)
  defp later(false, dir, f, v), do: {:op, :or, [past(dir, f, v), same(f, nil)]}

  defp past(dir, f, v),
    do: {:op, if(dir in [:asc, :asc_nulls_first, :asc_nulls_last], do: :>, else: :<), [{:ref, [], f}, {:lit, v}]}

  defp same(f, nil), do: {:op, :is_nil, [{:ref, [], f}]}
  defp same(f, v), do: {:op, :==, [{:ref, [], f}, {:lit, v}]}

  # PostgreSQL sorts NULL as the largest value; SQLite and MySQL as the smallest.
  defp nulls_first?(_repo, dir) when dir in [:asc_nulls_first, :desc_nulls_first], do: true
  defp nulls_first?(_repo, dir) when dir in [:asc_nulls_last, :desc_nulls_last], do: false
  defp nulls_first?(repo, :asc), do: repo.__adapter__() != Ecto.Adapters.Postgres
  defp nulls_first?(repo, :desc), do: repo.__adapter__() == Ecto.Adapters.Postgres

  # --------------------------------------------------------------------- writes

  @doc """
  One guarded UPDATE. The tenant rule, the policy for `ability`, the state guard and the target
  are all in its WHERE clause, so there is no gap between the check and the write.

  The target decides the contract: an id (or a struct) must match one row, a list must match
  every id, and `where: expr` updates whatever qualifies among rows the actor may also read and
  returns the count. Options: `where:` (the precondition; a list is the `and` of its elements), `set:`, `ensure:` (checked against the
  written rows, rolling back on failure), `args:` (values for `arg.x` in expressions) and
  `errors:` for one row only (`:opaque`, the default here, `:readable` or `:detailed`, see `Roost.Domain`).

  A write renews `updated_at`, or what `timestamps()` calls it, unless `set:` gives it.

  An empty `set:` changes nothing: the same checks run as a SELECT, with the same results and
  errors, and on PostgreSQL it takes the row lock an UPDATE would take.
  """
  def update(repo, scope, schema, ability, target, opts) do
    Options.write!(:update, ability, opts, target)
    repo.transaction(fn -> repo |> write_update(scope, schema, ability, target, opts) |> elem(0) end)
  end

  @doc """
  The update for an operation's body: `target` is the one the operation received, with its
  tenant, rule and target already in it. The operation's declared `where:` and the body's
  `where:` both apply, and `arg.` sees the operation's arguments merged with the body's `args:`;
  an `args:` key that redefines a declared argument raises.
  """
  def update(%Roost.Target{} = t, opts) do
    Options.write!(:update, t.ability, opts, t.target)
    recorded(t, fn -> write_update(t.repo, t.scope, t.schema, t.ability, t.target, through(t, opts)) end)
  end

  @doc """
  A guarded DELETE, with the same target contract as `update/6`. It takes no `ensure:`: once the
  rows are gone there is nothing to check, so a condition belongs in `where:`.
  """
  def delete(repo, scope, schema, ability, target, opts \\ []) do
    Options.write!(:delete, ability, opts, target)
    repo.transaction(fn -> repo |> write_delete(scope, schema, ability, target, opts) |> elem(0) end)
  end

  @doc "The delete for an operation's body, with the same `where:` and `args:` merging as `update/2`."
  def delete(%Roost.Target{} = t, opts \\ []) do
    Options.write!(:delete, t.ability, opts, t.target)
    recorded(t, fn -> write_delete(t.repo, t.scope, t.schema, t.ability, t.target, through(t, opts)) end)
  end

  # The rows a body writes through its target are what the operation's event carries.
  defp recorded(t, write) do
    with {:ok, {result, written}} <- t.repo.transaction(write) do
      Roost.Transaction.record(written)
      {:ok, result}
    end
  end

  # A write through a target: the declared precondition AND the body's, and one argument map.
  defp through(t, opts) do
    given = Map.new(opts[:args] || %{})
    clash = for k <- Map.keys(given), Map.has_key?(t.args, k), do: k

    if clash != [],
      do: raise(ArgumentError, "#{t.operation}: args: #{inspect(clash)} redefine the operation's declared arguments")

    opts
    |> Keyword.put_new(:errors, t.errors)
    |> Keyword.put(:args, Map.merge(t.args, given))
    |> Keyword.put(:specs, if(t.specs, do: t.specs ++ Enum.map(Map.keys(given), &{&1, %{type: :unknown}})))
    |> Keyword.put(:where, List.wrap(t.where) ++ List.wrap(opts[:where]))
  end

  @doc """
  An insert, then the rule for `ability` checked against the new row in the same transaction,
  with a rollback if it fails. The tenant is stamped from the scope. Returns the row as the
  scope may read it, `{:error, changeset}` or `{:error, :not_allowed}`.
  """
  def insert(repo, scope, schema, ability, changeset, opts \\ []) do
    Options.write!(:insert, ability, opts)

    Roost.Transaction.transact(repo, fn ->
      {result, _} = write_insert(repo, scope, schema, ability, changeset, opts)
      {:ok, result}
    end)
  end

  @doc false
  # The writes below run inside a transaction, roll it back on failure, and return
  # {result, written_rows}; the written rows are unmasked and are what events carry.
  def write_update(repo, scope, schema, ability, target, opts) do
    Scope.once(scope, fn scope ->
      opts = Keyword.update(opts, :args, %{}, &(&1 || %{}))

      with_target(repo, scope, schema, ability, target, opts, fn q ->
        case sets(q, scope, schema, opts) do
          [] -> check_all(repo, select(q, [x], x))
          set -> update_all(repo, schema, q, set)
        end
      end)
    end)
  end

  defp update_all(repo, schema, q, set) do
    repo.update_all(q |> Ecto.Query.update(set: ^set) |> select([x], x), [], roost: true)
  rescue
    e ->
      # The transaction is lost on PostgreSQL, and is rolled back in any case.
      case Roost.Changeset.unique_error(repo, schema, e) do
        nil -> reraise e, __STACKTRACE__
        cs -> repo.rollback(cs)
      end
  end

  # SQL has no UPDATE without a column. The WHERE clause is the guarded one, with no joins, so
  # PostgreSQL can lock the rows as an UPDATE of a non-key column does.
  defp check_all(repo, q) do
    q = if repo.__adapter__() == Ecto.Adapters.Postgres, do: lock(q, "FOR NO KEY UPDATE"), else: q
    rows = repo.all(q, roost: true)
    {length(rows), rows}
  end

  @doc false
  def write_delete(repo, scope, schema, ability, target, opts) do
    Scope.once(scope, fn scope ->
      opts = Keyword.update(opts, :args, %{}, &(&1 || %{}))
      opts = Keyword.put(opts, :returns, :acknowledgement)

      with_target(repo, scope, schema, ability, target, opts, fn q ->
        repo.delete_all(select(q, [x], x), roost: true)
      end)
    end)
  end

  # The error Ecto gives an insert that wrote no row is under this name.
  @met :roost_met

  @doc false
  # What the scope alone decides about a create: the rule for `ability`, and what the caller sees of a row.
  def facts(scope, schema, ability) do
    allowed? = C.decided(schema, @root, scope, ability)
    %{allowed?: allowed?, seen: if(allowed? != false, do: seen(scope, schema))}
  end

  @doc false
  # An insert whose answer needs no other statement needs no transaction either.
  def alone?(repo, _cs, _op, %{allowed?: false}), do: not repo.in_transaction?()

  def alone?(repo, cs, op, facts) do
    facts.allowed? == true and facts.seen != nil and op.load in [nil, []] and op.ensure == nil and op.where == nil and
      (op.conflict == [] or op.replace != []) and cs.prepare == [] and not repo.in_transaction?()
  end

  @doc false
  # Runs `fun`, which holds one insert, without a transaction.
  def alone(fun) do
    {:ok, fun.()}
  catch
    {:roost_refused, reason} -> {:error, reason}
  end

  defp refuse(repo, reason),
    do: if(repo.in_transaction?(), do: repo.rollback(reason), else: throw({:roost_refused, reason}))

  @doc false
  def write_insert(repo, scope, schema, ability, %Ecto.Changeset{} = cs, opts) do
    Scope.once(scope, fn scope ->
      Roost.Schema.keys!(schema, "a create")
      facts = opts[:facts] || facts(scope, schema, ability)
      # No row could be allowed, so none is written, and no constraint of the database answers first.
      if facts.allowed? == false, do: refuse(repo, :not_allowed)

      cs = Roost.Changeset.reject_associations(cs, schema, true)
      unless cs.valid?, do: refuse(repo, %{cs | action: :insert})

      # Run last, before Ecto processes even the belongs_to changes of an invalid
      # changeset. A preview never executes deferred callbacks.
      cs =
        if cs.prepare == [] do
          cs
        else
          owner = Roost.Transaction.instance_key(repo)

          Ecto.Changeset.prepare_changes(cs, fn prepared ->
            Roost.Transaction.check!(owner, :prepare_changes)
            checked = Roost.Changeset.reject_associations(prepared, schema, true)
            if checked.valid?, do: checked, else: repo.rollback(checked)
          end)
        end

      # Ecto's insert would drop a column that is never written, without a word.
      for {f, _} <- cs.changes,
          f != schema.__roost__(:tenant),
          schema.__schema__(:type, f) != nil,
          do: Roost.Schema.written!(schema, f, :create, "insert:")

      cs =
        case schema.__roost__(:tenant) do
          nil ->
            cs

          tenant ->
            # Require the same exact tenant key before insertion as on a subsequent read.
            Roost.Check.run(schema, C.tenant_rule(schema), :rule, "#{inspect(schema)} insert", scope: scope)
            Ecto.Changeset.force_change(cs, tenant, Scope.fetch!(scope, [:tenant]))
        end

      unique = if opts[:conflict] not in [nil, []], do: Roost.Schema.unique!(schema, opts[:conflict], "conflict:")
      meet = if unique, do: on_conflict(scope, schema, ability, unique, opts), else: []

      {check, written} =
        case cs |> Roost.Changeset.uniques(schema) |> repo.insert([roost: true, returning: true] ++ meet) do
          {:ok, row} ->
            # A prepare_changes callback may have changed the tenant.
            check =
              unless facts.allowed? == true and same_tenant?(scope, schema, row) do
                scope |> restricted(schema, ability, correlate: true) |> named(schema, [Roost.Schema.id(schema, row)])
              end

            {check, [row]}

          # The statement met a row and left it alone: there is nothing to replace, `where:` does not hold,
          # or the caller may not write it.
          {:error, %{errors: [{@met, _} | _]} = cs} ->
            if opts[:replace] not in [nil, []] and opts[:where] == nil, do: refuse(repo, :not_allowed)
            {kept(scope, schema, ability, unique, cs), []}

          {:error, cs} ->
            refuse(repo, cs)
        end

      {row, seen} = confirm(repo, scope, schema, check, written, facts.seen, opts)
      id = Roost.Schema.id(schema, row)
      ensure!(repo, scope, schema, [id], opts)
      {hd(reread(repo, scope, schema, [id], [row], seen, opts[:readback])), written}
    end)
  end

  defp confirm(_repo, _scope, _schema, nil, [row], seen, _opts), do: {row, seen}

  # The WHERE checks the write. For a plain result the same SELECT can
  # also check visibility. All loads go through the regular scoped read.
  defp confirm(repo, scope, schema, q, written, seen, opts) do
    cond do
      seen == nil and opts[:readback] == nil and opts[:ensure] == nil ->
        q = load(q, %{ctx(scope, schema) | correlate: true}, {:can, [:read]}, :open)
        row = repo.one(q, roost: true) || refuse(repo, :not_allowed)
        {row, if(row.can.read == true, do: masked(scope, schema), else: :nothing)}

      written == [] ->
        {repo.one(q, roost: true) || refuse(repo, :not_allowed), seen}

      true ->
        unless repo.exists?(q, roost: true), do: refuse(repo, :not_allowed)
        {hd(written), seen}
    end
  end

  defp same_tenant?(scope, schema, row) do
    case schema.__roost__(:tenant) do
      nil -> true
      tenant -> Map.fetch!(row, tenant) == Scope.fetch!(scope, [:tenant])
    end
  end

  # The insert is one statement, whatever is there. A row the caller may not write stays as it is, and so
  # does any row when there is nothing to replace: WHERE false changes nothing and still locks the row on
  # PostgreSQL, so it is there to be read next. Ecto calls a statement that wrote no row stale.
  defp on_conflict(scope, schema, ability, unique, opts) do
    q = from(x in schema, as: ^@root)

    q =
      if opts[:replace] in [nil, []] do
        q |> where(false) |> Ecto.Query.update(set: ^for(f <- Enum.take(unique, 1), do: {f, C.incoming(schema, f)}))
      else
        trusted = %C{
          schema: schema,
          as: @root,
          scope: scope,
          mode: :trusted,
          dml: true,
          new: true,
          args: opts[:args] || %{},
          specs: opts[:specs]
        }

        q = C.restrict(q, schema, @root, scope, ability, dml: true)
        {q, d} = C.pred(q, trusted, Expr.conjoin(opts[:where]))
        q |> C.where_(d) |> Ecto.Query.update(set: ^replaced(schema, trusted, opts[:replace]))
      end

    [conflict_target: unique, on_conflict: q, stale_error_field: @met]
  end

  defp replaced(schema, c, replace) do
    renewed = for {fields, _} <- schema.__schema__(:autoupdate), f <- fields, not is_map_key(Map.new(replace), f), do: f

    for {f, e} <- Enum.map(renewed, &{&1, {:new, &1}}) ++ replace do
      # A column of any type can be taken over as it is; an expression has the types of set:.
      if e == {:new, f} do
        {f, C.incoming(schema, f)}
      else
        {_q, value} = C.value(schema, c, e, {:set, f})
        {f, C.dyn(value, schema.__schema__(:type, f))}
      end
    end
  end

  defp kept(scope, schema, ability, unique, cs) do
    # A nil can meet a row too, where the index is NULLS NOT DISTINCT.
    Enum.reduce(unique, restricted(scope, schema, ability, dml: true), fn f, q ->
      case Ecto.Changeset.get_field(cs, f) do
        nil -> where(q, [x], is_nil(field(x, ^f)))
        v -> where(q, [x], field(x, ^f) == ^v)
      end
    end)
  end

  # The rows with these ids. A create names one row, by all the columns of its key.
  defp named(q, schema, ids) do
    case {schema.__schema__(:primary_key), ids} do
      {[pk], [id]} -> where(q, [x], field(x, ^pk) == ^id)
      {[pk], ids} -> where(q, [x], field(x, ^pk) in ^ids)
      {_, [id]} -> Enum.reduce(id, q, fn {f, v}, q -> where(q, [x], field(x, ^f) == ^v) end)
    end
  end

  defp with_target(repo, scope, schema, ability, target, opts, run) do
    pk = Roost.Schema.primary_key!(schema, "a write")

    case normalize_target(schema, target) do
      :miss ->
        repo.rollback(:not_found)

      target ->
        {count, written} = run.(guarded(scope, schema, ability, target, opts))
        ids = Enum.map(written, &Map.fetch!(&1, pk))

        result =
          case target do
            {:where, _} ->
              count

            {:ids, wanted} ->
              if count != length(wanted), do: repo.rollback(:not_found)
              ensure!(repo, scope, schema, ids, opts)
              # In the caller's order, not the order the statement returned the rows in.
              returned(repo, scope, schema, wanted, written, opts)

            {:id, id} ->
              if count != 1, do: repo.rollback(miss(repo, scope, schema, ability, id, opts[:errors]))
              ensure!(repo, scope, schema, ids, opts)
              hd(returned(repo, scope, schema, ids, written, opts))
          end

        if match?({:where, _}, target), do: ensure!(repo, scope, schema, ids, opts)
        {result, written}
    end
  end

  defp returned(repo, scope, schema, ids, written, opts) do
    if opts[:returns] == :acknowledgement,
      do: Enum.map(ids, &{:deleted, &1}),
      else: reread(repo, scope, schema, ids, written, seen(scope, schema), opts[:readback])
  end

  # What a write returns goes through the same rule and masks as a read. A row the actor can no
  # longer read comes back as a Roost.NotVisible marker, not as data.
  # A declared load uses that very read. Without one the statement's rows
  # suffice when the scope alone decides what the caller may see.
  defp reread(_repo, _scope, _schema, [], _written, _seen, _load), do: []

  defp reread(repo, scope, schema, ids, written, seen, load) do
    readable =
      cond do
        seen == :nothing ->
          []

        load != nil or seen == nil or not Enum.all?(written, &same_tenant?(scope, schema, &1)) ->
          all(repo, scope, schema, where: ids_are(schema, ids), load: load && load.())

        true ->
          Enum.map(written, &shown(schema, &1, seen))
      end

    readable = Map.new(readable, &{Roost.Schema.id(schema, &1), &1})
    Enum.map(ids, &Map.get(readable, &1, %Roost.NotVisible{id: &1}))
  end

  # What a caller sees of a row, when no row has a say in it: `:nothing`, or the columns that are nil to
  # them. Otherwise nil.
  defp seen(scope, schema) do
    case C.decided(schema, @root, scope, :read) do
      nil -> nil
      false -> :nothing
      true -> masked(scope, schema)
    end
  end

  defp masked(scope, schema) do
    q = from(x in schema, as: ^@root)

    Enum.reduce_while(masks(schema), [], fn name, masked ->
      case C.visible(q, ctx(scope, schema), name) do
        {_, true} -> {:cont, masked}
        {_, {:const, nil}} -> {:cont, [name | masked]}
        _ -> {:halt, nil}
      end
    end)
  end

  # The struct a read gives: the columns as stored, and nothing else a changeset may have held.
  defp shown(schema, row, masked) do
    columns = Map.take(row, schema.__schema__(:query_fields) -- masked)
    schema |> struct() |> Map.merge(Map.new(masked, &{&1, nil})) |> Map.merge(columns) |> Ecto.put_meta(state: :loaded)
  end

  # A post-condition: every written row must satisfy it, or the whole write is rolled back.
  defp ensure!(_repo, _scope, _schema, [], _opts), do: :ok

  defp ensure!(repo, scope, schema, ids, opts) do
    case opts[:ensure] do
      nil ->
        :ok

      e ->
        c = %C{schema: schema, as: @root, scope: scope, mode: :trusted, args: opts[:args] || %{}, specs: opts[:specs]}
        q = from(x in schema, as: ^@root) |> named(schema, ids)
        {q, d} = C.pred(q, c, {:op, :not, [e]})
        if repo.exists?(C.where_(q, d), roost: true), do: repo.rollback(:ensure_failed)
    end
  end

  # After a miss on one id: the error says only what the actor could have read.
  defp miss(repo, scope, schema, ability, id, mode) do
    if mode in [nil, :opaque] do
      :not_found
    else
      pk = Roost.Schema.primary_key!(schema, "a write")
      readable? = repo.exists?(where(restricted(scope, schema, :read), [x], field(x, ^pk) == ^id), roost: true)

      cond do
        not readable? -> :not_found
        mode == :detailed -> if can?(repo, scope, schema, ability, id), do: :conflict, else: :forbidden
        true -> :not_allowed
      end
    end
  end

  @doc false
  def normalize_target(schema, target) do
    pk = Roost.Schema.primary_key!(schema, "a write")

    case target do
      [where: e] ->
        {:where, e}

      %Roost.Query{} = query ->
        if query.schema != schema,
          do: raise(ArgumentError, "the query is over #{inspect(query.schema)}, not #{inspect(schema)}")

        # A statement over a filter writes every match; a limit would be silently exceeded.
        ignored = query |> Roost.Query.to_opts() |> Keyword.delete(:where) |> Keyword.keys()

        if ignored != [],
          do: raise(ArgumentError, "a query that names rows to write takes only where, not #{inspect(ignored)}")

        {:where, Expr.conjoin(query.wheres)}

      list when is_list(list) ->
        ids = Enum.map(list, &key(schema, pk, id_of(schema, &1)))
        if Enum.any?(ids, &(&1 == :error)), do: :miss, else: {:ids, ids |> Enum.map(&elem(&1, 1)) |> Enum.uniq()}

      one ->
        case key(schema, pk, id_of(schema, one)) do
          {:ok, id} -> {:id, id}
          :error -> :miss
        end
    end
  end

  defp id_of(schema, %{__struct__: schema} = record), do: Map.fetch!(record, hd(schema.__schema__(:primary_key)))
  defp id_of(_schema, id), do: id

  @doc false
  # Tenant AND rule AND precondition AND target, as one WHERE clause on the schema's table.
  def guarded(scope, schema, ability, target, opts) do
    pk = Roost.Schema.primary_key!(schema, "a write")

    trusted = %C{
      schema: schema,
      as: @root,
      scope: scope,
      mode: :trusted,
      dml: true,
      args: opts[:args] || %{},
      specs: opts[:specs]
    }

    q = from(x in schema, as: ^@root) |> C.restrict(schema, @root, scope, ability, dml: true)
    {q, guard} = C.pred(q, trusted, Expr.conjoin(opts[:where]))
    q = C.where_(q, guard)

    case target do
      {:where, e} ->
        # A caller's filter, and the count it returns, would reveal facts about rows the actor
        # may change but not read. So a filter target also has to pass :read. An id target
        # does not: a write-only actor can still write the row it names.
        q = C.restrict(q, schema, @root, scope, :read, dml: true)
        then(C.pred(q, %{trusted | mode: :scoped}, e, :rule), fn {q, d} -> C.where_(q, d) end)

      {:ids, ids} ->
        where(q, [x], field(x, ^pk) in ^ids)

      {:id, id} ->
        where(q, [x], field(x, ^pk) == ^id)
    end
  end

  # `updated_at`, as Ecto's Repo.update renews it: with the function timestamps() was given, unless the
  # write sets the column itself, or sets nothing.
  defp renewed(_schema, []), do: []

  defp renewed(schema, set) do
    for {fields, {mod, fun, args}} <- schema.__schema__(:autoupdate),
        fields = Enum.reject(fields, &Keyword.has_key?(set, &1)),
        fields != [],
        now = apply(mod, fun, args),
        field <- fields,
        do: {field, now}
  end

  defp sets(q, scope, schema, opts) do
    explicit = opts[:set] || []
    set = explicit ++ (opts[:accepted] || [])
    twice = Keyword.keys(set) -- Enum.uniq(Keyword.keys(set))
    if twice != [], do: raise(ArgumentError, "set: gives #{inspect(Enum.uniq(twice))} more than one value")

    trusted = %C{
      schema: schema,
      as: @root,
      scope: scope,
      mode: :trusted,
      dml: true,
      args: opts[:args] || %{},
      specs: opts[:specs]
    }

    for {field, v} <- renewed(schema, set) ++ set do
      type = Roost.Schema.written!(schema, field, :update, "set:")

      if Keyword.has_key?(explicit, field) do
        {_q, value} = C.value(q, trusted, v, {:set, field})
        {field, C.dyn(value, type)}
      else
        {field, v}
      end
    end
  end

  @doc false
  # The UPDATE statement itself, for printing.
  def update_query(scope, schema, ability, target, opts) do
    Scope.once(scope, fn scope ->
      q = guarded(scope, schema, ability, normalize_target(schema, target), opts)

      q
      |> Ecto.Query.update(set: ^sets(q, scope, schema, opts))
      |> select([x], field(x, ^hd(schema.__schema__(:primary_key))))
    end)
  end

  @doc "The plain data that surfaces read. See `Roost.Manifest`."
  def manifest(domain), do: Roost.Manifest.build(domain)
end
