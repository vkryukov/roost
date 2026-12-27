defmodule Roost.Surface do
  @moduledoc """
  Shared checks and calls for `Roost.JsonApi` and `Roost.Mcp`. A surface chooses the fields to
  show, filter and sort by. It calls the same domain function a Phoenix context would call.

  `Roost.Manifest` describes the operations and `Roost.Json` has their JSON forms.
  """

  @doc "The input that identifies one row in a request, if any."
  def key(%{kind: :read, by: name}), do: name
  def key(%{kind: kind}) when kind in [:update, :delete], do: :id
  def key(_), do: nil

  @doc """
  Raises unless every field in `fields:`, `filter:` and `sort:` of `opts` can be used so.
  `op` is the manifest entry with the schema of the row the surface presents.
  """
  def check!(op, opts, label) do
    refuse = fn why -> raise ArgumentError, "#{label}: #{why}" end

    max = Keyword.get(opts, :max_page_size, 1)
    unless is_integer(max) and max > 0, do: refuse.("max_page_size: must be a positive integer")
    fields = Keyword.get(opts, :fields, [])
    filters = Keyword.get(opts, :filter, [])
    sorts = Keyword.get(opts, :sort, [])

    checks = [fields: fields, filter: filters, sort: sorts ++ page_keys!(op, filters, refuse)]

    for {key, names} <- checks, f <- names do
      derived = Roost.Schema.derived(op.schema, f)
      if key == :fields, do: Roost.Schema.query_field!(op.schema, f, label)

      cond do
        # A virtual field that is not a derive, `can` among them, is never read from a row.
        op.schema.__schema__(:type, f) == nil and derived == nil ->
          refuse.("#{key}: #{inspect(op.schema)} has no field #{inspect(f)}")

        key != :fields and derived != nil and derived.with != nil ->
          refuse.("#{key}: #{f} is computed in Elixir; it can only be a field")

        bound?(op, f) and key != :fields ->
          refuse.("cannot #{key} by #{f}, which is loaded with arguments")

        derived != nil and not bound?(op, f) and Roost.Manifest.requires_args?(derived) ->
          refuse.("#{key}: #{f} requires arguments")

        key != :fields and not Roost.Manifest.pageable?(op.schema, f, key) ->
          refuse.("cannot #{key} a page by #{f}")

        key == :sort and f not in fields ->
          refuse.("the page cursor includes #{f}, so list it in fields:")

        true ->
          :ok
      end
    end

    # A response must not start a second read after a successful write.
    if op.kind != :read do
      loaded = Roost.Query.merge_loads(op.schema, op.load)
      missing = for f <- fields, Roost.Schema.derived(op.schema, f), not Keyword.has_key?(loaded, f), do: f
      if missing != [], do: refuse.("add load: #{inspect(missing)} to #{op.name} to return these fields")
    end

    :ok
  end

  # A list is always paged. Its default order and the key used to break ties
  # appear in the cursor just like the fields the caller can choose.
  defp page_keys!(%{kind: :read, by: nil} = op, filters, refuse) do
    if op.order_sensitive?, do: refuse.("an order-sensitive filter cannot select a page")
    for arg <- op.args, arg.name in filters, do: refuse.("#{arg.name} is both an argument and a field filter")
    pk = Roost.Schema.primary_key!(op.schema, "a page")

    for entry <- List.wrap(op.order_by) ++ [pk] do
      name = with {_dir, e} <- entry, do: e

      unless is_atom(name),
        do:
          refuse.(
            "its order_by: is #{Roost.Expr.format(name)}, and a page sorts by field names; " <>
              "derive a field from it and sort by that"
          )

      name
    end
  end

  defp page_keys!(_, _, _), do: []

  @doc "Calls a published read through its public function, always returning a tagged answer."
  def read(%{domain: domain, op: op}, scope, key, params, opts) do
    keys = if op.by, do: [key], else: []
    inputs = if op.args == [], do: [], else: [Map.take(params, argument_names(op))]
    result = apply(domain, op.name, [scope] ++ keys ++ inputs ++ [opts])
    if keys == [] and inputs == [], do: {:ok, result}, else: result
  end

  @doc "The names an operation accepts as arguments over the wire."
  def argument_names(op), do: Enum.map(op.args, &Atom.to_string(&1.name))

  @doc "A field or -field from an allowlist, or nil when it is unknown."
  def sort(fields, value) do
    Enum.find_value(fields, fn f ->
      cond do
        value == "#{f}" -> {:asc, f}
        value == "-#{f}" -> {:desc, f}
        true -> nil
      end
    end)
  end

  defp bound?(op, name), do: Enum.any?(List.wrap(op.load), &match?({^name, [_ | _]}, &1))

  @doc "Derived fields the read does not already load."
  def loads(%{row: schema, op: op}, fields) do
    declared = List.wrap(op.load)
    for f <- fields, Roost.Schema.derived(schema, f), f not in declared, not List.keymember?(declared, f, 0), do: f
  end
end
