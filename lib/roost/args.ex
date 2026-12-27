defmodule Roost.Args do
  @moduledoc """
  Arguments of an operation or of a derived field.

      args: [representative_id: :uuid, reason: [type: :string, required: true, min_length: 10]]

  A spec is a type, or a keyword list with `type:`, `default:` and the field constraints. They are
  cast and validated by a schemaless `Ecto.Changeset`, so invalid arguments come back as one.
  A declared default is already a value of the argument's type. Use `default: 10` for an
  integer. Roost checks it when the domain or schema compiles, including the constraints
  on that value. The presence check (`required:`) still applies when the caller uses the default.

  A type is an Ecto type, with `:uuid` for `Ecto.UUID` at any depth. Parameterized Ecto types are
  input only. For an enum result use `{:one_of, [:open, :closed]}` (see `Roost.Operation`).
  To reuse an enum in an argument,
  write `args: [status: Ticket.__schema__(:type, :status)]`. The form casts it and the manifest
  lists the same choices as the field. Use nonblank names other than `nil`, `true` and `false`.
  Each name must cast back to its own choice.

  A blank string (`""` or only whitespace) is an empty form input. The argument takes
  its `default:`, or `nil` without one. An explicit `nil` stays `nil`, even with a default. Blank
  elements of an array are dropped, and a `:binary` is blank only when it is `""`. With `blank: true` a
  blank is a value like any other, kept as it was sent and enough for `required: true`: then `""` can clear
  a text that leaving the argument out keeps.

  `description:` says what the argument is, for an API document or an agent's tool list.

  ## In a `defoperation`

  A body can tell more apart than an expression can, so its arguments may be of three more kinds:

    * `null: true` makes nil a value like any other. A caller who sends it clears something, and an argument that
      was left out is not a key of `args`: `Map.fetch(args, :note)` is `{:ok, nil}` or `:error`. It takes no default.
    * `{:map, [prefix: [type: :string, required: true], note: :string]}` is an object with these fields, each a
      spec of its own. A field it does not have is refused, and so is a value that breaks its spec.
    * `{:one_of, [:private, :public]}` takes one of these atoms, or its name as text, and gives the atom.
  """
  import Ecto.Changeset, except: [cast: 3]

  @doc "Normalizes a keyword list of specs. A `defoperation` can also take objects, choices and nullable inputs."
  def specs(list, body? \\ false) do
    list = list || []
    unless Keyword.keyword?(list), do: raise(ArgumentError, "args: takes a list of name: type")
    Roost.Options.once!(list, "args:")

    for {name, raw} <- list do
      spec = spec(raw)

      if not body? and (spec.null or body_type?(spec.type)),
        do:
          raise(
            ArgumentError,
            "#{name}: only the body of a defoperation can take an object, {:one_of, atoms} or null: true"
          )

      {name, spec}
    end
  end

  defp spec(%{type: _} = spec), do: spec
  defp spec(raw) when not is_list(raw), do: spec(type: raw)

  defp spec(opts) do
    Roost.Options.once!(opts, "argument")
    {base, constraints} = Keyword.split(opts, [:type, :default, :description, :blank, :null])
    flags!(base)
    type = type(Keyword.fetch!(base, :type), :input)

    if base[:null] == true and (base[:default] != nil or constraints[:required] == true),
      do:
        raise(
          ArgumentError,
          "null: true says that a value may be missing, so it goes with neither required: nor default:"
        )

    unknown = Keyword.keys(constraints) -- Roost.Schema.__constraint_keys__()
    if unknown != [], do: raise(ArgumentError, "unknown argument options #{inspect(unknown)}")

    %{
      type: type,
      default: base[:default],
      description: base[:description],
      blank: base[:blank] == true,
      null: base[:null] == true,
      constraints: Roost.Schema.__constraints__(constraints, "an argument", type)
    }
  end

  defp flags!(opts) do
    for {name, v} <- opts,
        name in [:blank, :null],
        not is_boolean(v),
        do: raise(ArgumentError, "#{name}: takes a boolean, got #{inspect(v)}")
  end

  defp body_type?({kind, _}) when kind in [:object, :one_of], do: true
  defp body_type?({:map, fields}) when is_list(fields), do: true
  defp body_type?({_, inner}), do: body_type?(inner)
  defp body_type?(_), do: false

  @doc false
  def result(type), do: type(type, :result)

  @doc false
  def choice?(atom),
    do: is_atom(atom) and atom not in [nil, true, false] and String.trim(Atom.to_string(atom)) != ""

  # A named map is an input to cast or a result to check. All other Ecto
  # types and aliases mean the same thing at every depth.
  defp type({:map, fields}, :input) when is_list(fields), do: {:object, specs(fields, true)}

  defp type({:map, fields}, :result) when is_list(fields) do
    unless Keyword.keyword?(fields), do: raise(ArgumentError, "expected result fields, got #{inspect(fields)}")
    Roost.Options.once!(fields, "result")
    {:map, for({k, t} <- fields, do: {k, result_field(t)})}
  end

  defp type({:one_of, values} = type, _) do
    unless is_list(values) and values != [] and Enum.all?(values, &choice?/1) and Enum.uniq(values) == values,
      do: raise(ArgumentError, "one_of takes a nonempty list of distinct atom names, got #{inspect(values)}")

    type
  end

  defp type({kind, inner}, role) when kind in [:map, :array], do: {kind, type(inner, role)}
  defp type(:uuid, _), do: Ecto.UUID
  defp type(type, _), do: type

  defp result_field(opts) when is_list(opts) do
    # Preserve declaration order in the manifest. Keyword.validate! may reorder the list.
    Keyword.validate!(opts, [:type, :description, :null])
    flags!(opts)
    Keyword.update!(opts, :type, &result/1)
  end

  defp result_field(t), do: result(t)

  @doc false
  # Defaults are data in a changeset. Ecto casts and validates only changes.
  def check_default!(_name, %{default: nil}, _where), do: :ok

  def check_default!(name, %{default: value} = spec, where) do
    type = cast_type(spec.type)
    constraints = Keyword.delete(spec.constraints, :required)

    with {:ok, ^value} <- Ecto.Type.cast(type, value),
         cs = change({%{}, %{name => type}}, %{name => value}),
         %{valid?: true} <- Roost.Changeset.validate_fields(cs, [{name, constraints}]) do
      :ok
    else
      _ -> raise ArgumentError, "#{where}: default: #{default_error(spec.type, value)}"
    end
  end

  defp default_error({:object, fields}, value) when is_map(value) do
    case Enum.find(fields, fn {key, field} -> not field.null and not is_map_key(value, key) end) do
      {key, _} -> "is missing #{inspect(key)}"
      nil -> "must already be a valid object"
    end
  end

  defp default_error(type, _), do: "must already be a valid #{inspect(type)}"

  @doc false
  # The arguments of a derived field: written by a developer or chosen by a caller, so a value
  # that breaks its spec raises.
  def cast!([], [], _label), do: %{}

  def cast!(specs, given, label) do
    case cast(specs, given) do
      {:ok, args} ->
        args

      {:error, cs} ->
        raise ArgumentError, "#{label}: invalid arguments #{inspect(Keyword.keys(cs.errors))}: #{inspect(cs.errors)}"
    end
  end

  @doc "Casts and validates. Every declared argument is a key of the result, but for one with `null: true` left out."
  def cast(specs, params), do: cast(specs, params, [])

  @doc false
  # Other inputs still go through Ecto, including the :invalid sentinel.
  def cast([], params, []) when params in [nil, %{}, []], do: {:ok, %{}}

  def cast(specs, params, expression_args) do
    cs = changeset(specs, params, expression_args)

    with {:ok, args} <- apply_action(cs, :validate) do
      left_out = for {name, %{null: true}} <- specs, not Map.has_key?(cs.params, Atom.to_string(name)), do: name
      {:ok, Map.drop(args, left_out)}
    end
  end

  @doc false
  def changeset(specs, params, names \\ [], validate \\ nil) do
    types = Map.new(specs, fn {name, s} -> {name, cast_type(s.type)} end)
    defaults = Map.new(specs, fn {name, s} -> {name, s.default} end)
    params = if is_list(params), do: Map.new(params), else: params || %{}

    {kept, usual} = Enum.split_with(Map.keys(types), &specs[&1].blank)

    cs = {defaults, types} |> Ecto.Changeset.cast(params, usual) |> blank_to_default()
    cs = if kept == [], do: cs, else: Ecto.Changeset.cast(cs, params, kept, empty_values: [])
    fields = for {name, s} <- specs, do: {name, s.constraints}
    cs = Roost.Changeset.validate_fields(cs, fields, blank: kept)

    # A validator may replace an argument. Check the value the expression will see.
    cs = if validate, do: validate.(cs), else: cs

    Enum.reduce(names, cs, fn name, cs ->
      if Keyword.has_key?(cs.errors, name) or Roost.Check.valid_argument?(specs[name].type, get_field(cs, name)) do
        cs
      else
        add_error(cs, name, "is invalid", validation: :expression)
      end
    end)
  end

  defp cast_type({:object, specs}), do: Ecto.ParameterizedType.init(Roost.Args.Object, specs: specs)
  defp cast_type({:one_of, values}), do: Ecto.ParameterizedType.init(Ecto.Enum, values: values)
  defp cast_type({kind, inner}) when kind in [:array, :map], do: {kind, cast_type(inner)}
  defp cast_type(type), do: type

  # A schemaless cast turns a blank into nil, where a schema's cast restores the field's default.
  defp blank_to_default(cs) do
    for {name, nil} <- cs.changes, Roost.Changeset.blank?(cs, name), reduce: cs do
      cs -> delete_change(cs, name)
    end
  end
end

defmodule Roost.Args.Object do
  @moduledoc false
  # An argument that is an object: `{:map, [field: spec]}` in the `args:` of a `defoperation`.
  use Ecto.ParameterizedType

  @impl true
  def type(_), do: :map
  @impl true
  def init(opts), do: Keyword.fetch!(opts, :specs)
  @impl true
  def load(value, _, _), do: {:ok, value}
  @impl true
  def dump(value, _, _), do: {:ok, value}

  @impl true
  def cast(nil, _specs), do: {:ok, nil}

  def cast(value, specs) when is_map(value) and not is_struct(value) do
    known = for {name, _} <- specs, do: Atom.to_string(name)

    with [] <- Enum.map(Map.keys(value), &to_string/1) -- known,
         {:ok, fields} <- Roost.Args.cast(specs, value) do
      {:ok, fields}
    else
      [unknown | _] ->
        {:error, message: "has no field %{field}", field: unknown}

      {:error, cs} ->
        [{name, text} | _] = Roost.Json.errors(cs)
        {:error, message: "%{field} %{why}", field: Atom.to_string(name), why: text}
    end
  end

  def cast(_, _), do: :error
end
