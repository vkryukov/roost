defmodule Roost.Test.Model.Call do
  @moduledoc """
  The meaning of one call of a declared write, over rows held in memory: what the caller gets back,
  the rows afterwards and the events. Rules and expressions mean what `Roost.Test.Model` says.

  It reads an operation's declaration, asks `Roost.Expr` which `set:` values are expressions, and
  shares no other code with the library. The numbered comments mark the parts of a call.

  A transition arrives as the `where:` and `set:` the library made of it; a test in
  test/property_test.exs holds those to what was declared.

  What it leaves out: `defoperation`, whose body is arbitrary code; calls inside `transact/1`; two
  callers at once; a `changeset:` that writes a column `set:` also writes, which raises; how Ecto casts. The generator hands over each input together with what it is cast
  to, and each target together with the rows it names:

    * a target is `{:id, id}`, `{:ids, ids}` or `{:where, expression}`, with `:none` in place of the
      id or the ids when one of them names no row that could exist;
    * an input is a map of field to `{:ok, value}`, `:blank` or `:invalid`; what was not given is absent.

  The answer is `:raises`, or `{result, world, events}`. A row in a result is the map of its columns as
  the caller sees them, including the SQL derives the operation asks for by name.
  """
  alias Roost.Test.Model
  alias Roost.Test.Model.Checks

  @doc "`new_id` is the key the database gave the row of a create, which no one can foresee."
  def run(world, op, scope, target, given, new_id) do
    if shape?(op, target) do
      case input(op, given) do
        {:ok, args, accepted} ->
          c = %{world: world, op: op, scope: scope, args: args}
          answer = if op.kind == :create, do: create(c, accepted, new_id), else: write(c, target, accepted)
          with {:error, reason} <- answer, do: {{:error, reason}, world, []}

        {:invalid, fields} ->
          {{:error, {:invalid, Enum.sort(Enum.uniq(fields))}}, world, []}
      end
    else
      :raises
    end
  end

  # ------------------------------------------------------------------- 1. the target's shape

  defp shape?(%{kind: :create}, _target), do: true
  defp shape?(%{target: :any}, _target), do: true
  defp shape?(%{target: :one}, {kind, _}), do: kind == :id
  defp shape?(%{target: :many}, {kind, _}), do: kind != :id

  # ---------------------------------------------------------------------------- 2. the input

  # One submission reports errors on both arguments and fields. The values stay separate.
  # `validate:` sees the fields, and the arguments only when there is nothing else.
  def input(op, given) do
    # Even with accept: [], a create validates the new row. There is no row
    # changeset on a guarded update or delete that takes only arguments.
    own? = op.kind == :create or op.accept != [] or op.changeset != nil
    specs = for {name, s} <- op.args, do: {name, s.default, s.constraints}
    validate = if own?, do: nil, else: op.validate

    args = cast(specs, given, :all, validate, &nonportable_args(op, &1))
    fields = if own?, do: accepted(op, given), else: {:ok, %{}}

    case {args, fields} do
      {{:ok, args}, {:ok, accepted}} -> {:ok, args, accepted}
      _ -> {:invalid, for({:invalid, errors} <- [args, fields], field <- errors, do: field)}
    end
  end

  # A declared scalar argument read by an expression has to fit its portable type. Arguments
  # used only in a validation callback still have the values Ecto cast for them.
  defp nonportable_args(op, args) do
    expressions = [op.where, op.ensure | Keyword.values(op.set) ++ Keyword.values(op.replace)]

    for {name, spec} <- op.args,
        Enum.any?(expressions, &reads_arg?(&1, name)),
        not portable?(spec.type, Map.fetch!(args, name)),
        do: name
  end

  defp reads_arg?({:arg, [name | _]}, name), do: true
  defp reads_arg?({:op, _, children}, name), do: Enum.any?(children, &reads_arg?(&1, name))
  defp reads_arg?({:exists, _, expr}, name), do: reads_arg?(expr, name)
  defp reads_arg?({:parent, expr}, name), do: reads_arg?(expr, name)
  defp reads_arg?({:agg, _, _, _, expr}, name), do: reads_arg?(expr, name)
  defp reads_arg?(_, _), do: false

  defp portable?(_, nil), do: true

  defp portable?(type, n) when type in [:integer, :id],
    do: is_integer(n) and n >= -Integer.pow(2, 63) and n < Integer.pow(2, 63)

  defp portable?(:string, text), do: is_binary(text) and String.valid?(text) and :binary.match(text, <<0>>) == :nomatch
  defp portable?(:date, date), do: match?(%Date{calendar: Calendar.ISO, year: y} when y in 1..9999, date)
  defp portable?(:time, time), do: match?(%Time{calendar: Calendar.ISO, microsecond: {0, _}}, time)

  defp portable?(type, value) when type in [:utc_datetime, :utc_datetime_usec] do
    match?(%DateTime{calendar: Calendar.ISO, time_zone: "Etc/UTC", year: y} when y in 1..9999, value) and
      (type == :utc_datetime_usec or elem(value.microsecond, 0) == 0)
  end

  defp portable?(type, value) when type in [:naive_datetime, :naive_datetime_usec] do
    match?(%NaiveDateTime{calendar: Calendar.ISO, year: y} when y in 1..9999, value) and
      (type == :naive_datetime_usec or elem(value.microsecond, 0) == 0)
  end

  defp portable?({:array, type}, values), do: is_list(values) and Enum.all?(values, &portable?(type, &1))
  defp portable?(_, _), do: true

  defp accepted(op, given) do
    defaults = struct(op.schema)

    # A blank is no value. A create then uses the default, and an update clears the field. A changeset
    # function casts as Ecto does, with the default for both.
    blank = fn f ->
      default = Map.fetch!(defaults, f)

      empty? =
        default in ["", [], %{}] or
          (is_binary(default) and op.schema.__schema__(:type, f) != :binary and String.trim(default) == "")

      if op.kind == :create or op.changeset != nil or empty?, do: default
    end

    fields = if op.changeset, do: Checks.by_hand_fields(op.changeset), else: op.accept

    specs =
      for f <- fields,
          do: {f, blank.(f), if(op.changeset, do: [], else: Roost.Schema.constraints(op.schema, f))}

    # An update changes only what was given; a create has a value for everything.
    with {:ok, values} <- cast(specs, given, if(op.kind == :create, do: :all, else: :given), op.validate),
         do: {:ok, if(op.changeset, do: Map.put(values, :b, true), else: values)}
  end

  defp cast(specs, given, which, validate, portable_errors \\ fn _ -> [] end) do
    values =
      for {name, default, _} <- specs, which == :all or Map.has_key?(given, name), into: %{} do
        case Map.get(given, name, :blank) do
          {:ok, v} -> {name, v}
          :blank -> {name, default}
          :invalid -> {name, :invalid}
        end
      end

    unfit =
      for {name, _, constraints} <- specs, {:ok, v} <- [Map.fetch(values, name)], not fits?(v, constraints), do: name

    {refused, values} = if validate, do: Checks.tidied(values), else: {[], values}
    invalid = unfit ++ refused ++ portable_errors.(values)
    if invalid == [], do: {:ok, values}, else: {:invalid, invalid}
  end

  defp fits?(:invalid, _), do: false
  defp fits?(nil, constraints), do: constraints[:required] != true

  defp fits?(v, constraints) do
    Enum.all?(constraints, fn
      {:required, _} -> true
      {:max, n} -> v <= n
      {:max_length, n} -> String.length(v) <= n
    end)
  end

  # ------------------------------------------------------------- 3, 4, 5. which rows, or why none

  defp write(_c, {_, :none}, _accepted), do: {:error, :not_found}

  defp write(c, {:where, e}, accepted) do
    chosen = c.world |> Model.read(c.scope, c.op.schema, e, c.args) |> Enum.map(& &1.id)
    rows = Enum.filter(rows(c), &(&1.id in chosen and writable?(c, &1)))
    change(c, rows, accepted, fn _after, _ids -> {:count, length(rows)} end)
  end

  defp write(c, {:ids, ids}, accepted) do
    ids = Enum.uniq(ids)
    rows = Enum.filter(rows(c), &(&1.id in ids and writable?(c, &1)))

    if length(rows) == length(ids),
      do: change(c, rows, accepted, fn world, _ -> Enum.map(ids, &shown(c, world, &1)) end),
      else: {:error, :not_found}
  end

  defp write(c, {:id, id}, accepted) do
    case Enum.filter(rows(c), &(&1.id == id and writable?(c, &1))) do
      [row] -> change(c, [row], accepted, fn world, _ -> shown(c, world, id) end)
      [] -> {:error, miss(c, id)}
    end
  end

  defp rows(c), do: Map.fetch!(c.world, c.op.schema)
  defp writable?(c, row), do: permitted?(c, row) and holds?(c, c.world, row, c.op.where)

  defp permitted?(c, row),
    do: Model.allowed?(c.world, c.scope, c.op.schema, c.op.ability, row, {:lit, true}, c.args)

  defp miss(%{op: %{errors: :opaque}}, _id), do: :not_found

  defp miss(c, id) do
    case Enum.find(Model.read(c.world, c.scope, c.op.schema, {:lit, true}), &(&1.id == id)) do
      nil -> :not_found
      _ when c.op.errors == :readable -> :not_allowed
      row -> if permitted?(c, row), do: :conflict, else: :forbidden
    end
  end

  # -------------------------------------------------------------- 6, 7, 8, 9. the write and after

  defp change(c, rows, accepted, result) do
    ids = Enum.map(rows, & &1.id)
    gone? = c.op.kind == :delete and not c.op.soft?
    written = if gone?, do: rows, else: Enum.map(rows, &changed(c, &1, accepted))

    world =
      Map.update!(c.world, c.op.schema, fn all ->
        for row <- all, not (gone? and row.id in ids), do: Enum.find(written, row, &(&1.id == row.id))
      end)

    # What a hard delete removed cannot be held to anything, and cannot declare ensure:.
    if Enum.all?(written, &holds?(c, world, &1, c.op.ensure)) do
      result = result.(world, ids)
      {{:ok, result}, world, event(c, written, result)}
    else
      {:error, :ensure_failed}
    end
  end

  # Every expression reads the row as it was.
  defp changed(c, row, accepted) do
    # A write renews the column timestamps() keeps, unless it writes it itself or writes nothing.
    values = Map.merge(computed(c, row), accepted)
    values = if values == %{}, do: values, else: Map.merge(renewed(c.op.schema), values)

    Enum.reduce(values, row, fn {field, v}, row ->
      Map.put(row, field, Model.stored(v, c.op.schema.__schema__(:type, field)))
    end)
  end

  defp computed(c, row) do
    for {field, v} <- c.op.set,
        into: %{},
        do: {field, if(Roost.Expr.expression?(v), do: Model.eval(rule(c, c.world, row), v), else: v)}
  end

  defp renewed(Roost.Test.Model.Item), do: %{touched: Roost.Test.Model.Clock.tick()}
  defp renewed(_schema), do: %{}

  # What a create sets reads no row. Only a column nothing gives has the schema's default.
  defp create(c, accepted, new_id) do
    accepted = Map.merge(accepted, computed(c, nil))
    row = struct(c.op.schema, renewed(c.op.schema))

    row =
      Enum.reduce(accepted, %{row | id: new_id || :new, tenant_id: c.scope.tenant}, fn {field, v}, row ->
        Map.put(row, field, Model.stored(v, c.op.schema.__schema__(:type, field)))
      end)

    case taken(c, row) do
      nil -> insert(c, row)
      there -> meet(c, there, row)
    end
  end

  # The row that has the values of `conflict:` already. A missing value is not a value, so it meets none.
  defp taken(%{op: %{conflict: []}}, _row), do: nil

  defp taken(c, row) do
    same? = fn there, f -> Map.fetch!(row, f) != nil and Map.fetch!(there, f) == Map.fetch!(row, f) end
    Enum.find(rows(c), &(&1.tenant_id == row.tenant_id and Enum.all?(c.op.conflict, fn f -> same?.(&1, f) end)))
  end

  # The caller must be allowed the row that is there, as it is and as it becomes. Without `replace:`, or
  # when `where:` does not hold for the two rows, it stays as it is: nothing happened and nothing is
  # announced. Every expression reads the row that is there as it was.
  defp meet(c, there, row) do
    m = %{rule(c, c.world, there) | new: row}

    replaced =
      if c.op.replace == [] or not (c.op.where == nil or Model.holds?(m, c.op.where)) do
        %{}
      else
        # It takes the time of the new row, whoever gave it that.
        for {f, e} <- c.op.replace, into: Map.take(row, Map.keys(renewed(c.op.schema))) do
          v = if Roost.Expr.expression?(e), do: Model.eval(m, e), else: e
          {f, Model.stored(v, c.op.schema.__schema__(:type, f))}
        end
      end

    becomes = Map.merge(there, replaced)

    world =
      Map.update!(c.world, c.op.schema, fn all -> Enum.map(all, &if(&1.id == there.id, do: becomes, else: &1)) end)

    cond do
      not permitted?(c, there) ->
        {:error, :not_allowed}

      not permitted?(%{c | world: world}, becomes) ->
        {:error, :not_allowed}

      not holds?(c, world, becomes, c.op.ensure) ->
        {:error, :ensure_failed}

      true ->
        if replaced == %{},
          do: created(c, world, there, :kept),
          else: created(c, world, becomes, :written)
    end
  end

  defp insert(c, row) do
    world = Map.update!(c.world, c.op.schema, &(&1 ++ [row]))

    cond do
      not permitted?(%{c | world: world}, row) ->
        {:error, :not_allowed}

      not holds?(c, world, row, c.op.ensure) ->
        {:error, :ensure_failed}

      true ->
        created(c, world, row, :written)
    end
  end

  # Inserting and taking over an existing row both write, even if a replacement
  # gives a column the same value. A failed replacement condition writes nothing.
  defp created(c, world, row, outcome) do
    seen = shown(c, world, row.id)
    result = if c.op.returns == :outcome, do: {outcome, seen}, else: seen
    {{:ok, result}, world, event(c, if(outcome == :written, do: [row], else: []), result)}
  end

  defp holds?(_c, _world, _row, nil), do: true
  defp holds?(c, world, row, e), do: Model.holds?(rule(c, world, row), e)

  defp rule(c, world, row),
    do: %Model{world: world, scope: c.scope, schema: c.op.schema, row: row, mode: :trusted, args: c.args}

  # A written row as its writer may read it now.
  defp shown(%{op: %{kind: :delete, soft?: false}}, _world, id), do: {:deleted, id}

  defp shown(c, world, id) do
    case Enum.find(Model.read(world, c.scope, c.op.schema, {:lit, true}), &(&1.id == id)) do
      nil ->
        {:not_visible, id}

      row ->
        m = %{rule(c, world, row) | mode: :scoped}
        fields = c.op.schema.__schema__(:fields) ++ List.wrap(c.op.load)
        {:row, Map.new(fields, &{&1, Model.eval(m, {:ref, [], &1})})}
    end
  end

  # A write that matched no row is not announced: nothing happened.
  defp event(_c, [], _result), do: []

  defp event(c, written, result) do
    [
      %{
        operation: c.op.name,
        kind: c.op.kind,
        schema: c.op.schema,
        tenant: c.scope.tenant,
        actor: c.scope.actor,
        rows: Map.new(written, &{&1.id, Map.take(&1, c.op.schema.__schema__(:fields))}),
        result: result
      }
    ]
  end
end
