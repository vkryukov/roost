defmodule Roost.Changeset do
  @moduledoc """
  Changesets built from `accept:` and the constraints declared on fields, so no changeset
  function has to be written. What comes back is an ordinary `Ecto.Changeset`: forms,
  `to_form/1` and error helpers take it as is.
  """
  import Ecto.Changeset

  @doc false
  def preview(op, scope, params) do
    {fields, args} = inputs(op, scope, params)
    form(fields, args)
  end

  @doc false
  # Validate once, before the transaction. Only field changes go to the Repo.
  # Keep both changesets for a constraint error discovered during the write.
  def submit(op, scope, params, write) do
    action = if op.kind == :create, do: :insert, else: :update
    {fields, args} = inputs(op, scope, params)

    cond do
      match?(%{valid?: false}, fields) or match?(%{valid?: false}, args) ->
        {:error, %{form(fields, args) | action: action}}

      action == :update and fields != nil and fields.prepare != [] ->
        raise ArgumentError,
              "#{op.name}: prepare_changes and optimistic_lock do not run in an update; put the condition in where:"

      true ->
        values = if args, do: apply_changes(args), else: %{}

        case write.(fields, values) do
          {:error, %Ecto.Changeset{} = failure} ->
            cs = %{form(fields, args) | action: action}
            # An embed can have its own validation errors from prepare_changes.
            # Keep those changesets, leaving server assignments out of the form.
            embeds = Map.take(failure.changes, op.schema.__schema__(:embeds))
            changes = Map.merge(cs.changes, embeds)
            {:error, %{cs | valid?: false, errors: failure.errors, constraints: failure.constraints, changes: changes}}

          result ->
            result
        end
    end
  end

  # With no field input, validate: acts on the arguments. A create always
  # starts from a row, even one that accepts no fields.
  defp inputs(%{accept: [], changeset: nil, kind: kind} = op, _scope, params) when kind != :create,
    do: {nil, arguments(op, params, op.validate)}

  defp inputs(op, scope, params) do
    params = if is_list(params), do: Map.new(params), else: params || %{}
    partial? = op.kind != :create
    data = if partial?, do: unread(op.schema, scope), else: new(op.schema, scope)

    cs =
      if op.changeset,
        do: op.changeset.(data, params),
        else: build(data, op.schema, op.accept, params, partial: partial?)

    cs = if op.validate, do: op.validate.(cs), else: cs
    cs = reject_associations(cs, op.schema, not partial?)
    cs = if cs.valid? and partial?, do: reject_embeds(cs, op.schema), else: cs
    # Updates write only changes. Forms can now show schema defaults in place of the markers.
    cs = if partial?, do: %{cs | data: new(op.schema, scope)}, else: cs
    {cs, if(op.args != [], do: arguments(op, params, nil))}
  end

  defp arguments(op, params, validate), do: Roost.Args.changeset(op.args, params, op.expression_args, validate)

  defp form(nil, args), do: args
  defp form(cs, nil), do: cs

  defp form(cs, args) do
    # Phoenix reads params for inputs with no field change. Keep the schema for
    # redaction and form naming. An argument must never become a column change.
    # Ecto keeps even unpermitted keys in params. The field changeset may
    # already have removed them, so copy only the declared arguments.
    params =
      Map.new(args.data, fn {key, default} ->
        name = Atom.to_string(key)
        {name, Map.get(args.params || %{}, name, default)}
      end)

    merge(cs, %{args | data: cs.data, changes: %{}, params: params, empty_values: cs.empty_values})
  end

  @doc """
  Casts `params` into `data` for the `accept`ed fields and validates their declared constraints.
  With `partial: true` (updates), `required:` only refuses a change to nil, not a missing key.
  Explicit values survive even when they match what `data` holds, including nil: an update's row is
  not read first, so `data` says nothing about it.

  A blank (`""`, or only whitespace except in a `:binary`) is no value. In a create the field takes its default, as if it
  had been left out. In an update it is cleared: it becomes nil, or its default
  where that is empty (`""`, `[]` or `%{}`).
  """
  def build(data, schema, accept, params, opts \\ []) do
    partial? = Keyword.get(opts, :partial, false)
    cs = cast(data, params || %{}, accept, force_changes: partial?)
    cs = if partial?, do: clear_blanks(cs, schema), else: cs
    validate_fields(cs, Enum.map(accept, &{&1, Roost.Schema.constraints(schema, &1)}), opts)
  end

  @doc false
  # Ecto also surfaces populated association data on insert. Embeds belong to
  # the row and are absent from :associations.
  def reject_associations(cs, schema, insert?) do
    for field <- schema.__schema__(:associations),
        Map.has_key?(cs.changes, field) or (insert? and populated?(Map.get(cs.data, field))),
        reduce: cs do
      cs -> add_error(cs, field, "write related records through child operations")
    end
  end

  defp populated?(%Ecto.Association.NotLoaded{}), do: false
  defp populated?(value), do: value not in [nil, []]

  # cast_embed can leave no change when clearing an unread embed.
  defp reject_embeds(cs, schema) do
    for field <- schema.__schema__(:embeds),
        Map.has_key?(cs.changes, field) or cast_embed_input?(cs, field),
        reduce: cs do
      cs -> Ecto.Changeset.add_error(cs, field, "cannot change an embed in a guarded update")
    end
  end

  defp cast_embed_input?(cs, field) do
    is_map_key(cs.params || %{}, Atom.to_string(field)) and
      match?({:embed, %{on_cast: fun}} when not is_nil(fun), cs.types[field])
  end

  # The row an update changes is not read first, so its changeset starts from fields that are not
  # loaded, and whatever is cast, or put by validate: or changeset:, is a change. From a new struct,
  # a value equal to the schema's default, or nil, would be none to Ecto, and clearing a field would
  # be ignored without a word. Embeds and the key keep their own empty values, which Ecto reads.
  defp unread(schema, scope) do
    kept = schema.__schema__(:embeds) ++ schema.__schema__(:primary_key) ++ List.wrap(schema.__roost__(:tenant))
    struct(new(schema, scope), for(f <- schema.__schema__(:fields) -- kept, do: {f, %Roost.NotLoaded{field: f}}))
  end

  defp new(schema, scope) do
    case schema.__roost__(:tenant) do
      nil -> struct(schema)
      tenant -> struct(schema, [{tenant, Roost.Scope.tenant(scope)}])
    end
  end

  # Ecto puts the schema default in place of a blank. Check the original
  # input with Ecto's own trimming rule, without casting the field twice.
  defp clear_blanks(cs, schema) do
    defaults = struct(schema)

    for {field, value} <- cs.changes,
        not is_nil(value),
        blank?(cs, field),
        not empty?(cs, field, Map.fetch!(defaults, field)),
        reduce: cs do
      cs -> force_change(cs, field, nil)
    end
  end

  defp empty?(cs, field, default),
    do: default in [[], %{}] or Ecto.Type.trim(cs.types[field], default) in cs.empty_values

  @doc false
  def blank?(cs, field), do: Ecto.Type.trim(cs.types[field], cs.params[Atom.to_string(field)]) in cs.empty_values

  @doc "Applies a list of `{field, constraints}` to a changeset."
  def validate_fields(changeset, fields, opts \\ []) do
    Enum.reduce(fields, changeset, fn {field, constraints}, cs -> validate_field(cs, field, constraints, opts) end)
  end

  @doc false
  # Says of each `unique` what to answer when the database refuses a row for it.
  def uniques(cs, schema) do
    for %{unique: true} = index <- Roost.Schema.indexes(schema), name <- index.names, reduce: cs do
      cs -> Ecto.Changeset.unique_constraint(cs, index.on, name: name, message: taken(index))
    end
  end

  @doc false
  # The same for a guarded update, which is a statement and not a changeset: nil for another error.
  def unique_error(repo, schema, error) do
    connection = Module.concat(repo.__adapter__(), Connection)

    with [unique: name] <- connection.to_constraints(error, []),
         %{} = index <- Enum.find(Roost.Schema.indexes(schema), &(&1.unique and name in &1.names)) do
      schema
      |> struct()
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.add_error(index.on, taken(index), constraint: :unique, constraint_name: name)
      |> Map.put(:action, :update)
    else
      _ -> nil
    end
  end

  defp taken(index), do: index.message || "has already been taken"

  defp validate_field(cs, field, constraints, opts) do
    Enum.reduce(constraints, cs, fn
      {:required, true}, cs ->
        cond do
          opts[:partial] && not is_map_key(cs.params || %{}, Atom.to_string(field)) -> cs
          field in Keyword.get(opts, :blank, []) -> require_non_nil(cs, field)
          true -> validate_required(cs, [field])
        end

      {:required, false}, cs ->
        cs

      {:min_length, n}, cs ->
        validate_length(cs, field, min: n)

      {:max_length, n}, cs ->
        validate_length(cs, field, max: n)

      {:min, n}, cs ->
        validate_number(cs, field, greater_than_or_equal_to: n)

      {:max, n}, cs ->
        validate_number(cs, field, less_than_or_equal_to: n)

      {:format, {source, regex_opts}}, cs ->
        validate_format(cs, field, Regex.compile!(source, regex_opts))

      {:in, values}, cs ->
        validate_inclusion(cs, field, values)

      {:items, constraints}, cs ->
        {:array, type} = cs.types[field]
        validate_change(cs, field, &items(&1, &2, type, constraints))

      {other, _}, _cs ->
        raise ArgumentError, "unknown constraint #{inspect(other)} on #{field}"
    end)
  end

  # Ecto's required check also rejects blanks. With blank: true only nil is missing.
  defp require_non_nil(cs, field) do
    if get_field(cs, field) == nil and not Keyword.has_key?(cs.errors, field),
      do: add_error(cs, field, "can't be blank", validation: :required),
      else: cs
  end

  # The first item that does not fit, and why. One is enough to say, and a list may hold thousands.
  defp items(field, values, type, constraints) do
    values
    |> Enum.with_index(1)
    |> Enum.find_value([], fn {value, n} ->
      cs = {%{}, %{item: type}} |> change(%{item: value}) |> validate_field(:item, constraints, [])

      case cs.errors do
        [] -> nil
        # An item of an item, such as 2.1.
        [{:item, {message, [{:item, inner} | opts]}} | _] -> [{field, {message, [{:item, "#{n}.#{inner}"} | opts]}}]
        [{:item, {message, opts}} | _] -> [{field, {"item %{item} " <> message, [{:item, n} | opts]}}]
      end
    end)
  end
end
