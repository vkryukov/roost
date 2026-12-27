defmodule Roost.Verify do
  @moduledoc false
  # @after_verify keeps cross-schema checks out of the compilation dependency graph.
  alias Roost.{Args, Check, Schema}

  def schema!(schema) do
    derives = schema.__roost__(:derives)

    for field <- schema.__schema__(:fields),
        do: type!(schema.__schema__(:type, field), :field, "#{inspect(schema)}.#{field}")

    for d <- derives, do: type!(d.type, :field, "#{inspect(schema)}.#{d.name}")

    # Check each calculation before following references to it from another.
    for d <- derives, d.expr != nil do
      at = "#{inspect(schema)}.derive #{d.name}"
      args!(d.args, at, Roost.Expr.args(d.expr))
      Check.run(schema, d.expr, {:derive, d}, at, specs: d.args)
    end

    for d <- derives, f <- d.from, do: computed!(schema, f, [d.name])

    for {kind, abilities, e} <- schema.__roost__(:rules),
        do: Check.run(schema, e, :rule, "#{inspect(schema)}.#{kind} #{inspect(abilities)}", specs: [])

    for {field, e} <- schema.__roost__(:hidden) do
      # Masks apply to stored columns, before a calculation sees them.
      if Schema.derived(schema, field),
        do: fail("hide #{field}", "#{field} is not a column; hide the columns it is computed from")

      Schema.column!(schema, field, "hide #{field}:")
      Check.run(schema, e, :rule, "#{inspect(schema)}.hide #{field}", specs: [])
    end

    for field <- schema.__schema__(:primary_key) ++ List.wrap(schema.__roost__(:tenant)),
        do: Check.key!(schema.__schema__(:type, field), "#{inspect(schema)}.#{field}")

    for %{fields: fields} <- schema.__roost__(:indexes),
        field <- fields,
        do: Schema.column!(schema, field, "an index of")

    keys!(schema)
    :ok
  end

  # A relationship reveals the key it joins on, and every read needs the primary key, so a mask on
  # either would hide nothing. A key is checked from both ends: the far one may have no belongs_to.
  defp keys!(schema) do
    for pk <- schema.__schema__(:primary_key) do
      Schema.query_field!(schema, pk, "the primary key")
      unmasked!(schema, pk, "it is the primary key")
    end

    associations = for name <- schema.__schema__(:associations), do: {name, schema.__schema__(:association, name)}

    for {name, assoc} <- associations, {owner_key, related, related_key} <- joins(assoc) do
      why = "#{inspect(schema)}.#{name} joins on it"
      Schema.query_field!(schema, owner_key, "preloading #{name}")
      unmasked!(schema, owner_key, why)

      if Schema.schema?(related) do
        unmasked!(related, related_key, why)
        here = schema.__schema__(:type, owner_key)
        there = related.__schema__(:type, related_key)
        where = "#{inspect(schema)}.#{name}"

        # A join table links two independent keys. They may have different types.
        case assoc do
          %Ecto.Association.ManyToMany{join_through: join, join_keys: [{left, _}, {right, _}]} ->
            Check.key!(here, where)
            Check.key!(there, where)
            # A named table has no Ecto metadata. A protected join schema cannot be preloaded.
            if is_atom(join) and not Roost.Strict.protected?(join) and function_exported?(join, :__schema__, 2) do
              Check.join!(here, join.__schema__(:type, left), where)
              Check.join!(there, join.__schema__(:type, right), where)
            end

          _ ->
            Check.join!(here, there, where)
        end

        if there == :integer and not Check.key?(related, related_key) do
          fail(
            where,
            "declare #{inspect(related)}.#{related_key} as :id or give it a local association so direct comparisons stay exact"
          )
        end
      end
    end

    # Which rows a relationship loads, and in what order, tells what it filters or sorts by.
    for {name, %{related: related} = assoc} <- associations,
        Schema.schema?(related),
        column <- Keyword.keys(assoc.where) ++ sorted_by(Map.get(assoc, :preload_order, [])),
        do: unmasked!(related, column, "#{inspect(schema)}.#{name} filters or sorts by it")
  end

  defp sorted_by(order) when is_list(order) do
    Enum.flat_map(order, fn
      {_dir, column} when is_atom(column) -> [column]
      column when is_atom(column) -> [column]
      _ -> []
    end)
  end

  # A function that builds the order says nothing until it runs.
  defp sorted_by(_), do: []

  # A `through` joins on the keys of its steps, which are relationships of their own.
  defp joins(%Ecto.Association.HasThrough{}), do: []

  defp joins(%Ecto.Association.ManyToMany{join_keys: [{_, owner_key}, {_, related_key}], related: related}),
    do: [{owner_key, related, related_key}]

  defp joins(%{owner_key: owner_key, related: related, related_key: related_key}),
    do: [{owner_key, related, related_key}]

  defp unmasked!(schema, field, why) do
    if List.keymember?(schema.__roost__(:hidden), field, 0),
      do: fail("hide #{field}", "#{inspect(schema)}.#{field} cannot be hidden: #{why}, which would reveal it")
  end

  # Elixir-computed fields may be computed from each other, but not in a circle.
  defp computed!(schema, name, [parent | _] = stack) do
    if name in stack, do: fail("derive #{name}, from:", "cyclic reference to #{inspect(schema)}.#{name}")

    case Schema.derived(schema, name) do
      nil ->
        Schema.column!(schema, name, "derive #{parent}, from:")
        Schema.query_field!(schema, name, "derive #{parent}, from:")

      %{with: nil} = d ->
        Schema.derive_args!(d, [], "derive #{parent}, from:")

      %{from: from} ->
        Enum.each(from, &computed!(schema, &1, [name | stack]))
    end
  end

  defp fail(where, msg), do: raise(ArgumentError, "#{where}: #{msg}")

  # A body may have a gate and result type but no schema. Only row
  # operations need the cross-schema checks below.
  def domain!(domain) do
    for op <- domain.__roost__(:operations) do
      at = "#{inspect(domain)}.#{op.name}"
      if op.allow != true, do: Check.run(nil, op.allow, :gate, "#{at}: allow:")
      args!(op.args, at, op.expression_args)
      if op.run, do: type!(op.returns, :result, "#{at} returns")

      if op.kind != :action do
        unless Schema.schema?(op.schema), do: fail(at, "#{inspect(op.schema)} is not a Roost schema")
        if op.kind == :read, do: read!(op), else: write!(at, op)
        if op.ability != :read, do: ability!(domain, op, at)
      end

      if op.load not in [nil, []] do
        # A custom write can return a different schema from its target.
        row = if op.run, do: Roost.Operation.row_type(op.returns), else: op.schema
        unless row, do: fail(at, "load: needs returns: to name a Roost schema or a list of one")
        if op.run, do: Schema.primary_key!(row, "#{at}: load:")
        loads!(domain, row, Roost.Query.merge_loads(row, op.load), "#{op.name}: load:")
      end
    end

    :ok
  end

  defp args!(specs, at, expression_args \\ []) do
    for {name, spec} <- specs do
      where = "#{at}.#{name}"
      type!(spec.type, :argument, where)
      Args.check_default!(name, spec, where)

      if name in expression_args and not Check.valid_argument?(spec.type, spec.default),
        do: fail(where, "default: is outside the range of #{inspect(spec.type)} in an expression")
    end
  end

  # Modules are available after compilation. An input must cast, a result
  # can also be a struct, and each field of an object has its own contract.
  defp type!({:object, specs}, :argument, at), do: args!(specs, at)

  defp type!({:map, fields}, :result, at) when is_list(fields) do
    for {k, t} <- fields, do: type!(if(is_list(t), do: t[:type], else: t), :result, "#{at}.#{k}")
  end

  defp type!({kind, inner}, role, at) when kind in [:array, :map], do: type!(inner, role, at)

  # Ecto checks stored codes before names. Every choice offered by the manifest
  # must cast back to itself, including in a list or a nested argument.
  defp type!({:parameterized, {Ecto.Enum, _}} = type, role, at) when role in [:field, :argument] do
    for name <- Ecto.Enum.values(%{value: type}, :value) do
      unless Args.choice?(name),
        do: fail(at, "enum choices need nonblank atom names other than nil, true or false, got #{inspect(name)}")

      text = Atom.to_string(name)
      {:ok, actual} = Ecto.Type.cast(type, text)

      if actual != name,
        do: fail(at, "#{inspect(text)} casts to #{inspect(actual)}. Give that choice a different stored value")
    end
  end

  defp type!(_, :field, _), do: :ok
  defp type!({:one_of, _}, _, _), do: :ok
  defp type!(:ok, :result, _), do: :ok

  defp type!(type, role, at) do
    unless known?(type, role), do: fail(at, "unknown #{role} type #{inspect(type)}")
  end

  defp known?({:parameterized, {mod, _}}, :argument), do: exports?(mod, :cast, 2)

  defp known?(type, role) do
    Ecto.Type.base?(type) or exports?(type, :cast, 1) or (role == :result and exports?(type, :__struct__, 0))
  end

  defp exports?(mod, fun, arity), do: is_atom(mod) and Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)

  defp read!(%{name: name, schema: schema} = op) do
    if op.by, do: Check.key!(Schema.scalar!(schema, op.by, "#{name}: by:"), "#{name}: by")
    if op.where, do: Check.run(schema, op.where, :read, "#{name}: where", specs: op.args)
    for {_dir, e} <- Roost.Query.order(op.order_by), do: Check.run(schema, e, :order, "#{name}: order_by", specs: [])
  end

  defp write!(at, %{name: name, schema: schema} = op) do
    create? = op.kind == :create

    if create?,
      do: Schema.keys!(schema, "#{at}: a write"),
      else: Schema.primary_key!(schema, "#{at}: a write")

    for f <- op.accept do
      Schema.scalar!(schema, f, "#{name}: accept:")
      Schema.written!(schema, f, if(create?, do: :create, else: :update), "#{name}: accept:")
    end

    if op.conflict != [], do: Schema.unique!(schema, op.conflict, "#{name}: conflict:")

    for {f, e} <- op.replace do
      Schema.written!(schema, f, :update, "#{name}: replace:")
      if e != {:new, f}, do: Check.run(schema, e, {:set, f}, "#{name}: replace: #{f}", specs: op.args, new: true)
    end

    origin =
      cond do
        is_nil(op.transition) -> :where
        match?({:op, :in, _}, op.where) -> :from
        true -> "from/where"
      end

    if op.where, do: Check.run(schema, op.where, :rule, "#{name}: #{origin}", specs: op.args, new: create?)
    if op.ensure, do: Check.run(schema, op.ensure, :rule, "#{name}: ensure", specs: op.args)
    for {f, e} <- op.set, do: Check.run(schema, e, {:set, f}, "#{name}: set: #{f}", specs: op.args, row: not create?)
  end

  defp ability!(domain, op, at) do
    stale_rule!(domain, op)

    unless Roost.Rules.permitted?(op.schema, op.ability) do
      action = if op.kind == :read, do: "read a row", else: "run it"
      IO.warn("#{at}: no permit in #{inspect(op.schema)} names it, so no one can #{action}", [])
    end
  end

  # merge_loads has already resolved each relationship into a child query.
  defp loads!(domain, schema, loads, where) do
    Enum.each(loads, fn
      {:can, names} ->
        for op <- names, do: can_op!(domain, schema, op)

      {name, nested} ->
        if derived = Schema.derived(schema, name) do
          Schema.derive_args!(derived, nested, where)
        else
          at = "#{where} #{name}:"
          for e <- nested.wheres, do: Check.run(nested.schema, e, :read, "#{at} where", specs: [])
          for {_, e} <- nested.order_by, do: Check.run(nested.schema, e, :order, "#{at} order_by", specs: [])
          loads!(domain, nested.schema, nested.load, at)
        end
    end)
  end

  def can_op!(domain, schema, name) do
    op = domain.__roost__(:operation, name)

    if op.kind in [:read, :action, :create],
      do: raise(ArgumentError, "can: #{name} is not a write on a row. Choose an operation on an existing row")

    if op.schema != schema, do: raise(ArgumentError, "can: #{name} is an operation on #{inspect(op.schema)}")

    if op.where && Roost.Expr.args(op.where) != [],
      do: raise(ArgumentError, "can: #{name}'s precondition reads its arguments")

    op
  end

  # Once an operation names an ability other than its own name, a rule that still names the operation
  # no longer applies to it, and a forbid would fail open. Such a rule is refused even when
  # another operation has that name as its ability: the rule cannot say which one it meant.
  defp stale_rule!(domain, %{ability: ability, name: name} = op) when ability != name do
    for {kind, abilities, _} <- op.schema.__roost__(:rules), name in abilities do
      raise ArgumentError,
            "#{inspect(domain)}.#{name}: its ability is #{inspect(ability)}, but " <>
              "#{kind} #{inspect(abilities)} in #{inspect(op.schema)} names the operation; " <>
              "name the ability #{inspect(ability)} in the rule instead"
    end

    :ok
  end

  defp stale_rule!(_domain, _op), do: :ok
end
