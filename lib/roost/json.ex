defmodule Roost.Json do
  @moduledoc """
  What any surface that speaks JSON needs: the JSON Schema of what an operation takes and returns, its
  values as JSON, and its errors as text.

  A surface (JSON:API, MCP tools, a GraphQL schema) is a package of its own. It reads
  `Roost.manifest/1` for the operations, calls the domain's functions with a scope, and takes from here
  what is the same in all of them. For example, a local tool can use the same input schema as
  `Roost.Mcp` and `Roost.JsonApi`:

      op = Roost.Manifest.operation!(Helpdesk.Support, :open_ticket)
      %{name: "open_ticket", inputSchema: Roost.Json.input(op)}

      case Helpdesk.Support.open_ticket(scope, arguments) do
        {:ok, %Ticket{} = ticket} -> ticket |> Map.take([:id, :subject]) |> Roost.Json.encode()
        # A row the caller cannot see, or one that is deleted.
        {:ok, other} -> Roost.Json.encode(other)
        {:error, %Ecto.Changeset{} = cs} -> Roost.Json.errors(cs)
        {:error, reason} -> reason
      end

  A surface chooses the fields it shows, as `Map.take/2` does here: a row holds every field its caller may
  read. `encode/1` refuses a whole row.
  """

  @doc """
  The schema of what a caller may send to an operation of the manifest: its accepted fields and its
  arguments, with the constraints each declares. Not the target of a write or the options of a read.

  An input with a default that satisfies `required: true` may be omitted. The same goes for every accepted
  field in an update. Null is in the schema where it says something: a field an update may clear, and an argument
  with `null: true`. Omit an input to request its default. An explicit null can replace the
  default with nil. A constraint that JSON Schema cannot state is left out. A value can still fail a decimal constraint or an Elixir-specific regex.
  """
  def input(op) do
    inputs = op.accept ++ op.args
    must = if op.kind == :create, do: inputs, else: op.args

    %{
      "type" => "object",
      "properties" => Map.new(inputs, &{Atom.to_string(&1.name), property(&1, clears?(op, &1))}),
      "required" => for(i <- must, i.required and not usable_default?(i), do: Atom.to_string(i.name))
    }
  end

  defp clears?(_op, %{null: null?}), do: null?
  defp clears?(op, field), do: op.kind != :create and not field.required

  defp property(input, null?) do
    schema = Enum.reduce(input.constraints, type(input.type), &constraint(&1, &2, input.type))
    schema = if null?, do: nullable(schema), else: schema
    schema = described(schema, input.description)

    if usable_default?(input) and plain?(input.default),
      do: Map.put(schema, "default", encode(input.default)),
      else: schema
  end

  defp usable_default?(input) do
    input.default != nil and
      (not input.required or Map.get(input, :blank, false) or
         input.default not in Ecto.Changeset.empty_values())
  end

  @doc "The schema with a description, if there is one."
  def described(schema, nil), do: schema
  def described(schema, text), do: Map.put(schema, "description", text)

  @doc "Allow a JSON null alongside the values of a scalar type."
  def nullable(%{"const" => value} = schema),
    do: schema |> Map.delete("const") |> Map.put("enum", [value]) |> nullable()

  def nullable(schema) do
    schema = if schema["type"], do: Map.update!(schema, "type", &[&1, "null"]), else: schema
    if schema["enum"], do: Map.update!(schema, "enum", &(&1 ++ [nil])), else: schema
  end

  # A decimal is a string on the wire, which has no minimum and more than one spelling.
  defp constraint({key, _}, s, :decimal) when key in [:min, :max, :in], do: s
  defp constraint({:min_length, n}, s, {:array, _}), do: Map.put(s, "minItems", n)
  defp constraint({:max_length, n}, s, {:array, _}), do: Map.put(s, "maxItems", n)
  defp constraint({:min_length, n}, s, _), do: Map.put(s, "minLength", n)
  defp constraint({:max_length, n}, s, _), do: Map.put(s, "maxLength", n)
  defp constraint({key, %Decimal{} = n}, s, type), do: constraint({key, Decimal.to_float(n)}, s, type)
  defp constraint({:min, n}, s, _), do: Map.put(s, "minimum", n)
  defp constraint({:max, n}, s, _), do: Map.put(s, "maximum", n)
  defp constraint({:in, values}, s, _), do: Map.put(s, "enum", values |> Enum.to_list() |> encode())

  defp constraint({:format, source}, s, _) when is_binary(source) do
    case pattern(source) do
      nil -> s
      pattern -> Map.put(s, "pattern", pattern)
    end
  end

  defp constraint({:items, constraints}, s, {:array, type}),
    do: Map.update!(s, "items", fn items -> Enum.reduce(constraints, items, &constraint(&1, &2, type)) end)

  defp constraint(_, s, _), do: s

  # JSON Schema's patterns are JavaScript's: no \\A and \\z, and none of the forms below.
  @elixir_only ~r/\(\?(?![:=!])|\[\[:|[*+?}]\+|\\[hHRKGQEXNaeCz]|\\x\{|\\p\{\^|\(\*/

  defp pattern(source) do
    source = Regex.replace(~r/\\\\|\\[AzZ]/, source, &Map.get(%{"\\A" => "^", "\\z" => "$", "\\Z" => "$"}, &1, &1))
    if not Regex.match?(@elixir_only, source), do: source
  end

  @scalars [:integer, :id, :float, :string, :boolean, :decimal, :date, :time, :time_usec] ++
             [:naive_datetime, :naive_datetime_usec, :utc_datetime, :utc_datetime_usec, Ecto.UUID, :binary_id]

  @doc """
  The schema of a `returns:`. It raises for one that does not say what JSON it is, such as `:any`, `:map`
  or a struct, so that no surface publishes an internal value by accident.
  """
  def result({:array, type}), do: %{"type" => "array", "items" => result(type)}

  def result({:one_of, values}), do: %{"enum" => encode(values)}
  def result(:ok), do: %{"const" => "ok"}
  def result(type) when type in @scalars, do: type(type)

  def result({:map, fields}) when is_list(fields) do
    props = Map.new(fields, fn {name, type} -> {Atom.to_string(name), result_field(type)} end)
    always = for {name, type} <- fields, not (is_list(type) and type[:null] == true), do: Atom.to_string(name)
    %{"type" => "object", "properties" => props, "required" => Enum.sort(always), "additionalProperties" => false}
  end

  def result({:map, type}), do: %{"type" => "object", "additionalProperties" => result(type)}

  def result(type) do
    raise ArgumentError,
          "returns: #{inspect(type)} needs an explicit JSON result shape, such as {:map, [count: :integer]}"
  end

  defp result_field(opts) when is_list(opts) do
    schema = result(opts[:type])
    schema = if opts[:null], do: nullable(schema), else: schema
    described(schema, opts[:description])
  end

  defp result_field(type), do: result(type)

  @doc "The schema of one value of a type, as `Roost.Manifest.type/2` and the manifest give it."
  def type({:object, inputs}),
    do: input(%{accept: [], args: inputs, kind: :action}) |> Map.put("additionalProperties", false)

  def type({:array, type}), do: %{"type" => "array", "items" => type(type)}
  def type({:one_of, values}), do: type({:enum, values})
  def type(:map), do: %{"type" => "object"}
  def type({:map, type}), do: %{"type" => "object", "additionalProperties" => type(type)}
  def type({:enum, values}), do: %{"type" => "string", "enum" => Enum.map(values, &Atom.to_string/1)}
  def type(t) when t in [:integer, :id], do: %{"type" => "integer"}
  def type(:float), do: %{"type" => "number"}
  # Encoded as a string, as Jason encodes a Decimal, so no precision is lost.
  def type(:decimal), do: %{"type" => "string", "format" => "decimal"}
  def type(:boolean), do: %{"type" => "boolean"}
  def type(t) when t in [:utc_datetime, :utc_datetime_usec], do: %{"type" => "string", "format" => "date-time"}
  def type(:date), do: %{"type" => "string", "format" => "date"}
  def type(t) when t in [Ecto.UUID, :binary_id], do: %{"type" => "string", "format" => "uuid"}
  # A time of day or a naive datetime has no offset, so it matches no RFC 3339 format.
  def type(_), do: %{"type" => "string"}

  @doc """
  A value as `JSON.encode!/1` takes it, in the form `type/1` describes. What a write answers in place of a
  row has a form too: `%{"id" => 1, "deleted" => true}` and `%{"id" => 1, "visible" => false}`.

  Any other struct or tuple raises, so that a row's fields are never published by accident: choose them
  first. A struct with its own `JSON.Encoder` is left to it.
  """
  def encode(%DateTime{} = v), do: DateTime.to_iso8601(v)
  def encode(%NaiveDateTime{} = v), do: NaiveDateTime.to_iso8601(v)
  def encode(%Date{} = v), do: Date.to_iso8601(v)
  def encode(%Time{} = v), do: Time.to_iso8601(v)
  def encode(%Decimal{} = v), do: Decimal.to_string(v)
  def encode(%Roost.NotLoaded{}), do: nil
  def encode(%Roost.NotVisible{id: id}), do: %{"id" => encode(id), "visible" => false}
  def encode({:deleted, id}), do: %{"id" => encode(id), "deleted" => true}

  def encode(%{__struct__: module} = v) do
    if JSON.Encoder.impl_for(v) in [nil, JSON.Encoder.Any],
      do: raise(ArgumentError, "a #{inspect(module)} has no JSON form; choose its fields, or give it a JSON.Encoder"),
      else: v
  end

  def encode(v) when is_tuple(v), do: raise(ArgumentError, "a tuple has no JSON form")
  def encode(v) when is_atom(v) and v not in [nil, true, false], do: Atom.to_string(v)
  def encode(v) when is_map(v), do: Map.new(v, fn {k, x} -> {to_string(k), encode(x)} end)
  def encode(v) when is_list(v), do: Enum.map(v, &encode/1)
  def encode(v), do: v

  @doc "The errors of invalid input as `{field, text}`, with the numbers and names filled in."
  def errors(%Ecto.Changeset{} = cs) do
    for {field, {msg, opts}} <- cs.errors do
      {field,
       Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
         # The message and its options are the application's: either may hold anything.
         case Enum.find(opts, fn {k, _} -> to_string(k) == key end) do
           {_, v} when is_binary(v) or is_atom(v) or is_number(v) -> to_string(v)
           {_, %Decimal{} = v} -> Decimal.to_string(v)
           {_, v} when is_list(v) -> if plain?(v), do: inspect(v), else: key
           _ -> key
         end
       end)}
    end
  end

  # Whether a value has a JSON form.
  defp plain?(v) do
    _ = encode(v)
    true
  rescue
    ArgumentError -> false
  end
end
