defmodule Roost.Manifest do
  @moduledoc """
  What a surface reads: plain data assembled from reflection. `Roost.Json` has the other half.

  `Roost.manifest(Domain)` lists each operation with its kind, ability (the rule it is checked
  against: `:read` for a read and the operation's name for a write, unless `ability:` names another,
  `nil` for a `defoperation` without `on:`), schema, target, arguments and accepted fields with their declared constraints, and each schema with its fields, derived
  fields, hidden fields and relationships. Each operation keeps its declared `set:`
  as a keyword list of literals or expression trees, and a create its `conflict:`, `replace:` and
  `returns:` (`:outcome` to tell a write from a kept row). A tenant field is listed in `fields` when it is also
  a primary key. A field's `load_in_query` says whether a whole row includes it.
  An object argument has type `{:object, inputs}`. Its inputs have the same shape as the operation's
  arguments. A field or argument of type `Ecto.Enum` gives `{:enum, values}` even inside a list.
  A read keeps its `limit:` and `order_by:`, and `order_sensitive?` covers
  its filter. An operation with a body has `custom.run` set, and `custom.transaction` says whether
  Roost wraps that body in a transaction.
  The same flag on a SQL derive follows all dependencies, including skipped branches.
  A paged surface can use `pageable?/3` to check the fields it exposes. Constraints declared on fields are exact. A custom
  `changeset:` or `validate:` function is opaque, so what it checks is enforced but not
  described; the manifest says such a function exists. `format:` is the regex source, or
  `{source, options}` when the regex has options such as `i`.
  """

  def build(domain) do
    ops = domain.__roost__(:operations)
    schemas = ops |> Enum.map(& &1.schema) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    %{
      domain: domain,
      operations: Enum.map(ops, &operation/1),
      schemas: Map.new(schemas, &{&1, schema(&1)})
    }
  end

  @doc "One operation of the manifest, by name."
  def operation(manifest, name), do: Enum.find(manifest.operations, &(&1.name == name))

  @doc "One operation directly from a domain, without building the whole manifest. Raises on a missing name."
  def operation!(domain, name), do: operation(domain.__roost__(:operation, name))

  defp operation(op) do
    %{
      name: op.name,
      description: op.description,
      kind: op.kind,
      ability: op.ability,
      allow: op.allow,
      returns: op.returns,
      load: op.load,
      order_by: op.order_by,
      limit: op.limit,
      schema: op.schema,
      target: if(op.kind in [:update, :delete], do: op.target),
      by: op.by,
      accept: Enum.map(op.accept, &field(op.schema, &1)),
      args: arguments(op.args),
      where: op.where,
      order_sensitive?:
        op.kind == :read and op.where != nil and
          Roost.Check.run(op.schema, op.where, :read, inspect(op.name), specs: op.args).order_sensitive?,
      ensure: op.ensure,
      conflict: op.conflict,
      replace: op.replace,
      set: op.set,
      transition: transition(op.transition),
      errors: op.errors,
      custom: %{
        run: op.run != nil,
        transaction: if(op.run, do: op.transaction?),
        changeset: op.changeset != nil,
        validate: op.validate != nil
      }
    }
  end

  defp transition(nil), do: nil
  defp transition({field, from, to}), do: %{field: field, from: from, to: to}

  defp arguments(specs), do: for({name, spec} <- specs, do: arg(name, spec))

  defp arg(name, spec) do
    {required, constraints} = Keyword.pop(spec.constraints, :required, false)

    %{
      name: name,
      description: spec.description,
      type: describe(spec.type),
      required: required,
      blank: spec.blank,
      null: spec.null,
      default: spec.default,
      constraints: plain(constraints)
    }
  end

  defp field(schema, name) do
    {required, constraints} = schema |> Roost.Schema.constraints(name) |> Keyword.pop(:required, false)
    default = Map.fetch!(struct(schema), name)

    %{
      name: name,
      description: schema.__roost__(:descriptions)[name],
      type: type(schema, name),
      load_in_query: name in schema.__schema__(:query_fields),
      required: required,
      default: default,
      constraints: plain(constraints)
    }
  end

  defp plain(constraints) do
    Enum.map(constraints, fn
      {:format, {source, []}} -> {:format, source}
      {:items, items} -> {:items, plain(items)}
      other -> other
    end)
  end

  @doc "The tags a create with `returns: :outcome` can return alongside its row."
  def outcomes, do: [:written, :kept]

  @doc "The type of a column or derived field, with an `Ecto.Enum` as `{:enum, values}`."
  def type(schema, name),
    do: describe(schema.__schema__(:type, name) || schema.__schema__(:virtual_type, name))

  defp describe({container, type}) when container in [:array, :map], do: {container, describe(type)}
  defp describe({:object, specs}), do: {:object, arguments(specs)}

  defp describe({:parameterized, {Ecto.Enum, _}} = type),
    do: {:enum, Ecto.Enum.values(%{value: type}, :value)}

  defp describe({:parameterized, {mod, _}}), do: mod
  defp describe(type), do: type

  @doc "Whether a field can be a page filter or sort key, given a schema module or its manifest entry."
  def pageable?(schema, name, use) do
    case page_field(schema, name) do
      nil -> false
      %{computed_in: :elixir} -> false
      %{order_sensitive?: true} -> false
      %{requires_args?: true} -> false
      %{load_in_query: false} when use == :sort -> false
      %{type: {:enum, _}} -> true
      %{type: t} when use == :filter -> Roost.Check.comparable?(t)
      %{type: t} when use == :sort -> Roost.Check.sortable?(t)
    end
  end

  defp page_field(schema, name) when is_atom(schema) do
    cond do
      derived = Roost.Schema.derived(schema, name) -> derive(schema, derived)
      name in columns(schema) -> field(schema, name)
      true -> nil
    end
  end

  defp page_field(entry, name), do: Enum.find(entry.derives ++ entry.fields, &(&1.name == name))

  @doc "Cast an external equality filter and check its value before constructing an expression."
  def cast_filter(schema, field, value) do
    type = schema.__schema__(:type, field) || schema.__schema__(:virtual_type, field)

    Roost.Check.cast_external(type, value)
  end

  # Ecto's :fields excludes virtual fields. A tenant is an input only if it is also a key.
  defp columns(schema) do
    tenant = schema.__roost__(:tenant)
    fields = schema.__schema__(:fields)
    if tenant in schema.__schema__(:primary_key), do: fields, else: List.delete(fields, tenant)
  end

  @doc false
  def requires_args?(d), do: d.args != [] and not match?({:ok, _}, Roost.Args.cast(d.args, %{}))

  defp derive(schema, d) do
    %{
      name: d.name,
      type: describe(d.type),
      args: arguments(d.args),
      expr: d.expr,
      requires_args?: requires_args?(d),
      order_sensitive?:
        d.expr != nil and Roost.Check.run(schema, d.expr, {:derive, d}, inspect(d.name), specs: d.args).order_sensitive?,
      computed_in: if(d.with, do: :elixir, else: :database)
    }
  end

  @doc "One schema's entry, including when it is only the result of a custom operation."
  def schema(schema) do
    %{
      source: schema.__schema__(:source),
      primary_key: schema.__schema__(:primary_key),
      tenant: schema.__roost__(:tenant),
      fields: Enum.map(columns(schema), &field(schema, &1)),
      derives: Enum.map(schema.__roost__(:derives), &derive(schema, &1)),
      rules: schema.__roost__(:rules),
      masks: schema.__roost__(:hidden),
      hidden: Enum.map(schema.__roost__(:hidden), &elem(&1, 0)),
      relationships:
        for a <- schema.__schema__(:associations) do
          assoc = schema.__schema__(:association, a)
          %{name: a, cardinality: assoc.cardinality, related: Roost.Schema.related(schema, a)}
        end
    }
  end
end

defmodule Roost.Rules do
  @moduledoc """
  The rules of a schema, printed ability by ability, and a check that the abilities rules name are the
  abilities operations have.

      $ mix roost.rules Helpdesk.Support.Ticket

      read              actor.role == :admin or representative.team == actor.team
      close_ticket      actor.role == :admin or mine?
      forbid :all       not is_nil(deleted_at)
      hide              internal_notes unless actor.role == :admin
  """
  alias Roost.Expr

  @doc """
  Checks the abilities named by the rules of every schema `domains` use against the abilities
  their operations have. Returns a list of findings, empty when the names agree:

    * `%{finding: :unknown_ability, schema: schema, ability: ability, rule: :permit | :forbid}` -
      a rule names an ability, other than `:read` and `:all`, that no operation on the schema
      has, as a misspelled or stale name would.
    * `%{finding: :unpermitted, domain: domain, operation: name, schema: schema, ability: ability}`
      - no permit on the schema names the ability (or `:all`) of a write, or of a read that names one, so no
      one can run it.

  `extra:` lists abilities used only through direct kernel calls (`Roost.update/6`,
  `Roost.can?/6`), which the check cannot see.
  """
  def check(domains, opts \\ []) do
    opts = Keyword.validate!(opts, extra: [])
    extra = List.wrap(opts[:extra])
    ops = for domain <- List.wrap(domains), op <- domain.__roost__(:operations), op.schema != nil, do: {domain, op}
    schemas = ops |> Enum.map(fn {_, op} -> op.schema end) |> Enum.uniq()

    unknown =
      for schema <- schemas,
          known <- [for({_, %{schema: ^schema, ability: a}} <- ops, do: a) ++ extra ++ [:read, :all]],
          {rule, abilities, _} <- schema.__roost__(:rules),
          ability <- Enum.uniq(abilities),
          ability not in known,
          uniq: true,
          do: %{finding: :unknown_ability, schema: schema, ability: ability, rule: rule}

    unpermitted =
      for {domain, op} <- ops,
          op.ability not in [nil, :read],
          not permitted?(op.schema, op.ability),
          do: %{finding: :unpermitted, domain: domain, operation: op.name, schema: op.schema, ability: op.ability}

    unknown ++ unpermitted
  end

  @doc false
  # A permit on the ability, or on :all, names the operation.
  def permitted?(schema, ability) do
    Enum.any?(schema.__roost__(:rules), fn {kind, abilities, _} ->
      kind == :permit and (ability in abilities or :all in abilities)
    end)
  end

  @doc "One finding of `check/2` as a line of text."
  def describe(%{finding: :unknown_ability} = f),
    do: "#{inspect(f.schema)}: #{f.rule} names #{inspect(f.ability)}, which no operation has"

  def describe(%{finding: :unpermitted} = f),
    do:
      "#{inspect(f.domain)}.#{f.operation}: no permit in #{inspect(f.schema)} names " <>
        "#{inspect(f.ability)}, so no one can run it"

  @doc "The rules, masks and predicates of a schema as lines of text."
  def list(schema) do
    rules = schema.__roost__(:rules)
    permits = for {:permit, abilities, e} <- rules, do: {abilities, e}
    abilities = permits |> Enum.flat_map(&elem(&1, 0)) |> Enum.uniq()
    # What holds for every ability is said once more at the end, for those with no permit of their own.
    abilities = Enum.reject(abilities, &(&1 == :all)) ++ if(:all in abilities, do: [:all], else: [])

    allowed =
      for ability <- abilities do
        conditions = for {names, e} <- permits, ability in names or :all in names, do: Expr.format(e)
        {Atom.to_string(ability), Enum.join(conditions, " or ")}
      end

    forbids =
      for {:forbid, abilities, e} <- rules,
          do: {"forbid " <> Enum.map_join(abilities, ", ", &inspect/1), Expr.format(e)}

    hides = for {field, e} <- schema.__roost__(:hidden), do: {"hide", "#{field} unless #{Expr.format(e)}"}

    predicates =
      for %{type: :boolean, name: name, expr: expr} <- schema.__roost__(:derives),
          expr != nil,
          do: {"predicate", "#{name} = #{Expr.format(expr)}"}

    lines = allowed ++ forbids ++ hides ++ predicates
    width = lines |> Enum.map(&String.length(elem(&1, 0))) |> Enum.max(fn -> 0 end) |> Kernel.+(2) |> max(18)
    Enum.map_join(lines, "\n", fn {label, text} -> String.pad_trailing(label, width) <> text end)
  end
end
