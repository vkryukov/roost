defmodule Roost.Operation do
  @moduledoc """
  A domain operation. A declaration becomes one checked description used by the
  generated function, the manifest, and `Roost.explain/5`. Use `Roost.manifest/1`
  for reflection.

  ## Custom bodies

  `allow:` is the gate: `true`, or a condition on the
  caller, such as `actor.role == :admin or scope.internal?`. It means what it means in a rule, so a fact
  the scope does not have raises. It is decided in Elixir before arguments are cast, so it reads only
  facts of the scope: no row, no argument, and no comparison that needs the database, such as of two
  dates. A boolean fact can be true, false or optional nil. Other values raise.

  A create that can keep an existing row can ask for `returns: :outcome` (see `Roost.Domain`).
  On a custom operation, `returns:` accepts non-parameterized Ecto types (see `Roost.Args`),
  the `:uuid` shorthand, `:any`, `:ok`,
  `{:one_of, atoms}`, `{:map, [field: type]}` (exactly these keys) and a struct module.
  Result types check values without coercing them: `:date` needs a `Date`,
  `:utc_datetime` a `DateTime` in UTC, `:decimal` a `Decimal`, `:uuid` a canonical UUID
  string, and any other Ecto type a value its cast returns unchanged. `{:map, type}` is a map
  whose values all have that type. A field of `{:map, [...]}` can be written
  `[type: :string, null: true, description: "..."]`; one with `null: true` may be nil or left out.

  `allow:` is required on every `defoperation`, with or without `on:`; `allow: true` admits
  every caller. With `on: Schema` the operation is a custom write on that schema; see
  `Roost.Domain.defoperation/3`. Its body is trusted code: the rule and the declared `where:`
  gate only writes made through the `Roost.Target` it receives.
  """

  # One declaration, before reflection turns it into a public contract. There is
  # no second copy of the conditions tucked away in a list of read options.
  @enforce_keys [:name, :kind, :schema]
  defstruct [
    :name,
    :kind,
    :schema,
    :description,
    :ability,
    :by,
    :where,
    :order_by,
    :load,
    :limit,
    :changeset,
    :validate,
    :ensure,
    :run,
    :target,
    :transition,
    accept: [],
    set: [],
    conflict: [],
    replace: [],
    args: [],
    expression_args: [],
    transaction?: true,
    allow: true,
    returns: :any,
    errors: :readable,
    soft?: false
  ]

  @doc false
  def fetch!(index, domain, name) do
    Map.get(index, name) ||
      raise ArgumentError, "#{inspect(domain)} has no operation #{if is_atom(name), do: name, else: inspect(name)}"
  end

  @doc false
  def new(kind, name, schema, opts, extra) do
    unless is_atom(name) and name not in [nil, true, false],
      do: raise(ArgumentError, "#{kind} needs an operation name, got #{inspect(name)}")

    label = "#{kind} #{name}"
    field = extra[:field]
    if kind == :transition, do: states!(opts, field, label)
    # Check a write's implicit ability just as if it had been spelled out.
    opts = if kind in [:read, :custom], do: opts, else: Keyword.put_new(opts, :ability, name)
    form = Roost.Options.form(kind, opts)
    expression_args = Roost.Options.declaration!(form, label, opts, List.wrap(field))

    # Only the syntax differs. From here on a transition is an update and
    # a custom write has exactly the same target and guard as a declared one.
    {kind, schema} =
      case kind do
        :transition -> {:update, schema}
        :custom -> {:action, nil}
        :custom_write -> {Keyword.get(opts, :kind, :update), opts[:on]}
        _ -> {kind, schema}
      end

    run = extra[:run]

    {where, set, transition} =
      if field do
        from = List.wrap(opts[:from])
        guard = {:op, :in, [{:ref, [], field}, {:lit, from}]}
        {[guard | List.wrap(opts[:where])], [{field, opts[:to]} | opts[:set] || []], {field, from, opts[:to]}}
      else
        {List.wrap(opts[:where]), Keyword.get(opts, :set, []), nil}
      end

    attributes = Keyword.drop(opts, [:on, :kind, :from, :to, :transaction])
    op = struct!(%__MODULE__{kind: kind, name: name, schema: schema, ability: if(kind == :read, do: :read)}, attributes)

    %{
      op
      | where: Roost.Expr.conjoin(where, nil),
        set: set,
        transition: transition,
        soft?: kind == :delete and Keyword.has_key?(opts, :set),
        target: Keyword.get(opts, :target, if(kind in [:update, :delete], do: :one)),
        replace: for(entry <- op.replace, do: if(is_atom(entry), do: {entry, {:new, entry}}, else: entry)),
        args: Roost.Args.specs(op.args, run != nil),
        expression_args: expression_args,
        run: run,
        allow: gate!(op.allow, name),
        returns: if(run, do: Roost.Args.result(op.returns), else: op.returns),
        transaction?: Keyword.get(opts, :transaction, true)
    }
  end

  defp states!(opts, field, label) do
    unless is_atom(field) and field not in [nil, true, false],
      do: raise(ArgumentError, "#{label}: expected the name of a state field")

    if nil in List.wrap(Keyword.get(opts, :from, [])) or Keyword.get(opts, :from, []) == nil do
      raise ArgumentError,
            "#{label}: from: holds nil, which never matches. To start from a missing value, " <>
              "declare an update with where: is_nil(#{field}) and set: [#{field}: ...]"
    end

    if Keyword.get(opts, :to, :missing) in [nil, {:lit, nil}], do: raise(ArgumentError, "#{label}: to: cannot be nil")
  end

  defp gate!(true, _name), do: true

  defp gate!(condition, name) do
    if not Roost.Expr.expression?(condition) or match?({:lit, _}, condition) do
      written = with {:lit, v} <- condition, do: v
      raise ArgumentError, "#{name}: allow: takes true or a condition on the caller, got #{inspect(written)}"
    end

    condition
  end

  @doc false
  # Caller gates must be fully determined by the checker without SQL.
  def allowed?(%{allow: true}, _scope), do: true

  def allowed?(%{allow: gate, name: name}, scope) do
    case Roost.Check.run(nil, gate, :gate, "#{name} allow", scope: scope).expr do
      {:lit, value} -> value == true
      _ -> raise ArgumentError, "#{name} allow: this comparison needs the database, check it in the body"
    end
  end

  @doc false
  # A row or a flat list of rows can be loaded and projected by a surface.
  def row_type({:array, type}) when is_atom(type), do: row_type(type)
  def row_type(type), do: if(Roost.Schema.schema?(type), do: type)

  @doc false
  def check!(op, result) do
    unless matches?(op.returns, result) or written?(op, result),
      do: raise(ArgumentError, "#{op.name}: result does not match its returns: #{mismatch(op.returns, result, "")}")
  end

  # Where a result differs, without the value: it may be one that must not be logged.
  defp mismatch(opts, value, at) when is_list(opts), do: mismatch(opts[:type], value, at)

  defp mismatch({:map, fields}, value, at) when is_list(fields) and is_map(value) and not is_struct(value) do
    extra = Map.keys(value) -- Keyword.keys(fields)
    wrong = Enum.find(fields, &(not field_matches?(&1, value)))

    case {extra, wrong} do
      {[name | _], _} -> "#{at}#{inspect(name)} is not declared"
      {[], {name, _}} when not is_map_key(value, name) -> "#{at}#{name} is missing"
      {[], {name, type}} -> mismatch(type, value[name], "#{at}#{name}.")
    end
  end

  defp mismatch({:array, type}, values, at) when is_list(values) do
    n = Enum.find_index(values, &(not matches?(type, &1)))
    mismatch(type, Enum.at(values, n), "#{at}#{n}.")
  end

  defp mismatch(type, value, at) do
    where = if at == "", do: "it", else: String.trim_trailing(at, ".")
    "#{where} is not #{inspect(type)} but #{kind(value)}"
  end

  defp kind(nil), do: "nil"
  defp kind(%mod{}), do: "a #{inspect(mod)}"
  defp kind(v) when is_binary(v), do: "a string"
  defp kind(v) when is_atom(v), do: "an atom"
  defp kind(v) when is_integer(v), do: "an integer"
  defp kind(v) when is_map(v), do: "a map"
  defp kind(v) when is_list(v), do: "a list"
  defp kind(_), do: "another value"

  # Where a row of a Roost schema is declared, a write may have given the marker in its place, and
  # with kind: :delete the acknowledgement.
  defp written?(%{returns: {:array, type}} = op, results) when is_list(results),
    do: Enum.all?(results, &(matches?(type, &1) or written?(%{op | returns: type}, &1)))

  defp written?(%{returns: type}, %Roost.NotVisible{id: id}), do: names_row?(type, id)
  defp written?(%{returns: type, schema: type, kind: :delete}, {:deleted, id}), do: names_row?(type, id)
  defp written?(_op, _result), do: false

  # A result must already have its declared type, even if the input key would cast.
  defp names_row?(type, id) do
    Roost.Schema.schema?(type) and
      case type.__schema__(:primary_key) do
        [] -> false
        [key] -> exact_key?(type, key, id)
        keys -> is_map(id) and map_size(id) == length(keys) and Enum.all?(keys, &exact_key?(type, &1, Map.get(id, &1)))
      end
  end

  defp exact_key?(schema, key, value), do: Roost.key(schema, key, value) === {:ok, value}

  defp matches?(:any, _), do: true
  defp matches?(:integer, value), do: is_integer(value)
  defp matches?(:float, value), do: is_float(value)
  defp matches?(:string, value), do: is_binary(value) and String.valid?(value)
  defp matches?(:boolean, value), do: is_boolean(value)
  defp matches?(:map, value), do: is_map(value) and not is_struct(value)
  defp matches?(:ok, value), do: value == :ok
  defp matches?(:decimal, value), do: is_struct(value, Decimal)
  defp matches?(:date, value), do: is_struct(value, Date)
  defp matches?(t, value) when t in [:time, :time_usec], do: is_struct(value, Time)
  defp matches?(t, value) when t in [:naive_datetime, :naive_datetime_usec], do: is_struct(value, NaiveDateTime)

  defp matches?(t, value) when t in [:utc_datetime, :utc_datetime_usec],
    do: match?(%DateTime{time_zone: "Etc/UTC"}, value)

  defp matches?({:array, type}, values), do: is_list(values) and Enum.all?(values, &matches?(type, &1))
  defp matches?({:one_of, allowed}, value), do: value in allowed

  defp matches?({:map, fields}, value) when is_list(fields) do
    is_map(value) and not is_struct(value) and Map.keys(value) -- Keyword.keys(fields) == [] and
      Enum.all?(fields, &field_matches?(&1, value))
  end

  defp matches?({:map, type}, value),
    do: is_map(value) and not is_struct(value) and Enum.all?(value, fn {_, v} -> matches?(type, v) end)

  defp matches?(type, value) do
    cond do
      is_atom(type) and not Ecto.Type.base?(type) and not Code.ensure_loaded?(type) ->
        raise ArgumentError, "unknown result type #{inspect(type)}"

      is_atom(type) and function_exported?(type, :__struct__, 0) ->
        is_struct(value, type)

      true ->
        # Ecto.UUID, :binary_id and other Ecto types: the value must already be what a cast yields.
        value != nil and Ecto.Type.cast(type, value) === {:ok, value}
    end
  end

  defp field_matches?({key, opts}, value) when is_list(opts),
    do: (opts[:null] == true and value[key] == nil) or field_matches?({key, opts[:type]}, value)

  defp field_matches?({key, type}, value), do: Map.has_key?(value, key) and matches?(type, value[key])
end
