defmodule Roost.Test.Model do
  @moduledoc """
  The meaning of an expression, written to be read: a direct evaluator over rows held in memory.

  It is the reference the property tests compare the SQL with, and it shares no code with the
  compiler. It does not fold, push negation down, join or cast; each clause is the definition of
  one form. Where the two disagree, one of them is wrong, and this one is short enough to check.

  The world is `%{schema => [row]}` with every row of every tenant. A mode decides what a
  reference to a row sees:

    * `:trusted` (a rule): the rows of the tenant, unmasked;
    * `:scoped` (a caller's filter): the rows of the tenant its `:read` rule allows, with a hidden
      column read as nil.
  """
  defstruct [:world, :scope, :schema, :row, :mode, :new, :parent, args: %{}]

  @doc """
  The rows of `schema` the scope may read for which `e` holds, as a scoped read returns them. A read under
  an `ability` of its own takes the rows that rule allows. What `e` follows from there is read as ever.
  """
  def read(world, scope, schema, e, args \\ %{}, ability \\ :read) do
    m = %__MODULE__{world: world, scope: scope, schema: schema, mode: :scoped, args: args}
    for row <- source(m, schema, ability), holds?(%{m | row: row}, e), do: row
  end

  @doc "Whether the scope has `ability` on `row`, and `e`, read as a rule reads it, holds."
  def allowed?(world, scope, schema, ability, row, e, args \\ %{}) do
    m = %__MODULE__{world: world, scope: scope, schema: schema, row: row, mode: :trusted, args: args}
    row.tenant_id == scope.tenant and policy?(m, ability) and holds?(m, e)
  end

  @doc "Whether a loaded value of `type` is the model's: 1 and 1.0 are the same, 1 and nil are not."
  def same?(nil, b, _type), do: b == nil
  def same?(a, b, type), do: kind?(type, b) and order(a, b) == :eq

  # The comparison above takes an atom for its name, so what the database returned is also checked
  # to be what its type promises: an atom for an enum, a string for a string, never 0 for false.
  defp kind?({:parameterized, {Ecto.Enum, _}}, v), do: is_atom(v) and v != nil
  defp kind?(:string, v), do: is_binary(v)
  defp kind?(:boolean, v), do: is_boolean(v)
  defp kind?(type, v) when type in [:integer, :id], do: is_integer(v)
  defp kind?(:float, v), do: is_float(v)
  defp kind?(:decimal, v), do: is_struct(v, Decimal)
  defp kind?(:date, v), do: is_struct(v, Date)
  defp kind?(:time, v), do: is_struct(v, Time)
  defp kind?(type, v) when type in [:naive_datetime, :naive_datetime_usec], do: is_struct(v, NaiveDateTime)
  defp kind?(type, v) when type in [:utc_datetime, :utc_datetime_usec], do: is_struct(v, DateTime)

  @doc "A value as a column of `type` keeps it."
  def stored(nil, _type), do: nil
  def stored(v, :float), do: v * 1.0
  def stored(v, :decimal), do: decimal(v)
  def stored(v, type), do: held(v, type)

  @doc """
  The world as a caller sees it: the rows they may read, with hidden columns read as nil.

  A caller's filter over the world means what a rule means over this one. One form is the
  exception: an aggregate over a hidden column, which is nil when any value in it is hidden (D17),
  and here would be the aggregate of the rest.
  """
  def seen(world, scope) do
    Map.new(world, fn {schema, _rows} ->
      m = %__MODULE__{world: world, scope: scope, schema: schema, mode: :scoped}
      hidden = Keyword.keys(schema.__roost__(:hidden))

      {schema,
       for row <- source(m, schema) do
         for f <- hidden, masked?(%{m | row: row}, f), reduce: row, do: (row -> Map.put(row, f, nil))
       end}
    end)
  end

  # ------------------------------------------------------------------- conditions
  # A condition is true or false, never unknown: `nil` as a condition is false.

  def holds?(m, e), do: eval(m, e) == true

  defp policy?(m, ability) do
    matching = fn kind ->
      Enum.any?(m.schema.__roost__(:rules), fn {k, abilities, e} ->
        k == kind and (ability in abilities or :all in abilities) and holds?(m, e)
      end)
    end

    matching.(:permit) and not matching.(:forbid)
  end

  # ----------------------------------------------------------------------- values

  def eval(_m, {:lit, v}), do: v
  def eval(m, {:actor, path}), do: dig(m.scope.actor, path)
  def eval(m, {:scope, path}), do: dig(m.scope, path)
  def eval(m, {:arg, path}), do: dig(m.args, path)
  # The row a create with conflict: would have added.
  def eval(m, {:new, field}), do: Map.fetch!(m.new, field)
  def eval(m, {:op, :now, []}), do: m.scope.now

  def eval(m, {:op, :and, [a, b]}), do: holds?(m, a) and holds?(m, b)
  def eval(m, {:op, :or, [a, b]}), do: holds?(m, a) or holds?(m, b)
  def eval(m, {:op, :not, [a]}), do: not holds?(m, a)
  def eval(m, {:op, :is_nil, [a]}), do: eval(m, a) == nil

  # A comparison needs both sides, `!=` included (D2).
  def eval(m, {:op, op, [a, b]}) when op in [:==, :!=, :<, :<=, :>, :>=] do
    case {eval(m, a), eval(m, b)} do
      {nil, _} -> false
      {_, nil} -> false
      {x, y} -> related?(op, order(x, y))
    end
  end

  def eval(m, {:op, :in, [a, list]}) do
    x = eval(m, a)
    members = eval(m, list) || []
    x != nil and Enum.any?(members, &(&1 != nil and order(x, &1) == :eq))
  end

  def eval(m, {:op, :if, [test, a, b]}) do
    if holds?(m, test), do: choose(m, eval(m, a), b), else: choose(m, eval(m, b), a)
  end

  def eval(m, {:op, :coalesce, [a, b]}) do
    case eval(m, a) do
      nil -> choose(m, eval(m, b), a)
      v -> choose(m, v, b)
    end
  end

  # Letter for letter, and the empty text is in every text. Like a comparison it needs both sides.
  def eval(m, {:op, :contains, [a, b]}), do: both(m, a, b, &String.contains?(text(&1), text(&2))) == true

  # What becomes of other letters than A to Z is the database's affair, and not generated.
  def eval(m, {:op, :lower, [a]}), do: both(m, a, a, fn x, _ -> String.downcase(text(x), :ascii) end)

  def eval(m, {:op, :<>, [a, b]}), do: both(m, a, b, &(text(&1) <> text(&2)))
  def eval(m, {:op, :+, [a, b]}), do: both(m, a, b, &arith(:+, &1, &2))
  def eval(m, {:op, :-, [a, b]}), do: both(m, a, b, &arith(:-, &1, &2))
  def eval(m, {:op, :*, [a, b]}), do: both(m, a, b, &arith(:*, &1, &2))

  def eval(m, {:op, :/, [a, b]}) do
    both(m, a, b, fn x, y -> if y != 0, do: x / y end)
  end

  def eval(m, {:op, :ago, [n, unit]}) do
    case {eval(m, n), unit} do
      {nil, _} -> nil
      {n, :millisecond} -> DateTime.add(m.scope.now, -n, :millisecond)
      {n, :microsecond} -> DateTime.add(m.scope.now, -n, :microsecond)
      {n, _} -> DateTime.shift(m.scope.now, [{unit, -n}])
    end
  end

  # In the condition of the two forms below, the row whose related rows they are.
  def eval(m, {:parent, e}), do: eval(m.parent, e)

  def eval(m, {:exists, rel, e}), do: Enum.any?(related(m, rel), &holds?(&1, e))

  def eval(m, {:agg, fun, rel, field, e}) do
    rows = Enum.filter(related(m, rel), &(e == nil or holds?(&1, e)))

    if fun == :count do
      length(rows)
    else
      # One masked contribution makes the aggregate unknown, not partial.
      if Enum.any?(rows, &masked?(&1, field)),
        do: nil,
        else: rows |> Enum.map(&eval(&1, {:ref, [], field})) |> Enum.reject(&is_nil/1) |> aggregate(fun)
    end
  end

  def eval(m, {:call, name, args}), do: derived(m, name, args)

  # A path names a row first. With no such row there is nothing to read: the value is nil.
  def eval(m, {:ref, [rel | rest], name}) do
    case related(m, rel) do
      [] -> nil
      [one] -> eval(one, {:ref, rest, name})
    end
  end

  def eval(m, {:ref, [], name}) do
    cond do
      Roost.Schema.derived(m.schema, name) -> derived(m, name, [])
      masked?(m, name) -> nil
      true -> Map.fetch!(m.row, name)
    end
  end

  defp derived(m, name, given) do
    d = Roost.Schema.derived(m.schema, name)
    args = Map.new(d.args, fn {k, spec} -> {k, Keyword.get(given, k, spec.default)} end)
    v = eval(%{m | args: args}, d.expr)
    if d.type == :boolean, do: v == true, else: held(v, d.type)
  end

  # A derived field holds what its declared type holds: no fraction of a second, if that is kept to
  # the second.
  defp held(%mod{microsecond: _} = v, type) when type in [:utc_datetime, :naive_datetime, :time],
    do: mod.truncate(v, :second)

  defp held(v, :float) when is_integer(v), do: v * 1.0
  defp held(v, _type), do: v

  defp masked?(%{mode: :trusted}, _field), do: false

  defp masked?(m, field) do
    case List.keyfind(m.schema.__roost__(:hidden), field, 0) do
      nil -> false
      {_, visible} -> not holds?(%{m | mode: :trusted}, visible)
    end
  end

  # ------------------------------------------------------------------------- rows

  @doc "A scoped child collection, sorted by a masked integer with missing values last and id breaking ties."
  def children(m, rel, filters, field) do
    m
    |> related(rel)
    |> Enum.filter(fn child -> Enum.all?(filters, &holds?(child, &1)) end)
    |> Enum.sort_by(fn child ->
      value = eval(child, {:ref, [], field})
      {is_nil(value), value, child.row.id}
    end)
    |> Enum.map(& &1.row.id)
  end

  # The related rows, each as the model of that row, in the same mode. The keys are read unmasked,
  # because a key a relationship joins on cannot be hidden (D27).
  defp related(m, rel) do
    assoc = m.schema.__schema__(:association, rel)
    key = Map.fetch!(m.row, assoc.owner_key)

    for row <- source(m, assoc.related),
        key != nil,
        Map.fetch!(row, assoc.related_key) == key,
        do: %{m | schema: assoc.related, row: row, parent: m}
  end

  defp source(m, schema, ability \\ :read) do
    for row <- Map.fetch!(m.world, schema),
        row.tenant_id == m.scope.tenant,
        m.mode == :trusted or policy?(%{m | schema: schema, row: row, mode: :trusted}, ability),
        do: row
  end

  # ---------------------------------------------------------------------- scalars

  # An unchosen float arm promotes the chosen integer even if the column
  # contains nil. Read its shape without evaluating it or fetching skipped facts.
  defp choose(m, n, other) when is_integer(n), do: if(float_arm?(schemas(m), other), do: n * 1.0, else: n)
  defp choose(_, v, _), do: v

  # The schema of a row and of those around it, nearest first.
  defp schemas(nil), do: []
  defp schemas(m), do: [m.schema | schemas(m.parent)]

  defp float_arm?(_, {:lit, v}), do: is_float(v)
  defp float_arm?(_, {:op, :/, _}), do: true
  defp float_arm?(s, {:op, :if, [_, a, b]}), do: float_arm?(s, a) or float_arm?(s, b)
  defp float_arm?(s, {:op, op, [a, b]}) when op in [:+, :-, :*, :coalesce], do: float_arm?(s, a) or float_arm?(s, b)
  defp float_arm?([_ | around], {:parent, e}), do: float_arm?(around, e)
  defp float_arm?([s | _], {:ref, [rel | path], f}), do: float_arm?([related_schema(s, rel)], {:ref, path, f})
  defp float_arm?(s, {:new, f}), do: float_arm?(s, {:ref, [], f})
  defp float_arm?([s | _], {:ref, [], f}), do: (s.__schema__(:type, f) || s.__schema__(:virtual_type, f)) == :float
  defp float_arm?([s | _], {:call, f, _}), do: s.__schema__(:virtual_type, f) == :float
  defp float_arm?(_, {:agg, :avg, _, _, _}), do: true
  defp float_arm?(s, {:agg, _, rel, f, _}) when f != nil, do: float_arm?(s, {:ref, [rel], f})
  defp float_arm?(_, _), do: false

  defp related_schema(s, rel), do: s.__schema__(:association, rel).related

  defp both(m, a, b, fun) do
    case {eval(m, a), eval(m, b)} do
      {nil, _} -> nil
      {_, nil} -> nil
      {x, y} -> fun.(x, y)
    end
  end

  defp related?(:==, o), do: o == :eq
  defp related?(:!=, o), do: o != :eq
  defp related?(:<, o), do: o == :lt
  defp related?(:<=, o), do: o in [:lt, :eq]
  defp related?(:>, o), do: o == :gt
  defp related?(:>=, o), do: o in [:gt, :eq]

  # The one order of each kind. There is no clause for two kinds: that is a type error.
  defp order(%mod{} = x, %mod{} = y) when mod in [DateTime, NaiveDateTime, Date, Time], do: mod.compare(x, y)
  defp order(x, y) when is_boolean(x) and is_boolean(y), do: term_order(x, y)

  defp order(x, y) when is_number(x) and is_number(y) and (is_float(x) or is_float(y)), do: term_order(x * 1.0, y * 1.0)

  defp order(x, y) do
    if number?(x) and number?(y),
      do: Decimal.compare(decimal(x), decimal(y)),
      else: term_order(text(x), text(y))
  end

  # Division can give -0.0. Numeric equality, unlike pattern matching, treats it as zero.
  defp term_order(x, y) when x == y, do: :eq
  defp term_order(x, y), do: if(x < y, do: :lt, else: :gt)

  defp number?(v), do: is_number(v) or is_struct(v, Decimal)
  defp decimal(v) when is_float(v), do: Decimal.from_float(v)
  defp decimal(v), do: Decimal.new(v)

  defp text(v) when is_atom(v) and v not in [nil, true, false], do: Atom.to_string(v)
  defp text(v) when is_binary(v), do: v

  defp arith(op, x, y) when is_number(x) and is_number(y), do: apply(Kernel, op, [x, y])
  defp arith(:+, x, y), do: Decimal.add(decimal(x), decimal(y))

  # Of the values there are: a row whose value is missing counts as no row does.
  defp aggregate(values, :count_distinct), do: length(Enum.uniq(values))
  defp aggregate(values, :sum), do: Enum.reduce(values, 0, &arith(:+, &2, &1))
  defp aggregate([], _fun), do: nil

  defp aggregate(values, :avg) do
    sum = values |> Enum.map(&decimal/1) |> Enum.reduce(&Decimal.add/2)
    Decimal.to_float(Decimal.div(sum, length(values)))
  end

  defp aggregate(values, :min), do: Enum.reduce(values, &if(order(&1, &2) == :lt, do: &1, else: &2))
  defp aggregate(values, :max), do: Enum.reduce(values, &if(order(&1, &2) == :gt, do: &1, else: &2))

  defp dig(value, path), do: Enum.reduce(path, value, &(&2 && Map.fetch!(&2, &1)))
end
