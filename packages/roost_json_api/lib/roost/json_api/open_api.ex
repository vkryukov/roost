defmodule Roost.JsonApi.OpenApi do
  @moduledoc false
  # The routes of an API as an OpenAPI 3.1 document, from the lines that serve them.
  alias Roost.Json

  # Outside both sets of operation names.
  @errors "roost_errors"

  def document(api) do
    routes = Roost.JsonApi.routes(api)

    paths =
      routes
      |> Enum.group_by(&path/1)
      |> Map.new(fn {path, routes} -> {path, Map.new(routes, &{String.downcase(&1.method), operation(&1)})} end)

    schemas = routes |> Map.new(&{name(&1), answer(&1)}) |> Map.put(@errors, errors())

    %{
      "openapi" => "3.1.0",
      "info" => %{"title" => inspect(api), "version" => "1"},
      "paths" => paths,
      "components" => %{"schemas" => schemas}
    }
  end

  defp path(route) do
    "/" <>
      Enum.map_join(route.path, "/", fn
        name when is_atom(name) -> "{#{name}}"
        text -> URI.encode(text, &URI.char_unreserved?/1)
      end)
  end

  # Camelize only where it is one-to-one. OpenAPI component names cannot
  # contain '?' or '!', and two operations must never share a response.
  defp name(route) do
    name = Atom.to_string(route.op.name)

    if name =~ ~r/\A[a-z][a-z0-9]*(?:_[a-z][a-z0-9]*)*\z/,
      do: Macro.camelize(name),
      else: "op." <> String.replace(name, ~r/[^A-Za-z0-9_]/, &("-" <> Base.encode16(&1)))
  end

  defp operation(route) do
    ref = %{"$ref" => "#/components/schemas/#{name(route)}"}

    tags = if route.op.returns == :outcome, do: Roost.Manifest.outcomes(), else: [nil]

    success =
      for {status, outcomes} <- Enum.group_by(tags, &Roost.JsonApi.success_status(route, &1)), into: %{} do
        schema = document(route.word, ref, outcomes)
        {to_string(status), response(if(status == 201, do: "Created", else: "OK"), schema, route.word)}
      end

    %{
      "operationId" => Atom.to_string(route.op.name),
      "parameters" => parameters(route),
      "responses" =>
        Map.put(success, "default", response("Error", %{"$ref" => "#/components/schemas/#{@errors}"}, :error))
    }
    |> Json.described(route.op.description)
    |> put("tags", route.type && [route.type])
    |> put("requestBody", if(route.method != "GET", do: body(route)))
  end

  defp document(:route, ref, _), do: ref

  defp document(:index, ref, _),
    do: object(%{"data" => %{"type" => "array", "items" => ref}, "links" => links()}, ["data", "links"])

  defp document(_, ref, [nil]), do: object(%{"data" => ref}, ["data"])

  defp document(:post, ref, outcomes) do
    meta = object(%{"outcome" => Json.type({:enum, outcomes})}, ["outcome"])
    object(%{"data" => ref, "meta" => meta}, ["data", "meta"])
  end

  defp links, do: object(%{"next" => %{"type" => ["string", "null"]}}, ["next"])

  # ----------------------------------------------------------------- what it takes

  defp parameters(route) do
    input = Json.input(route.op)["properties"]
    in_path = for name when is_atom(name) <- route.path, do: name

    path =
      for name <- in_path do
        schema = if name == route.key, do: key(route), else: present(input[Atom.to_string(name)])
        parameter(Atom.to_string(name), "path", true, schema)
      end

    path ++ arguments(route, input, in_path) ++ query(route)
  end

  # A path always gives its parameters, so none of them is null.
  defp present(%{"type" => [type, "null"]} = schema), do: %{schema | "type" => type}
  defp present(schema), do: schema

  defp key(route) do
    [pk] = route.op.schema.__schema__(:primary_key)
    type(route.op.schema, if(route.op.kind == :read, do: route.key, else: pk))
  end

  defp query(%{word: :index} = route) do
    text = %{"type" => "string"}
    filters = Enum.flat_map(route.opts[:filter] || [], &filter(route, &1))
    sorts = Enum.flat_map(route.opts[:sort] || [], &[Atom.to_string(&1), "-#{&1}"])
    limit = %{"type" => "integer", "minimum" => 1, "maximum" => route.opts[:max_page_size] || 100}

    sort =
      if sorts == [],
        do: [],
        else: [
          "sort" |> parameter("query", false, text) |> Json.described("comma-separated: " <> Enum.join(sorts, ", "))
        ]

    filters ++
      sort ++ [parameter("page[limit]", "query", false, limit), parameter("page[after]", "query", false, text)]
  end

  defp query(_), do: []

  defp arguments(%{method: "GET"} = route, input, in_path) do
    required = Json.input(route.op)["required"]
    path = Enum.map(in_path, &Atom.to_string/1)

    for {name, schema} <- Enum.sort(input), name not in path do
      key = if route.op.kind == :read, do: "filter[#{name}]", else: name
      key = if "array" in List.wrap(schema["type"]), do: key <> "[]", else: key
      parameter(key, "query", name in required, present(schema))
    end
  end

  defp arguments(_, _, _), do: []

  defp filter(route, field) do
    schema = type(route.row, field)
    many = %{"type" => "array", "items" => schema}
    [parameter("filter[#{field}]", "query", false, schema), parameter("filter[#{field}][in][]", "query", false, many)]
  end

  defp parameter(name, where, required, schema) do
    {text, schema} = Map.pop(schema, "description")
    param = Json.described(%{"name" => name, "in" => where, "required" => required, "schema" => schema}, text)

    if where == "query" and schema["type"] == "object",
      do: Map.merge(param, %{"style" => "deepObject", "explode" => true}),
      else: param
  end

  defp body(route) do
    in_path = for name when is_atom(name) <- route.path, do: Atom.to_string(name)
    input = Json.input(route.op)
    properties = Map.drop(input["properties"], in_path)
    input = %{input | "properties" => properties, "required" => input["required"] -- in_path}
    input = if route.op.custom.changeset, do: input, else: Map.put(input, "additionalProperties", false)
    required? = input["required"] != []

    data =
      if route.word == :route do
        input
      else
        properties = %{"type" => %{"const" => route.type}, "attributes" => input}
        properties = if route.key, do: Map.put(properties, "id", %{"type" => "string"}), else: properties
        object(properties, if(required?, do: ["attributes"], else: []))
      end

    # A request without input may have no body at all.
    schema =
      if required?,
        do: object(%{"data" => data}, ["data"]),
        else: Map.put(object(%{"data" => data}, []), "additionalProperties", false)

    if route.word == :route and properties == %{},
      do: nil,
      else: %{"required" => required?, "content" => content(route.word, schema)}
  end

  # --------------------------------------------------------------- what it answers

  defp answer(%{word: :route, op: %{returns: :ok}}), do: object(%{"success" => %{"const" => true}}, ["success"])
  defp answer(%{word: :route, op: op}), do: Json.result(op.returns)

  defp answer(route) do
    [pk] = route.row.__schema__(:primary_key)

    attributes =
      for f <- Keyword.get(route.opts, :fields, []),
          f != pk,
          into: %{},
          do: {Atom.to_string(f), Json.nullable(type(route.row, f))}

    props = %{
      "type" => %{"const" => route.type},
      "id" => %{"type" => "string"},
      "attributes" => %{"type" => "object", "properties" => attributes}
    }

    object(Map.merge(props, acknowledgement(route)), ["type"])
  end

  # A write may answer without attributes: the caller cannot read the row, or it is gone.
  defp acknowledgement(%{op: %{kind: :read}}), do: %{}

  defp acknowledgement(%{op: op}) do
    keys = if op.kind == :delete, do: ["visible", "deleted"], else: ["visible"]
    %{"meta" => %{"type" => "object", "properties" => Map.new(keys, &{&1, %{"type" => "boolean"}})}}
  end

  defp errors do
    text = %{"type" => "string"}
    source = %{"type" => "object", "properties" => %{"pointer" => text, "parameter" => text}}
    parts = %{"status" => text, "code" => text, "title" => text, "detail" => text, "source" => source}
    item = object(Map.put(parts, "meta", %{"type" => "object"}), ["status", "code", "detail"])
    object(%{"errors" => %{"type" => "array", "items" => item}}, ["errors"])
  end

  # -------------------------------------------------------------------- shared

  defp type(schema, field) do
    schema |> Roost.Manifest.type(field) |> Json.type() |> Json.described(schema.__roost__(:descriptions)[field])
  end

  defp response(description, schema, word),
    do: %{"description" => description, "content" => content(word, schema)}

  defp content(word, schema), do: %{Roost.JsonApi.media_type(word) => %{"schema" => schema}}

  defp object(props, required), do: %{"type" => "object", "properties" => props, "required" => required}
  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)
end
