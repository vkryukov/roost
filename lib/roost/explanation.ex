defmodule Roost.Explanation do
  @moduledoc """
  Why one operation is or is not allowed on one row, as data. Built by `Roost.explain/5`.

    * `operation`, `ability`, `schema` - what was explained. A read's ability is `:read`,
      unless it names another.
    * `allowed?` - the gate, the rule for the ability, the precondition and, for a read by a
      field, `by.visible?` all hold.
    * `exists?` - a row with that key exists in the scope's tenant. When it is false, every
      `matched?` and `held?` is false.
    * `readable?` - the scope's `:read` rule matches the row.
    * `gate` - `%{source: "...", result: boolean}` for a `defoperation ..., on:`, decided in
      Elixir from the scope; `nil` otherwise.
    * `permits`, `forbids` - every rule that names the ability or `:all`:
      `%{source: "permit ...", abilities: [...], matched?: boolean}`.
    * `precondition` - `%{source: "...", held?: boolean}` for the declared `where:`, or `nil`.
    * `by` - `%{field: field, visible?: boolean}` for a `read ..., by:`, or `nil`.

  For a caller, use the domain's `can?/3`, or a read by the key.

  It reveals facts about a row the scope may be unable to read. It is for developers and
  tests: never return it to the caller it explains.
  """
  import Ecto.Query
  alias Roost.Compiler, as: C

  defstruct [
    :operation,
    :ability,
    :schema,
    :gate,
    :precondition,
    :by,
    allowed?: false,
    exists?: false,
    readable?: false,
    permits: [],
    forbids: []
  ]

  @type t :: %__MODULE__{}

  @doc false
  def explain(domain, scope, name, record_or_id, params) do
    op = domain.__roost__(:operation, name)

    cond do
      op.kind == :create ->
        raise ArgumentError, "#{name} is a create: there is no row to explain it on yet"

      op.kind == :action ->
        raise ArgumentError, "#{name} is a defoperation without on:, which names no row"

      true ->
        expression_args = Enum.uniq(Roost.Expr.args(op.where))

        with {:ok, args} <- Roost.Args.cast(op.args, params, expression_args) do
          {:ok, Roost.Scope.once(scope, &build(domain.repo(), &1, op, record_or_id, args))}
        end
    end
  end

  defp build(repo, scope, op, record_or_id, args) do
    schema = op.schema
    pk = Roost.Schema.primary_key!(schema, "an explanation")

    rules =
      for {kind, abilities, e} <- schema.__roost__(:rules),
          op.ability in abilities or :all in abilities,
          do: {kind, abilities, e}

    gate =
      if op.run != nil,
        do: %{source: gate_source(op.allow), result: Roost.Operation.allowed?(op, scope)}

    row =
      case Roost.key(schema, pk, id_of(schema, record_or_id)) do
        {:ok, id} -> repo.one(query(scope, op, pk, id, rules, args), roost: true)
        :error -> nil
      end

    row = row || %{}
    at = fn key -> Map.get(row, key) == true end

    permits =
      for {{:permit, _, _} = r, i} <- Enum.with_index(rules), do: rule(r, at.(:"r#{i}"))

    forbids =
      for {{:forbid, _, _} = r, i} <- Enum.with_index(rules), do: rule(r, at.(:"r#{i}"))

    precondition = if w = op.where, do: %{source: Roost.Expr.format(w), held?: at.(:where)}
    by = if op.kind == :read and op.by, do: %{field: op.by, visible?: at.(:by)}

    allowed? =
      at.(:rule) and (gate == nil or gate.result) and (precondition == nil or precondition.held?) and
        (by == nil or by.visible?)

    %__MODULE__{
      operation: op.name,
      ability: op.ability,
      schema: schema,
      allowed?: allowed?,
      exists?: row != %{},
      readable?: at.(:readable),
      gate: gate,
      permits: permits,
      forbids: forbids,
      precondition: precondition,
      by: by
    }
  end

  # One statement: the row with that key in the scope's tenant, and a boolean for every rule, the
  # ability's rule, the read rule, the precondition and the lookup field. Rules read unmasked
  # values (trusted mode). A read's precondition and lookup field are compiled as the read
  # compiles them (scoped mode), so masked fields read as nil there too.
  defp query(scope, op, pk, id, rules, args) do
    schema = op.schema
    root = Roost.root()
    trusted = %C{schema: schema, as: root, scope: scope, mode: :trusted, args: args, specs: op.args}
    scoped = %{trusted | mode: :scoped}
    {q, tenant} = C.pred(from(x in schema, as: ^root), trusted, C.tenant_rule(schema))
    q = q |> C.where_(tenant) |> where([x], field(x, ^pk) == ^id)

    exprs =
      [rule: {trusted, C.policy(schema, op.ability)}, readable: {trusted, C.policy(schema, :read)}] ++
        for({{_, _, e}, i} <- Enum.with_index(rules), do: {:"r#{i}", {trusted, e}}) ++
        if(op.where, do: [where: {if(op.kind == :read, do: scoped, else: trusted), op.where}], else: []) ++
        if op.kind == :read and op.by,
          do: [by: {scoped, {:op, :not, [{:op, :is_nil, [{:ref, [], op.by}]}]}}],
          else: []

    {q, selected} =
      Enum.reduce(exprs, {q, %{}}, fn {key, {c, e}}, {q, acc} ->
        {q, d} = C.pred(q, c, e)
        {q, Map.put(acc, key, boolean(d))}
      end)

    select(q, ^selected)
  end

  defp boolean(d) when is_boolean(d), do: dynamic([], type(^d, :boolean))
  defp boolean(d), do: dynamic([], type(coalesce(^d, false), :boolean))

  defp rule({kind, abilities, e}, matched?) do
    named = if match?([_], abilities), do: hd(abilities), else: abilities
    %{source: "#{kind} #{inspect(named)}, #{Roost.Expr.format(e)}", abilities: abilities, matched?: matched?}
  end

  defp gate_source(true), do: "true"
  defp gate_source(gate), do: Roost.Expr.format(gate)

  defp id_of(schema, %{__struct__: schema} = record), do: Map.fetch!(record, hd(schema.__schema__(:primary_key)))
  defp id_of(_schema, id), do: id

  defimpl Inspect do
    def inspect(e, _opts) do
      rows =
        Enum.map(e.permits ++ e.forbids, &"#{&1.source} (#{yes(&1.matched?)})") ++
          if(e.gate, do: ["gate #{e.gate.source} (#{yes(e.gate.result)})"], else: []) ++
          if(e.precondition, do: ["where #{e.precondition.source} (#{yes(e.precondition.held?)})"], else: []) ++
          if(e.by, do: ["by #{e.by.field} (#{if e.by.visible?, do: "visible", else: "not visible"})"], else: [])

      head =
        "#{e.operation} on #{Kernel.inspect(e.schema)}: #{if e.allowed?, do: "allowed", else: "not allowed"}; " <>
          "#{if e.exists?, do: "exists", else: "no such row"}, #{if e.readable?, do: "readable", else: "not readable"}"

      "#Roost.Explanation<" <> Enum.join([head | rows], "; ") <> ">"
    end

    defp yes(true), do: "yes"
    defp yes(false), do: "no"
  end
end
