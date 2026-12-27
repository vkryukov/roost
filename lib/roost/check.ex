defmodule Roost.Check do
  @moduledoc false
  # One walk for declarations and calls. A call supplies the facts a declaration
  # cannot know. A skipped arm still has names, types and aggregate dependencies,
  # but needs no values from the caller. Only checked expressions reach SQL.
  alias Roost.{Expr, Schema, Scope}
  # `up` is how many rows out of its own the expression looks, through parent().
  defstruct [:type, :expr, order_sensitive?: false, join?: false, key?: false, pending: [], up: 0]

  @whole [:integer, :id]
  @numbers [:float | @whole]
  @time [:utc_datetime, :utc_datetime_usec, :naive_datetime, :naive_datetime_usec]
  @ordered [:string, :date, :time, Ecto.UUID | @time] ++ @numbers
  @comparisons [:==, :!=, :<, :>, :<=, :>=]
  @arithmetic [:+, :-, :*, :/]
  @gate [:and, :or, :not, :is_nil, :in, :coalesce, :if, :+, :-, :*] ++ @comparisons
  @units ~w(week day hour minute second)
  @all_units ~w(year month millisecond microsecond) ++ @units

  def run(schema, e, use, where, opts \\ []) do
    c = %{
      schema: schema,
      use: use,
      where: where,
      stack: [],
      # Inside exists or an aggregate, the walk of the row it is about; and how far out parent() has led.
      parent: nil,
      up: 0,
      new?: opts[:new] == true,
      # What a create sets is known before there is a row.
      row?: opts[:row] != false,
      aggregate_input?: false,
      declaration?: is_nil(opts[:scope]),
      specs: opts[:specs],
      args: opts[:args] || %{},
      scope: opts[:scope]
    }

    v =
      case use do
        {:set, field} ->
          type = Schema.written!(schema, field, if(c.row?, do: :update, else: :create), where)
          e = if Expr.expression?(e), do: e, else: {:lit, e}
          assign(c, e, type)

        {:derive, d} ->
          derive(c, d, nil)

        :load ->
          walk(c, e)

        kind when kind in [:order, :page_order] ->
          v = walk(c, e)
          v = if v.type == :bytes, do: typed(c, v, :string), else: v
          unless sortable?(v.type), do: fail(c, "cannot sort by #{label(e)} of type #{show(v.type)}")
          v

        _ ->
          condition(c, e)
      end

    if v.order_sensitive? and use not in [:read, :order, :load] and not match?({:derive, _}, use),
      do: fail(c, "#{label(e)} depends on an order-sensitive sum or average")

    v
  end

  def sortable?(t), do: t in @ordered or t == :boolean or enum?(t)
  def comparable?(t), do: sortable?(t) or t == :binary

  # A standalone read must recognize a key without discovering its callers.
  def key?(schema, field) do
    schema.__schema__(:type, field) == :id or field == schema.__roost__(:tenant) or
      field in schema.__schema__(:primary_key) or
      Enum.any?(schema.__schema__(:associations), fn a ->
        Map.get(schema.__schema__(:association, a), :owner_key) == field
      end)
  end

  def key!(t, where) do
    unless comparable?(t) and t != :float, do: raise(ArgumentError, "#{where}: expected an exact key, got #{show(t)}")
  end

  defp node(type, expr, children \\ []) do
    join? = not match?({:lit, _}, expr) and Enum.any?(children, & &1.join?)
    up = children |> Enum.map(& &1.up) |> Enum.max(fn -> 0 end)
    depend(%__MODULE__{type: type, expr: expr, join?: join?, up: up}, children)
  end

  # What reads a row carries which one, so that everything built of it is typed, folded and negated as usual.
  defp about(%{up: 0}, v), do: v
  defp about(%{up: n}, v), do: %{v | expr: {:up, n, v.expr}, up: n + v.up}

  # The walk of a related row, whose parent() is this one.
  defp inside(c, schema), do: %{c | schema: schema, new?: false, parent: %{c | up: 0}, up: 0}
  # What a condition looks out of is no longer out of the exists or aggregate that holds it.
  defp closed(v, condition), do: %{v | up: max(condition.up - 1, 0)}

  # A fold keeps the SQL needs of its result, but the ordering risk of every input.
  defp depend(v, inputs) do
    if Enum.any?(inputs, & &1.order_sensitive?), do: %{v | order_sensitive?: true}, else: v
  end

  defp lit(v), do: node(kind(v), {:lit, v})
  defp known?(v), do: match?({:lit, _}, v.expr)
  defp absent?(v), do: v.expr == {:lit, nil}
  defp skip(c, true), do: %{c | scope: nil}
  defp skip(c, false), do: c

  defp condition(c, e) do
    v = walk(c, e)

    cond do
      match?({:lit, _}, e) and v.type != :boolean ->
        fail(
          c,
          "expected a boolean condition, got #{if c.declaration?, do: inspect(elem(e, 1)), else: show(v.type)}"
        )

      v.type in [:boolean, :unknown, nil] ->
        v

      true ->
        fail(c, "#{label(e)} is of type #{show(v.type)}, not a condition")
    end
  end

  # Names and scope
  defp walk(c, e, hint \\ nil)

  defp walk(%{use: :gate} = c, e, _)
       when elem(e, 0) not in [:lit, :actor, :scope] and
              (elem(e, 0) != :op or elem(e, 1) not in @gate) do
    fail(c, "has #{label(e)}, and a gate reads only facts of the scope: no row, argument or time")
  end

  defp walk(%{row?: false} = c, e, _) when elem(e, 0) in [:ref, :call, :exists, :agg, :parent],
    do: fail(c, "reads #{Expr.format(e)}, and a create has no row yet: set: reads the caller, arg. and now()")

  defp walk(_c, {:lit, v}, _), do: lit(v)

  defp walk(c, {which, path}, _) when which in [:actor, :scope] do
    if c.scope do
      path = if which == :actor, do: [:actor | path], else: path

      try do
        lit(Scope.fetch!(c.scope, path))
      rescue
        e in ArgumentError -> fail(c, e.message)
      end
    else
      node(:unknown, :deferred)
    end
  end

  defp walk(c, {:arg, [name | rest]}, _) do
    spec = c.specs && c.specs[name]
    if c.specs && !spec, do: fail(c, "there is no argument #{name}; arg. reads what args: declares")
    type = if spec && rest == [], do: spec.type, else: :unknown

    if c.scope do
      v =
        Enum.reduce([name | rest], c.args, fn
          _, nil -> nil
          key, map when is_map_key(map, key) -> Map.fetch!(map, key)
          key, _ -> fail(c, "a rule reads arg.#{key}, which is missing")
        end)

      if type == :unknown, do: lit(v), else: typed(c, lit(v), type)
    else
      node(type, :deferred)
    end
  end

  defp walk(%{new?: false} = c, {:new, field}, _),
    do: fail(c, "new.#{field} is the row a create would have added; only its replace: and where: read it")

  defp walk(c, {:new, field}, _) do
    type = c.schema.__schema__(:type, field) || fail(c, "#{inspect(c.schema)} has no column #{field}")
    %{node(type, {:new, field}) | key?: key?(c.schema, field)}
  end

  defp walk(c, {:ref, path, field}, _) do
    schema = Enum.reduce(path, c.schema, fn rel, s -> relation(%{c | schema: s}, rel, :one) end)

    case Schema.derived(schema, field) do
      nil ->
        if c.aggregate_input? and List.keymember?(schema.__roost__(:hidden), field, 0),
          do: fail(c, "aggregate input reads a field with a hide rule: #{field}")

        type = schema.__schema__(:type, field) || fail(c, "#{inspect(schema)} has no field #{field}")
        about(c, %{node(type, {:ref, path, field}) | key?: key?(schema, field), join?: path != []})

      d when path == [] ->
        derive(c, d, [])

      d ->
        v = derive(%{c | schema: schema, up: 0}, d, [])
        about(c, %{node(v.type, {:related, path, v}, [v]) | join?: true})
    end
  end

  defp walk(%{parent: nil} = c, {:parent, _} = e, _),
    do: fail(c, "#{Expr.format(e)} is about the row that an exists or an aggregate belongs to, and is outside of one")

  defp walk(%{aggregate_input?: true} = c, {:parent, _}, _), do: fail(c, "aggregate input cannot read parent()")

  # A skipped arm stays skipped: its facts are not asked for.
  defp walk(c, {:parent, e}, hint), do: walk(%{c.parent | up: c.up + 1, scope: c.scope}, e, hint)

  defp walk(c, {:call, name, args}, _) do
    d = Schema.derived(c.schema, name) || fail(c, "#{inspect(c.schema)} has no derived field #{name}")
    derive(c, d, args)
  end

  defp walk(c, {:exists, rel, e}, _) do
    test = condition(inside(c, relation(c, rel, :any)), e)
    about(c, closed(%{node(:boolean, {:exists, rel, test}, [test]) | join?: false}, test))
  end

  defp walk(c, {:agg, fun, rel, field, filter}, _) do
    schema = relation(c, rel, :any)
    filter = if filter, do: condition(inside(c, schema), filter), else: lit(true)
    # Keep the checked body alongside its name. Check every dependency before folding,
    # including a skipped path or a nested call with default arguments.
    input =
      if d = field && Schema.derived(schema, field),
        do: derive(%{inside(c, schema) | aggregate_input?: true}, d, [])

    t = if input, do: input.type, else: field && schema.__schema__(:type, field)

    type =
      cond do
        fun == :count and is_nil(field) ->
          :integer

        !t ->
          fail(c, "#{fun}(#{rel}.#{field}): #{inspect(schema)} has no field #{field}")

        true ->
          case Expr.aggregate_type(fun, t) do
            {:ok, type} -> type
            {:error, msg} -> fail(c, "#{fun}(#{rel}.#{field}): #{msg}")
          end
      end

    sensitive = filter.order_sensitive? or (fun in [:sum, :avg] and t in [:float, :decimal])
    v = node(type, {:agg, fun, rel, {field, input}, filter})
    about(c, closed(%{v | join?: true, order_sensitive?: sensitive}, filter))
  end

  # Conditions and branches. Folding keeps the dependency of every arm.
  defp walk(c, {:op, op, [a, b]}, _) when op in [:and, :or] do
    a = condition(c, a)
    skip = known?(a) and if op == :or, do: a.expr == {:lit, true}, else: a.expr != {:lit, true}
    b = condition(skip(c, skip), b)

    expr =
      cond do
        skip -> {:lit, op == :or}
        known?(a) and known?(b) -> {:lit, b.expr == {:lit, true}}
        true -> {:op, op, [a, b]}
      end

    node(:boolean, expr, [a, b])
  end

  # Even a double negative is a boolean when projected from a nullable field.
  defp walk(c, {:op, :not, [{:op, :not, [a]}]}, _) do
    v = condition(c, a)
    expr = if known?(v), do: {:lit, v.expr == {:lit, true}}, else: {:predicate, v}
    node(:boolean, expr, [v])
  end

  defp walk(c, {:op, :not, [a]}, _), do: negate(condition(c, a))

  defp walk(c, {:op, :is_nil, [a]}, _) do
    a = walk(c, a)
    a = if a.type == :bytes, do: typed(c, a, :binary), else: a
    if a.type == :atom and row?(a), do: fail(c, "atom branches on a row need an enum")
    e = if known?(a), do: {:lit, absent?(a)}, else: {:op, :is_nil, [a]}
    node(:boolean, e, [a])
  end

  defp walk(c, {:op, :if, [test, a, b]}, hint) do
    test = condition(c, test)
    yes = test.expr == {:lit, true}
    a = walk(skip(c, known?(test) and !yes), a, hint)
    b = walk(skip(c, yes), b, hint)
    branch(c, :if, [test], a, b, hint, if(known?(test), do: yes))
  end

  defp walk(c, {:op, :coalesce, [a, b]}, hint) do
    a = walk(c, a, hint)
    b = walk(skip(c, known?(a) and !absent?(a)), b, hint)
    branch(c, :coalesce, [], a, b, hint, if(known?(a), do: !absent?(a)))
  end

  defp walk(c, {:op, :in, [a, right]}, _) do
    unless match?({k, _} when k in [:lit, :actor, :scope, :arg], right),
      do: fail(c, "in takes a list, or a fact that holds one, on its right side")

    a = walk(c, a)
    list = walk(c, right)

    items =
      case list do
        %{expr: {:lit, vs}} when is_list(vs) ->
          if match?({:lit, _}, right) and nil in vs, do: fail(c, "in has nil in its list")
          Enum.map(Enum.reject(vs, &is_nil/1), &lit/1)

        %{type: {:array, _}} ->
          []

        %{type: :unknown} ->
          []

        %{expr: {:lit, nil}, type: nil} when elem(right, 0) != :lit ->
          []

        _ ->
          fail(c, "in requires a list, #{label(right)} does not hold a list")
      end

    items =
      case list.type do
        {:array, type} ->
          # Even an empty array supplies a type for literals and branches on the left.
          compare(c, :==, a, node(type, :deferred))
          Enum.map(items, &typed(c, &1, type))

        _ when items == [] ->
          # With no element type, still check that equality can use the left operand.
          compare(c, :==, a, node(:unknown, :deferred))
          []

        _ ->
          items
      end

    pairs = Enum.map(items, fn b -> compare(c, :==, a, b) end)

    e =
      cond do
        !known?(list) -> :deferred
        Enum.any?(pairs, &(&1.expr == {:lit, true})) -> {:lit, true}
        Enum.all?(pairs, &(&1.expr == {:lit, false})) -> {:lit, false}
        true -> {:op, :in, pairs}
      end

    node(:boolean, e, [a])
  end

  defp walk(c, {:op, op, [a, b]}, _) when op in @comparisons do
    if a == {:lit, nil} or b == {:lit, nil}, do: fail(c, "use is_nil/1 to test for a missing value")
    compare(%{c | where: "#{c.where} (#{label(a)} #{op} #{label(b)})"}, op, walk(c, a), walk(c, b))
  end

  defp walk(c, {:op, op, [a, b]}, _) when op in @arithmetic or op == :<> do
    {a, b} = {walk(c, a), walk(c, b)}
    t = pair(c, op, a, b)
    {a, b} = {operand(c, a, t), operand(c, b, t)}

    e =
      cond do
        absent?(a) or absent?(b) ->
          {:lit, nil}

        known?(a) and known?(b) ->
          {:lit, x} = a.expr
          {:lit, y} = b.expr
          {:lit, fold(c, op, x, y)}

        true ->
          {:op, op, [a, b]}
      end

    node(t, e, [a, b])
  end

  defp walk(c, {:op, :contains, [a, b]}, _) do
    if a == {:lit, nil} or b == {:lit, nil}, do: fail(c, "use is_nil/1 to test for a missing value")
    {a, b} = {walk(c, a), walk(c, b)}
    t = pair(c, :contains, a, b)
    {x, y} = {typed(c, a, t), typed(c, b, t)}

    e =
      cond do
        absent?(x) or absent?(y) -> {:lit, false}
        known?(x) and known?(y) -> {:lit, String.contains?(elem(x.expr, 1), elem(y.expr, 1))}
        true -> {:op, :contains, [x, y]}
      end

    node(:boolean, e, [a, b])
  end

  # Never folded: Elixir and each database lower different letters, and two sides of one comparison must agree.
  defp walk(%{row?: false} = c, {:op, :lower, _}, _),
    do: fail(c, "lower() is the database's, and what a create sets is known before it is asked. Use validate:")

  defp walk(c, {:op, :lower, [a]}, _) do
    a = walk(c, a)
    unless text?(a.type), do: fail(c, "lower takes text, got #{show(a.type)}")
    a = typed(c, a, :string)
    node(:string, if(absent?(a), do: {:lit, nil}, else: {:op, :lower, [a]}), [a])
  end

  defp walk(c, {:op, :now, []}, _), do: clock(c)

  defp walk(c, {:op, :ago, [n, unit]}, _) do
    u = to_string(unit)
    if u not in @all_units, do: fail(c, "ago takes one of #{Enum.join(@all_units, ", ")}, got #{inspect(unit)}")
    n = walk(c, n)
    unless n.type in [:unknown, nil | @whole], do: fail(c, "ago takes an integer count")
    now = clock(c)

    cond do
      absent?(n) ->
        depend(lit(nil), [n])

      known?(n) and known?(now) ->
        {:lit, dt} = now.expr
        {:lit, count} = n.expr

        shift =
          case u do
            "millisecond" -> {:microsecond, {-count * 1000, 6}}
            "microsecond" -> {:microsecond, {-count, 6}}
            _ -> {String.to_existing_atom(u), -count}
          end

        depend(lit(DateTime.shift(dt, [shift])), [n])

      !row?(n) and !known?(now) ->
        depend(now, [n])

      u not in @units ->
        fail(c, "ago counts #{u}s only by a literal or a fact, not by a column")

      now.type == :utc_datetime_usec and not valid?(:utc_datetime, elem(now.expr, 1)) ->
        fail(c, "ago by a column requires a whole-second clock")

      true ->
        node(:utc_datetime, {:op, :ago, [n, u]}, [n])
    end
  end

  defp walk(c, _, _), do: fail(c, "expected an expression")

  defp fold(_, :<>, x, y), do: x <> y
  defp fold(_, :/, _, y) when y == 0, do: nil

  defp fold(c, op, x, y) do
    apply(Kernel, op, [x, y])
  rescue
    ArithmeticError -> fail(c, "numeric value out of range")
  end

  defp clock(%{scope: nil}), do: node(:utc_datetime, :deferred)

  defp clock(c) do
    v = lit(Scope.now(c.scope))

    if v.type not in [:utc_datetime, :utc_datetime_usec] or !valid?(v.type, elem(v.expr, 1)),
      do: fail(c, "expected a UTC clock")

    v
  end

  defp relation(%{aggregate_input?: true} = c, rel, _),
    do: fail(c, "aggregate input cannot traverse relationship #{rel}")

  defp relation(c, rel, cardinality) do
    if match?({:set, _}, c.use), do: fail(c, "may only read the row's own columns")

    case Schema.relationship(c.schema, rel, cardinality) do
      {:error, msg} ->
        fail(c, msg)

      {:ok, assoc} ->
        schema = assoc.related
        unless Schema.schema?(schema), do: fail(c, "#{inspect(schema)} is not a Roost schema")
        join!(c.schema.__schema__(:type, assoc.owner_key), schema.__schema__(:type, assoc.related_key), c.where)
        schema
    end
  end

  def join!(x, y, where) do
    key!(x, where)
    key!(y, where)
    pair(%{where: where}, :==, node(x, :key), node(y, :key))
  end

  defp push(c, key) do
    if key in c.stack, do: fail(c, "cyclic reference to #{inspect(elem(key, 0))}.#{elem(key, 1)}")
    %{c | stack: [key | c.stack], new?: false}
  end

  defp derive(c, %{expr: nil, name: name}, _),
    do: fail(c, "#{name} is computed in Elixir and cannot be used in an expression")

  defp derive(%{aggregate_input?: true} = c, %{args: [_ | _], name: name}, _),
    do: fail(c, "aggregate input #{name} cannot take arguments")

  defp derive(c, d, given) do
    c = push(c, {c.schema, d.name})

    args = if given, do: Schema.derive_args!(d, given, c.where)

    # A derived field means the same wherever it is read, so it has no parent.
    body = assign(%{c | specs: d.args, args: args, parent: nil}, d.expr, d.type)
    if d.type == :boolean, do: node(:boolean, {:predicate, body}, [body]), else: body
  end

  defp assign(c, e, type) do
    v = if type == :boolean and match?({:derive, _}, c.use), do: condition(c, e), else: walk(c, e, type)

    cond do
      e == {:lit, nil} and match?({:set, _}, c.use) ->
        %{v | type: type}

      type == :decimal and v.type == type and match?({:agg, _, _, _, _}, v.expr) and not match?({:set, _}, c.use) ->
        v

      true ->
        pair(c, :assign, node(type, :destination), v)
        typed(c, v, type)
    end
  end

  defp branch(c, op, prefix, a, b, hint, chosen) do
    t = pair(c, :branch, a, b)

    t =
      cond do
        t == :atom and enum?(hint) -> hint
        t == :bytes and hint in [:binary, :string, Ecto.UUID] -> hint
        true -> t
      end

    a = typed(c, a, t)
    b = typed(c, b, t)
    args = prefix ++ [a, b]

    cond do
      absent?(a) and absent?(b) ->
        node(t, {:lit, nil}, args)

      is_nil(chosen) ->
        node(t, {:op, op, args}, args)

      true ->
        {selected, other} = if chosen, do: {a, b}, else: {b, a}
        # An outer comparison may still tell us that both arms must be
        # enum members, valid UTF-8, or UUIDs, even when the choice is known.
        pending = if t in [:atom, :bytes], do: [other | selected.pending], else: []
        depend(%{selected | pending: pending}, args)
    end
  end

  # D2. Work on checked terms so a rewrite cannot introduce a fact lookup,
  # lose a dependency of a skipped arm, or change either operand's precision.
  @inverse %{==: :!=, !=: :==, <: :>=, >=: :<, >: :<=, <=: :>, contains: :lacks, lacks: :contains}

  def negate(v), do: %{v | type: :boolean, expr: negative(v)}

  defp negative(%{expr: {:lit, value}}), do: {:lit, value != true}
  defp negative(%{expr: {:predicate, body}}), do: negative(body)
  defp negative(%{expr: {:op, :not, [a]}}), do: {:predicate, a}
  defp negative(%{expr: {:op, :and, args}}), do: {:op, :or, Enum.map(args, &negate/1)}
  defp negative(%{expr: {:op, :or, args}}), do: {:op, :and, Enum.map(args, &negate/1)}

  defp negative(%{expr: {:op, op, args}} = v) when is_map_key(@inverse, op) do
    # Keep the comparison with its null checks in a single DML subquery.
    cmp = %{v | expr: {:op, Map.fetch!(@inverse, op), args}}
    {:predicate, Enum.reduce(args, cmp, &or_missing/2)}
  end

  defp negative(%{expr: {:op, op, _}} = v) when op in [:is_nil, :in], do: {:op, :not, [v]}
  defp negative(%{expr: {:exists, _, _}} = v), do: {:op, :not, [v]}
  defp negative(%{expr: {:up, _, {:exists, _, _}}} = v), do: {:op, :not, [v]}

  defp negative(%{expr: {:up, n, {kind, _, _} = e}} = v) when kind in [:related, :absent_or],
    do: {:up, n, negative(%{v | expr: e})}

  defp negative(%{expr: {:related, path, body}}), do: {:absent_or, path, negate(body)}
  # The related value itself may be nil. Its use as a condition is always boolean,
  # even if folding a branch or expanding a derive brought the two negations together.
  defp negative(%{expr: {:absent_or, path, body}} = v),
    do: {:predicate, %{v | expr: {:related, path, negate(body)}}}

  defp negative(v) do
    # A nullable boolean is false as a condition when it is missing.
    cmp = node(:boolean, {:op, :==, [v, lit(false)]}, [v])
    {:predicate, or_missing(v, cmp)}
  end

  defp or_missing(%{expr: {:lit, _}}, cmp), do: cmp

  defp or_missing(side, cmp) do
    missing = node(:boolean, {:op, :is_nil, [side]}, [side])
    node(:boolean, {:op, :or, [cmp, missing]}, [cmp, missing])
  end

  defp compare(c, op, a, b) do
    t = pair(c, if(c.use == :cursor and op not in [:==, :!=], do: :cursor, else: op), a, b)
    t = if t == :bytes and (row?(a) or row?(b)), do: if(op in [:==, :!=], do: :binary, else: :string), else: t
    if t == :atom and (row?(a) or row?(b)), do: fail(c, "atom branches on a row need an enum")
    # Keep a known fractional instant intact. The emitter compares the bare
    # seconds column with the correct boundary for each operator.
    {x, y} =
      if t in @time and (known?(a) or known?(b)) do
        {instant(c, a, t), instant(c, b, t)}
      else
        {typed(c, a, t), typed(c, b, t)}
      end

    expr =
      cond do
        absent?(a) or absent?(b) ->
          {:lit, false}

        known?(x) and known?(y) and t not in (@time ++ [:date, :time]) ->
          {:lit, apply(Kernel, op, [elem(x.expr, 1), elem(y.expr, 1)])}

        true ->
          {:op, op, [x, y]}
      end

    node(:boolean, expr, [a, b])
  end

  defp row?(%{expr: {:lit, _}}), do: false
  defp row?(%{expr: :deferred}), do: false
  defp row?(%{expr: {:op, _, args}}), do: Enum.any?(args, &row?/1)
  defp row?(%{expr: {:cast, v}}), do: row?(v)
  defp row?(_), do: true

  defp pair(c, op, a, b) do
    case unify(op, a, b) do
      :storage_only ->
        case c.use do
          {:set, _} -> fail(c, "set: cannot assign #{show(a.type)}. Use accept: or a changeset on a declared update")
          _ -> fail(c, "cannot derive #{show(a.type)} from this expression")
        end

      :error ->
        msg =
          if op == :assign,
            do: "expected #{show(a.type)}, got #{show(b.type)}",
            else: "cannot #{verb(op)} #{show(a.type)} with #{show(b.type)}"

        fail(c, msg)

      type ->
        type
    end
  end

  defp verb(:contains), do: "search"
  defp verb(op) when op in @comparisons, do: "compare"
  defp verb(_), do: "combine"

  # The only pair table. :unknown means a fact to bind on a call. An untyped
  # binary is bytes until a peer or destination gives it a more specific type.
  defp unify(op, a, b) do
    {x, y} = {a.type, b.type}

    cond do
      op in @arithmetic ->
        cond do
          x not in [:unknown, nil | @numbers] or y not in [:unknown, nil | @numbers] -> :error
          op == :/ or :float in [x, y] -> :float
          :unknown in [x, y] -> :unknown
          true -> :integer
        end

      op in [:<>, :contains] ->
        if text?(x) and text?(y), do: :string, else: :error

      op in (@comparisons ++ [:cursor]) and (a.key? or b.key? or :id in [x, y]) and :float in [x, y] ->
        :error

      op == :assign and !comparable?(x) ->
        :storage_only

      op == :assign and x in @whole and y == :float ->
        :error

      x not in [:unknown, nil, :bytes, :atom] and !comparable?(x) ->
        :error

      y not in [:unknown, nil, :bytes, :atom] and !comparable?(y) ->
        :error

      op in [:<, :<=, :>, :>=] and
          Enum.any?([x, y], &(&1 not in [nil, :unknown, :bytes, :atom | @ordered])) ->
        :error

      op in [:<, :<=, :>, :>=] and :atom in [x, y] ->
        :error

      x == y ->
        x

      x in [nil, :unknown] ->
        y

      y in [nil, :unknown] ->
        x

      x in @whole and y in @whole ->
        :integer

      x in @numbers and y in @numbers ->
        :float

      x == :bytes and y in [:string, :binary, Ecto.UUID] ->
        y

      y == :bytes and x in [:string, :binary, Ecto.UUID] ->
        x

      x == :atom and enum?(y) ->
        y

      y == :atom and enum?(x) ->
        x

      enum?(x) and enum?(y) and mapping(x) == mapping(y) ->
        x

      x in @time and y in @time and family(x) == family(y) ->
        cond do
          op == :assign and (known?(b) or b.expr == :deferred) -> x
          op == :assign -> :error
          known?(a) and known?(b) -> if x in [:utc_datetime_usec, :naive_datetime_usec], do: x, else: y
          known?(a) or a.expr == :deferred -> y
          known?(b) or b.expr == :deferred -> x
          true -> :error
        end

      true ->
        :error
    end
  end

  defp text?(t) when t in [nil, :unknown, :bytes, :string], do: true
  defp text?(t), do: enum?(t) and Enum.all?(mapping(t), fn {k, v} -> Atom.to_string(k) == v end)
  defp enum?({:parameterized, {Ecto.Enum, _}}), do: true
  defp enum?(_), do: false
  defp mapping({:parameterized, {Ecto.Enum, p}}), do: p.on_dump
  defp family(t) when t in [:utc_datetime, :utc_datetime_usec], do: :utc
  defp family(_), do: :naive

  defp instant(c, %{expr: {:lit, %{microsecond: {us, _}}}} = v, t)
       when us != 0 and t in [:utc_datetime, :naive_datetime], do: typed(c, v, v.type)

  defp instant(c, v, t), do: typed(c, v, t)

  defp typed(c, %{pending: [_ | _] = arms} = v, t) when t not in [:unknown, :bytes, :atom] do
    Enum.each(arms, &typed(c, &1, t))
    typed(c, %{v | pending: []}, t)
  end

  # An atom or binary branch can get its type from the other side of an outer comparison.
  defp typed(c, %{type: source, expr: {:op, op, args}} = v, t)
       when op in [:coalesce, :if] and source in [:bytes, :atom] and t != source and t != :unknown do
    {prefix, arms} = Enum.split(args, -2)
    %{v | type: t, expr: {:op, op, prefix ++ Enum.map(arms, &typed(c, &1, t))}}
  end

  defp typed(_c, v, :unknown), do: v

  defp typed(c, %{expr: {:lit, x}} = v, t) do
    if c.declaration? and enum?(t) and !valid?(t, x), do: fail(c, "#{inspect(x)} is not a value of the enum")
    # A member-name enum is also text for <>. Validate its spelling.
    x = if t == :string and enum?(v.type) and not is_nil(x), do: Atom.to_string(x), else: x
    unless valid?(t, x), do: fail(c, "invalid value for #{show(t)}")
    convert(c, %{v | expr: {:lit, x}}, t)
  end

  defp typed(_, v, :float) when v.type in @whole, do: cast_float(v)
  defp typed(_, v, t), do: %{v | type: t}

  # SQLite can store a float as an integer. Force real arithmetic, but leave
  # an already-float column bare for indexed comparisons and IN.
  defp operand(c, v, t) do
    if t == :float and v.type == :float and not known?(v), do: cast_float(v), else: typed(c, v, t)
  end

  defp cast_float(v), do: node(:float, {:cast, v}, [v])

  defp convert(c, %{expr: {:lit, v}} = a, t) do
    v =
      cond do
        is_nil(v) -> nil
        t == :float and is_integer(v) -> fold(c, :*, v, 1.0)
        t in [:utc_datetime_usec, :naive_datetime_usec] -> %{v | microsecond: {elem(v.microsecond, 0), 6}}
        t in [:utc_datetime, :naive_datetime, :time] -> %{v | microsecond: {0, 0}}
        true -> v
      end

    %{a | type: t, expr: {:lit, v}}
  end

  # Ecto casts a fractional input to whole seconds by truncating it. For an
  # equality filter, key or cursor that would silently name a different value.
  @precise %{time: :time_usec, naive_datetime: :naive_datetime_usec, utc_datetime: :utc_datetime_usec}

  def cast_external(type, value) do
    source = Map.get(@precise, type, type)

    with {:ok, v} when not is_nil(v) <- Ecto.Type.cast(source, value),
         true <- valid?(type, v) do
      if source == type, do: {:ok, v}, else: Ecto.Type.cast(type, v)
    else
      _ -> :error
    end
  end

  @doc false
  def valid_argument?({:array, _}, nil), do: true

  def valid_argument?({:array, type}, values),
    do: is_list(values) and Enum.all?(values, &valid_argument?(type, &1))

  def valid_argument?(type, value), do: valid?(type, value)

  defp valid?(_, nil), do: true
  defp valid?(:string, v), do: is_binary(v) and String.valid?(v) and not String.contains?(v, <<0>>)
  defp valid?(Ecto.UUID, v), do: is_binary(v) and Ecto.UUID.cast(v) == {:ok, v}
  defp valid?(:float, v), do: is_number(v)
  defp valid?(t, v) when t in @whole, do: is_integer(v) and v in -9_223_372_036_854_775_808..9_223_372_036_854_775_807
  defp valid?(:boolean, v), do: is_boolean(v)
  defp valid?(t, v) when t in [:bytes, :binary], do: is_binary(v)
  defp valid?(:date, %Date{year: y, calendar: Calendar.ISO}), do: y in 1..9999
  defp valid?(:time, %Time{microsecond: {0, _}, calendar: Calendar.ISO}), do: true

  defp valid?(t, %mod{year: year, calendar: Calendar.ISO, microsecond: {us, _}} = v)
       when t in @time and mod in [DateTime, NaiveDateTime] do
    year in 1..9999 and family(t) == family(kind(v)) and (us == 0 or t in [:utc_datetime_usec, :naive_datetime_usec]) and
      (mod == NaiveDateTime or v.time_zone == "Etc/UTC")
  end

  defp valid?(t, _) when t in [:date, :time | @time], do: false
  defp valid?({:parameterized, {Ecto.Enum, p}}, v), do: Map.has_key?(p.on_dump, v)
  defp valid?(_, _), do: true

  defp kind(nil), do: nil
  defp kind(v) when is_boolean(v), do: :boolean
  defp kind(v) when is_atom(v), do: :atom
  defp kind(v) when is_integer(v), do: :integer
  defp kind(v) when is_float(v), do: :float
  defp kind(v) when is_binary(v), do: :bytes
  defp kind(%DateTime{microsecond: {_, precision}}), do: if(precision == 0, do: :utc_datetime, else: :utc_datetime_usec)

  defp kind(%NaiveDateTime{microsecond: {_, precision}}),
    do: if(precision == 0, do: :naive_datetime, else: :naive_datetime_usec)

  defp kind(%Date{}), do: :date
  defp kind(%Time{}), do: :time
  defp kind(%Decimal{}), do: :decimal
  defp kind(v) when is_list(v), do: :list
  defp kind(_), do: :other

  defp show({:parameterized, {Ecto.Enum, _}}), do: "enum"
  defp show(:bytes), do: "binary"
  defp show(t), do: inspect(t)
  defp label({:ref, _, _} = e), do: Expr.format(e)
  defp label({k, _} = e) when k in [:actor, :scope, :arg, :new], do: Expr.format(e)
  defp label({:op, op, _}), do: "#{op}()"
  defp label({:parent, e}), do: "parent(#{label(e)})"
  defp label({:call, name, _}), do: "#{name}()"
  defp label(_), do: "value"
  defp fail(c, msg), do: raise(ArgumentError, "#{c.where}: #{msg}")
end
