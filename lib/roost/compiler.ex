defmodule Roost.Compiler do
  @moduledoc """
  Expression -> Ecto `dynamic`. A predicate compiles to `true | false | dynamic`.

  Two rules carry the design:

    * Closed terms (actor, scope, literals) are folded in Elixir before any SQL exists, so an
      admin's query has no policy clause at all and a rep's has only the residual row test.

    * The checker pushes negation down before SQL generation. A comparison, `!=`
      included, needs evidence: it is true only when both sides are present and related. `not`
      of it is true in every other case. So no expression is ever UNKNOWN, and any rule can be
      negated exactly.
  """
  import Ecto.Query

  defstruct [
    :schema,
    :as,
    :scope,
    :outer,
    :parent,
    :specs,
    mode: :scoped,
    dml: false,
    correlate: false,
    new: false,
    args: %{}
  ]

  alias Roost.Check

  def pred(q, c, e, use \\ nil) do
    use = use || if(c.mode == :trusted, do: :rule, else: :read)
    test(q, c, checked(c, e, use))
  end

  def value(q, c, e, use \\ :load), do: emit(q, c, checked(c, e, use))

  defp checked(c, e, use) do
    Check.run(c.schema, e, use, "#{inspect(c.schema)} #{inspect(use)}",
      scope: c.scope || %{},
      args: c.args,
      specs: c.specs,
      new: c.new
    )
  end

  # ---------------------------------------------------------------- predicates
  defp test(q, _, %{expr: {:lit, v}}), do: {q, v == true}

  defp test(q, c, %{expr: {:op, op, [a, b]}}) when op in [:and, :or] do
    {q, da} = test(q, c, a)

    if (op == :and and da == false) or (op == :or and da == true) do
      {q, da}
    else
      {q, db} = test(q, c, b)
      {q, if(op == :and, do: and_(da, db), else: or_(da, db))}
    end
  end

  # A leaf that needs another table becomes a correlated EXISTS in an UPDATE.
  defp test(q, %{dml: true} = c, %{join?: true} = e), do: exists_self(q, c, e)
  defp test(q, c, %{expr: {:predicate, body}}), do: test(q, c, body)

  defp test(q, c, %{expr: {:op, op, [a, b]}}) when op in [:==, :!=, :<, :<=, :>, :>=] do
    {q, va} = emit(q, c, a)
    {q, vb} = emit(q, c, b)

    case whole_seconds(op, va, vb) do
      {_, {:const, nil}, _} ->
        {q, false}

      {_, _, {:const, nil}} ->
        {q, false}

      {:never, _} ->
        {q, false}

      {:always, column} ->
        {q, dynamic([], not is_nil(^column))}

      {op, va, vb} ->
        # A flipped fractional bound is now the right operand, in the column's precision.
        type =
          case va do
            {:dyn, _, t} -> t
            _ -> b.type
          end

        {q, compare(op, dyn(va, a.type), dyn(vb, type))}
    end
  end

  # Neither database's own search has a name that the other knows, and LIKE ignores case on SQLite. A text holds
  # another when taking it out leaves something else. Taking out the empty text leaves all of it.
  defp test(q, c, %{expr: {:op, op, [a, b]}}) when op in [:contains, :lacks] do
    {q, text} = sql(q, c, a)
    {q, part} = emit(q, c, b)
    holds? = op == :contains

    case part do
      {:const, ""} ->
        {q, if(holds?, do: dynamic([], not is_nil(^text)), else: false)}

      {:const, _} ->
        {q, without(holds?, text, dyn(part, :string))}

      {:dyn, d, _} ->
        some = without(holds?, text, d)
        {q, dynamic([], fragment("CASE WHEN ? = '' THEN ? ELSE ? END", ^d, ^holds? and not is_nil(^text), ^some))}
    end
  end

  defp test(q, c, %{expr: {:op, :in, pairs}}), do: membership(q, c, pairs, :in)
  defp test(q, c, %{expr: {:op, :not, [%{expr: {:op, :in, pairs}}]}}), do: membership(q, c, pairs, :not_in)

  # Only IS NULL and EXISTS remain. Both have two SQL truth values.
  defp test(q, c, %{expr: {:op, :not, [a]}}) do
    {q, d} = test(q, c, a)
    {q, if(is_boolean(d), do: not d, else: dynamic([], not (^d)))}
  end

  defp test(q, c, %{expr: {:op, :is_nil, [a]}}) do
    case emit(q, c, a) do
      {q, {:const, x}} -> {q, is_nil(x)}
      {q, {:dyn, d, _}} -> {q, dynamic([], is_nil(^d))}
    end
  end

  defp test(q, c, %{expr: {:up, n, e}} = v), do: test(q, up(c, n), %{v | expr: e})

  defp test(q, c, %{expr: {:exists, rel, cond_expr}}) do
    assoc = assoc!(c.schema, rel)
    sub_as = :"#{c.as}>#{rel}"
    sub_c = %{c | schema: assoc.related, as: sub_as, dml: false, outer: nil, parent: c}
    on = dynamic([], field(as(^sub_as), ^assoc.related_key) == field(parent_as(^owner(c)), ^assoc.owner_key))
    base = c |> source(assoc.related, sub_as) |> where(^on)
    {base, d} = test(base, sub_c, cond_expr)
    {q, exists_query(where_(base, d))}
  end

  # A derived predicate on an absent row is missing, even if its body tests for nil.
  defp test(q, c, %{expr: {kind, path, body}}) when kind in [:related, :absent_or] do
    {q, related} = follow(q, c, path)
    {q, d} = test(q, related, body)

    case kind do
      :related -> {q, and_(present(related), d)}
      :absent_or -> {q, or_(absent(related), d)}
    end
  end

  defp test(q, c, e) do
    case emit(q, c, e) do
      {q, {:const, v}} -> {q, v == true}
      {q, {:dyn, d, _}} -> {q, dynamic([], ^d == true)}
    end
  end

  defp without(true, text, part), do: dynamic([], fragment("replace(?, ?, '')", ^text, ^part) != ^text)
  defp without(false, text, part), do: dynamic([], fragment("replace(?, ?, '')", ^text, ^part) == ^text)

  defp membership(q, c, pairs, op) do
    # One array parameter for an unmasked column with same-type members.
    with [%{expr: {:op, :==, [%{expr: {:ref, [], name}} = a, _]}}, _ | _] <- pairs,
         true <- c.mode == :trusted or not List.keymember?(c.schema.__roost__(:hidden), name, 0),
         true <-
           Enum.all?(pairs, fn
             %{expr: {:op, :==, [^a, %{expr: {:lit, v}, type: t}]}} -> t == a.type and not finer?(t, v)
             _ -> false
           end) do
      list = for %{expr: {:op, :==, [_, %{expr: {:lit, v}}]}} <- pairs, do: v
      d = member(c, name, list)
      {q, if(op == :in, do: d, else: dynamic([], not (^d) or is_nil(^own(c, name))))}
    else
      _ ->
        pairs = if op == :in, do: pairs, else: Enum.map(pairs, &Check.negate/1)

        {ds, q} =
          Enum.map_reduce(pairs, q, fn e, q ->
            {q, d} = test(q, c, e)
            {d, q}
          end)

        {q, balanced(ds, if(op == :in, do: &or_/2, else: &and_/2))}
    end
  end

  # A column kept to the second against an instant with a fraction. Keep the column bare for its index. No whole second lies between an
  # instant and its second, so compare the bare column with that second.
  defp whole_seconds(op, {:const, v} = va, {:dyn, _, type} = vb) do
    if finer?(type, v), do: whole_seconds(flip(op), vb, va), else: {op, va, vb}
  end

  defp whole_seconds(op, {:dyn, column, type} = va, {:const, v} = vb) do
    case finer?(type, v) && op do
      false -> {op, va, vb}
      :== -> {:never, column}
      :!= -> {:always, column}
      op when op in [:<, :<=] -> {:<=, va, {:const, to_second(v)}}
      op when op in [:>, :>=] -> {:>, va, {:const, to_second(v)}}
    end
  end

  defp whole_seconds(op, va, vb), do: {op, va, vb}

  defp flip(:<), do: :>
  defp flip(:<=), do: :>=
  defp flip(:>), do: :<
  defp flip(:>=), do: :<=
  defp flip(op) when op in [:==, :!=], do: op

  defp finer?(type, %{microsecond: {us, _}}), do: us != 0 and type in [:utc_datetime, :naive_datetime]

  defp finer?(_type, _v), do: false

  defp to_second(%mod{} = v), do: mod.truncate(v, :second)

  # The subquery starts from one row of nothing: every column it reads from the statement's row, including the
  # foreign keys its joins follow, comes from there through parent_as. After a lock wait PostgreSQL
  # re-evaluates it against the committed row. It must not look that row up again: an insert that meets a row
  # added since the statement began would not find it. The joins inside are left joins, so "no related row"
  # keeps its meaning under negation.
  defp exists_self(q, c, e) do
    sub_as = :"#{c.as}*"
    base = from(x in fragment("(SELECT 1 AS one)"), as: ^sub_as)
    {base, d} = test(base, %{c | as: sub_as, outer: c.as, dml: false, correlate: false}, e)
    {q, exists_query(where_(base, d))}
  end

  defp member(c, name, list) do
    case c do
      %{outer: nil, as: as_name} -> dynamic([], field(as(^as_name), ^name) in ^list)
      %{outer: outer} -> dynamic([], field(parent_as(^outer), ^name) in ^list)
    end
  end

  # SQLite limits the depth of the expression.
  defp balanced([d], _), do: d

  defp balanced(ds, combine) do
    {left, right} = Enum.split(ds, div(length(ds), 2))
    combine.(balanced(left, combine), balanced(right, combine))
  end

  defp own(%{outer: nil, as: as_name}, name), do: dynamic([], field(as(^as_name), ^name))
  defp own(%{outer: outer}, name), do: dynamic([], field(parent_as(^outer), ^name))

  defp exists_query(base) do
    sub = select(base, [], 1)
    dynamic([], exists(subquery(sub)))
  end

  defp compare(:==, a, b), do: dynamic([], ^a == ^b)
  defp compare(:!=, a, b), do: dynamic([], ^a != ^b)
  defp compare(:<, a, b), do: dynamic([], ^a < ^b)
  defp compare(:<=, a, b), do: dynamic([], ^a <= ^b)
  defp compare(:>, a, b), do: dynamic([], ^a > ^b)
  defp compare(:>=, a, b), do: dynamic([], ^a >= ^b)

  def and_(false, _), do: false
  def and_(_, false), do: false
  def and_(true, b), do: b
  def and_(a, true), do: a
  def and_(a, b), do: dynamic([], ^a and ^b)

  def or_(true, _), do: true
  def or_(_, true), do: true
  def or_(false, b), do: b
  def or_(a, false), do: a
  def or_(a, b), do: dynamic([], ^a or ^b)

  def where_(q, true), do: q
  def where_(q, false), do: where(q, [], false)
  def where_(q, d), do: where(q, ^d)

  # -------------------------------------------------------------------- values
  # A value is {:const, term}, known before the query runs, or {:dyn, dynamic, ecto_type}.

  defp emit(q, _, %{expr: {:lit, v}}), do: {q, {:const, v}}

  defp emit(q, c, %{expr: {:ref, path, name}}) do
    {q, related} = follow(q, c, path)
    column(q, related, name)
  end

  defp emit(q, c, %{expr: {:up, n, e}} = v), do: emit(q, up(c, n), %{v | expr: e})

  defp emit(q, c, %{expr: {:new, field}, type: type}), do: {q, {:dyn, incoming(c.schema, field), type}}

  defp emit(q, c, %{expr: {:related, path, body}, type: type}) do
    {q, related} = follow(q, c, path)
    {q, v} = emit(q, related, body)
    {q, {:dyn, dynamic([], fragment("CASE WHEN ? THEN ? END", ^present(related), ^dyn(v, type))), type}}
  end

  defp emit(q, c, %{expr: {:cast, a}, type: type}) do
    {q, v} = emit(q, c, a)
    {q, {:dyn, dynamic([], type(^dyn(v, a.type), ^type)), type}}
  end

  # Both shapes start from exactly the same authorized rows and mask.
  defp emit(q, c, %{expr: {:agg, fun, rel, {field, input}, cond_expr}, type: type}) do
    assoc = assoc!(c.schema, rel)
    sub_as = :"#{c.as}##{rel}/"
    sub_c = %{c | schema: assoc.related, as: sub_as, outer: nil, correlate: false, parent: c}
    {base, d} = test(source(c, assoc.related, sub_as), sub_c, cond_expr)
    {base, masked} = masked(where_(base, d), sub_c, field)
    key = own(sub_c, assoc.related_key)

    {base, operand} =
      if input do
        {base, v} = emit(base, sub_c, input)
        {base, dyn(v, input.type)}
      else
        {base, field && own(sub_c, field)}
      end

    value = aggregate(fun, operand)

    # A condition that looks out of the related row has an answer for each parent, and none for a group.
    if c.correlate or cond_expr.up > 0 do
      on = dynamic([], ^key == field(parent_as(^owner(c)), ^assoc.owner_key))
      result = aggregated(fun, value, type, masked)
      sub = base |> where(^on) |> select(^%{v: result})
      # SQLite emits a bare SELECT for a scalar subquery directly in ORDER BY.
      {q, {:dyn, dynamic([], fragment("(?)", subquery(sub))), type}}
    else
      # Short column names, derived only from schema fields, never from filter values.
      names = assoc.related.__schema__(:fields) ++ assoc.related.__schema__(:virtual_fields)
      i = Enum.find_index(names, &(&1 == field))
      col = :"#{fun}_#{i}"
      flag = :"mask_#{i}"
      fields = if masked, do: %{col => value, flag => masked}, else: %{col => value}
      grouped = group_by(base, [], ^[key])
      prefix = "#{c.as}##{rel}#{mark(c)}#"
      {q, name} = aggregate_join(q, prefix, grouped, Map.put(fields, :k, key), own(c, assoc.owner_key), 0)
      mask = if masked, do: bound(name, flag)
      {q, {:dyn, aggregated(fun, bound(name, col), type, mask), type}}
    end
  end

  defp emit(q, c, %{expr: {:op, :if, [cond_expr, a, b]}, type: t}) do
    {q, d} = test(q, c, cond_expr)

    case d do
      true ->
        emit(q, c, a)

      false ->
        emit(q, c, b)

      _ ->
        {q, x} = sql(q, c, a)
        {q, y} = sql(q, c, b)
        {q, {:dyn, dynamic([], fragment("CASE WHEN ? THEN ? ELSE ? END", ^d, ^x, ^y)), t}}
    end
  end

  defp emit(q, c, %{expr: {:op, op, [a, b]}, type: t}) when op in [:coalesce, :<>, :+, :-, :*, :/] do
    {q, x} = sql(q, c, a)
    {q, y} = sql(q, c, b)

    d =
      case op do
        :coalesce -> dynamic([], coalesce(^x, ^y))
        :<> -> dynamic([], fragment("? || ?", ^x, ^y))
        :+ -> dynamic([], ^x + ^y)
        :- -> dynamic([], ^x - ^y)
        :* -> dynamic([], ^x * ^y)
        :/ -> dynamic([], ^x / fragment("NULLIF(?, 0)", ^y))
      end

    {q, {:dyn, d, t}}
  end

  defp emit(q, c, %{expr: {:op, :lower, [a]}}) do
    {q, text} = sql(q, c, a)
    {q, {:dyn, dynamic([], fragment("lower(?)", ^text)), :string}}
  end

  defp emit(q, c, %{expr: {:op, :ago, [n, unit]}}) do
    {q, count} = sql(q, c, n)
    now = Roost.Scope.now(c.scope)
    date = dynamic([], datetime_add(type(^now, :utc_datetime_usec), ^count * -1, ^unit))
    {q, {:dyn, seconds(date), :utc_datetime}}
  end

  defp emit(q, c, %{type: :boolean} = e) do
    {q, d} = test(q, c, e)
    {q, bool(d)}
  end

  defp sql(q, c, e) do
    {q, v} = emit(q, c, e)
    {q, dyn(v, e.type)}
  end

  def dyn({:dyn, d, _}, _), do: d
  def dyn({:const, v}, t), do: dynamic([], type(^v, ^t))

  # SQLite writes a computed instant with six fractional digits even when the
  # clock and offset have whole seconds. Normalize here, before every consumer.
  defp seconds(date) do
    text = dynamic([], fragment("CAST(? AS text)", type(^date, :naive_datetime_usec)))

    dynamic(
      [],
      type(
        fragment(
          "(CASE WHEN ? LIKE '%:__.%' THEN rtrim(rtrim(rtrim(?, 'Z'), '0123456789'), '.') || 'Z' ELSE ? END)",
          ^text,
          ^text,
          ^text
        ),
        :utc_datetime
      )
    )
  end

  defp bool(d) when is_boolean(d), do: {:const, d}
  defp bool(d), do: {:dyn, dynamic([], coalesce(^d, false)), :boolean}

  # A column the actor may not see reads as nil everywhere: select, filter and sort alike.
  defp column(q, c, name) do
    {q, visible} = mask(q, c, name)
    {q, masked_column(c, name, visible)}
  end

  @doc false
  # `{q, true}` when every row shows the column, else the masked value to select in its place.
  def visible(q, c, name) do
    case mask(q, c, name) do
      {q, true} -> {q, true}
      {q, visible} -> {q, masked_column(c, name, visible)}
    end
  end

  defp mask(q, c, name) do
    with :scoped <- c.mode,
         {_, visible_when} <- List.keyfind(c.schema.__roost__(:hidden), name, 0) do
      pred(q, %{c | mode: :trusted}, visible_when)
    else
      _ -> {q, true}
    end
  end

  defp masked_column(c, name, visible) do
    type = c.schema.__schema__(:type, name) || raise ArgumentError, "#{inspect(c.schema)} has no field #{name}"
    col = own(c, name)

    case visible do
      true -> {:dyn, col, type}
      false -> {:const, nil}
      d -> {:dyn, dynamic([], fragment("CASE WHEN ? THEN ? END", ^d, ^col)), type}
    end
  end

  # Compare the complete grouped sources (including bound values) before extending
  # a projection. Keep the join in place so earlier expressions retain their bindings.
  defp aggregate_join(q, prefix, grouped, fields, owner, n) do
    name = :"#{prefix}#{n}"

    case Enum.find(q.joins, &(&1.as == name)) do
      nil ->
        selected = select(grouped, ^fields)
        on = dynamic([], field(as(^name), :k) == ^owner)
        {join(q, :left, [], a in subquery(selected), as: ^name, on: ^on), name}

      %{source: %Ecto.SubQuery{query: existing}} = join ->
        if exclude(existing, :select) === grouped do
          {:%{}, _, columns} = existing.select.expr
          extra = Map.drop(fields, Keyword.keys(columns))
          updated = %{join | source: subquery(select_merge(existing, ^extra))}
          joins = Enum.map(q.joins, fn j -> if j.as == name, do: updated, else: j end)
          {%{q | joins: joins}, name}
        else
          aggregate_join(q, prefix, grouped, fields, owner, n + 1)
        end
    end
  end

  defp aggregate(:count, nil), do: dynamic([], count())
  defp aggregate(:count_distinct, v), do: dynamic([], count(^v, :distinct))
  defp aggregate(:sum, v), do: dynamic([], sum(^v))
  defp aggregate(:min, v), do: dynamic([], min(^v))
  defp aggregate(:max, v), do: dynamic([], max(^v))
  # PostgreSQL's avg of an integer is numeric and SQLite's is a real: both are cast to a float.
  defp aggregate(:avg, v), do: dynamic([], type(avg(^v), :float))

  # A masked value reads as nil per row, so a plain aggregate would be a partial one over the
  # rows the caller may see. Instead the group carries a flag, set when any contributing row's
  # value is masked, and the aggregate is then nil. A field with no mask adds nothing, and
  # rules read unmasked values (trusted mode).
  defp masked(base, %{mode: :scoped} = c, field) when field != nil do
    case List.keyfind(c.schema.__roost__(:hidden), field, 0) do
      nil ->
        {base, nil}

      {_, visible_when} ->
        case pred(base, %{c | mode: :trusted}, visible_when) do
          {base, true} -> {base, nil}
          {base, false} -> {base, dynamic([], max(1))}
          {base, d} -> {base, dynamic([], max(fragment("CASE WHEN ? THEN 0 ELSE 1 END", ^d)))}
        end
    end
  end

  defp masked(base, _c, _field), do: {base, nil}

  # With nothing to add up, because there is no row or no row has a value, count and sum are 0; the
  # others are nil. A masked contribution makes any of them nil.
  defp aggregated(fun, n, type, masked) do
    n = if fun in [:count, :count_distinct, :sum], do: dynamic([], coalesce(^n, type(^zero(type), ^type))), else: n
    if masked, do: dynamic([], fragment("CASE WHEN ? = 1 THEN NULL ELSE ? END", ^masked, ^n)), else: n
  end

  defp bound(name, key), do: dynamic([], field(as(^name), ^key))

  defp zero(:decimal), do: Decimal.new(0)
  defp zero(:float), do: 0.0
  defp zero(_), do: 0

  # The binding of the statement's own row, seen from a subquery.
  defp owner(c), do: c.outer || c.as

  # The row `n` steps out. Its columns come from there through parent_as, and what its paths join goes into the
  # subquery at hand, under names of its own.
  defp up(c, 0), do: %{c | outer: owner(c), as: :"#{c.as}^", dml: false, correlate: true}
  defp up(c, n), do: up(c.parent, n - 1)

  # ------------------------------------------------------------ related tables

  defp follow(q, c, path), do: Enum.reduce(path, {q, c}, fn rel, {q, c} -> to_one(q, c, rel) end)

  # The primary key is never masked and never nil, so it tells a missing row from its nil columns.
  defp present(c), do: dynamic([], not is_nil(^own(c, hd(c.schema.__schema__(:primary_key)))))
  defp absent(c), do: dynamic([], is_nil(^own(c, hd(c.schema.__schema__(:primary_key)))))

  # `representative.team` is a left join. In a scoped query the join target is the related
  # schema's own authorized query, so a row the actor may not read is indistinguishable from
  # no row. Rules read the table directly, which is why they cannot recurse, but still within
  # the tenant: trusted mode skips read rules and masks, never the tenant.
  defp to_one(q, c, rel) do
    assoc = assoc!(c.schema, rel, :one)
    name = :"#{c.as}.#{rel}#{mark(c)}"

    q =
      if has_named_binding?(q, name) do
        q
      else
        on = dynamic([], field(as(^name), ^assoc.related_key) == ^own(c, assoc.owner_key))

        case c.mode do
          :trusted ->
            related = %{c | schema: assoc.related, as: name, outer: nil, dml: false}
            {q, tenant} = pred(q, related, tenant_rule(assoc.related))

            case and_(on, tenant) do
              false -> join(q, :left, [], r in ^assoc.related, as: ^name, on: false)
              on -> join(q, :left, [], r in ^assoc.related, as: ^name, on: ^on)
            end

          :scoped ->
            # This subquery supplies SQL operands. Even a column Ecto omits
            # from the struct may be used in an expression. column/3 masks it.
            rows = source(c, assoc.related, :"#{name}/")
            fields = assoc.related.__schema__(:fields)
            rows = if fields == assoc.related.__schema__(:query_fields), do: rows, else: select(rows, ^fields)
            join(q, :left, [], r in subquery(rows), as: ^name, on: ^on)
        end
      end

    {q, %{c | schema: assoc.related, as: name, outer: nil}}
  end

  defp source(%{mode: :trusted} = c, schema, as_name) do
    q = from(x in schema, as: ^as_name)
    {q, tenant} = pred(q, %{c | schema: schema, as: as_name, outer: nil, dml: false}, tenant_rule(schema))
    where_(q, tenant)
  end

  defp source(%{mode: :scoped} = c, schema, as_name),
    do: from(x in schema, as: ^as_name) |> restrict(schema, as_name, c.scope, :read)

  @doc false
  # The value an insert would have stored, for its ON CONFLICT part.
  def incoming(schema, field) do
    column = to_string(schema.__schema__(:field_source, field))
    dynamic([], fragment("EXCLUDED.?", identifier(^column)))
  end

  @doc false
  # Whether `ability` holds for every row of the tenant or for none, as far as the scope alone tells;
  # nil when it depends on the row.
  def decided(schema, as_name, scope, ability) do
    c = %__MODULE__{schema: schema, as: as_name, scope: scope, mode: :trusted}
    {_q, d} = pred(from(x in schema, as: ^as_name), c, policy(schema, ability, scope))
    if is_boolean(d), do: d
  end

  @doc "Tenant + policy for `ability`, as WHERE clauses on `q`. The heart of the library."
  def restrict(q, schema, as_name, scope, ability, opts \\ []) do
    c = %__MODULE__{
      schema: schema,
      as: as_name,
      scope: scope,
      mode: :trusted,
      dml: !!opts[:dml],
      correlate: !!opts[:correlate]
    }

    {q, tenant} = pred(q, c, tenant_rule(schema))
    {q, policy} = pred(q, c, policy(schema, ability, scope))
    where_(q, and_(tenant, policy))
  end

  def tenant_rule(schema) do
    case schema.__roost__(:tenant) do
      nil -> {:lit, true}
      field -> {:op, :==, [{:ref, [], field}, {:scope, [:tenant]}]}
    end
  end

  @doc """
  allowed = any permit AND NOT any forbid. Order never matters to the answer. With a scope, the rules that ask for one of its
  facts come last, for one that settles the answer without it saves the asking.
  """
  def policy(schema, ability, scope \\ nil) do
    rules =
      for {kind, abilities, e} <- schema.__roost__(:rules),
          ability in abilities or :all in abilities,
          do: {kind, e}

    rules = if scope, do: Enum.sort_by(rules, fn {_, e} -> Roost.Scope.asks?(scope, schema, e) end), else: rules

    any = fn kind -> for({^kind, e} <- rules, do: e) |> Enum.reduce({:lit, false}, &{:op, :or, [&2, &1]}) end
    {:op, :and, [any.(:permit), {:op, :not, [any.(:forbid)]}]}
  end

  defp assoc!(schema, rel, cardinality \\ :any) do
    case Roost.Schema.relationship(schema, rel, cardinality) do
      {:ok, assoc} -> assoc
      {:error, msg} -> raise ArgumentError, msg
    end
  end

  defp mark(%{mode: :trusted}), do: "!"
  defp mark(_), do: ""
end
