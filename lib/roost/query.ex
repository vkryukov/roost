defmodule Roost.Query do
  @moduledoc """
  A binding-free pipeline with Ecto's verb names. It needs no scope, so it is a reusable value;
  it becomes authorized when a domain runs it.

      import Roost.Query

      urgent_and_late =
        Ticket
        |> where(priority == :high and overdue?)
        |> order_by(desc: :inserted_at)
        |> load([:assignee_label, representative: [:open_tickets]])
        |> limit(50)

      Support.list_tickets(scope, urgent_and_late)

  Use a query as a relationship load to filter and sort its rows within the same scope.

      open = Ticket |> where(status == :open) |> order_by(:subject)
      Support.list_representatives(scope, load: [:open_tickets, tickets: open])

  The child schema must match. Child filters combine with AND and nested loads merge.
  Explicit sorts must agree with each other and any association preload order.
  A calculation in Elixir sees the fields as loaded, including explicit arguments.
  Conflicting explicit arguments and child limits or offsets raise. Parent selection
  and aggregates are independent of the child query.

  `where/2` takes expression syntax without `expr(...)`. If you already import `Ecto.Query`,
  qualify the binding-free pipeline so the two sets of verbs stay distinct.

      require Roost.Query, as: Q
      open = Ticket |> Q.where(status == :open) |> Q.order_by(:subject)
  """
  defstruct [:schema, wheres: [], order_by: [], load: [], limit: nil, offset: nil]

  @type t :: %__MODULE__{}

  @doc "Starts a query over `schema`."
  def new(%__MODULE__{} = q), do: q
  def new(schema) when is_atom(schema), do: %__MODULE__{schema: schema}

  @doc "Adds a filter. Several filters are ANDed."
  defmacro where(query, expression) do
    quote do: Roost.Query.__where__(unquote(query), unquote(Roost.Expr.build(expression)))
  end

  @doc """
  Sets the sort: `order_by(desc: :inserted_at)`, `order_by(asc: representative.name)`,
  `order_by(:subject)` or a list of these.
  """
  defmacro order_by(query, sorts) do
    sorts =
      sorts
      |> List.wrap()
      |> Enum.map(fn
        {dir, e} when is_atom(dir) and is_atom(e) -> {dir, e}
        {dir, e} when is_atom(dir) -> {dir, Roost.Expr.build(e)}
        name when is_atom(name) -> {:asc, name}
        other -> raise ArgumentError, "order_by takes field names and dir: expression, got: #{Macro.to_string(other)}"
      end)

    quote do: Roost.Query.__order_by__(unquote(query), unquote(sorts))
  end

  @doc false
  def __where__(query, e), do: update_in(new(query).wheres, &(&1 ++ [e]))

  @doc false
  def __order_by__(query, sorts), do: %{new(query) | order_by: sorts}

  @doc "Adds derived fields, relationships or `can` to load."
  def load(query, loads), do: update_in(new(query).load, &(&1 ++ List.wrap(loads)))

  @doc "Caps the number of rows."
  def limit(query, n), do: %{new(query) | limit: n}

  @doc "Skips rows."
  def offset(query, n), do: %{new(query) | offset: n}

  @doc "The read options this query stands for."
  def to_opts(%__MODULE__{} = q) do
    [where: q.wheres, order_by: q.order_by, load: q.load, limit: q.limit, offset: q.offset]
    |> Enum.reject(fn {_, v} -> v in [nil, []] end)
  end

  @doc false
  # One request per field. A relationship is a child query even when only its
  # name was given. Merge its loads before descending into the next relationship.
  def merge_loads(schema, loads) do
    entries = Enum.map(List.wrap(loads), &if(is_atom(&1), do: {&1, []}, else: &1))

    names = Enum.reduce(Keyword.keys(entries), [], &include(schema, &1, &2, []))

    for name <- Enum.reverse(names) do
      values = Keyword.get_values(entries, name)

      value =
        cond do
          name == :can ->
            Enum.flat_map(values, &List.wrap/1)

          d = Roost.Schema.derived(schema, name) ->
            if length(values) > 1 and length(Enum.uniq_by(values, &Roost.Schema.derive_args!(d, &1, "load"))) > 1,
              do: raise(ArgumentError, "conflicting derive arguments for #{name}")

            List.first(values, [])

          true ->
            q = child(schema, name, values)
            %{q | load: merge_loads(q.schema, q.load)}
        end

      {name, value}
    end
  end

  # Schedule each dependency before its consumer. A from: edge asks for the
  # field, not for a second copy of it with the default arguments.
  defp include(schema, name, done, path) do
    cond do
      name in done ->
        done

      name in path ->
        raise ArgumentError, "cyclic reference to #{inspect(schema)}.#{name}"

      true ->
        d = Roost.Schema.derived(schema, name)

        deps =
          for f <- if(d, do: d.from, else: []), Roost.Schema.derived(schema, f), reduce: done do
            acc -> include(schema, f, acc, [name | path])
          end

        [name | deps]
    end
  end

  defp child(schema, name, values) do
    assoc = schema.__schema__(:association, name)

    unless assoc,
      do: raise(ArgumentError, "#{inspect(schema)} has no derived field or relationship #{name}")

    related = Roost.Schema.loaded!(schema, name)
    unless Roost.Schema.schema?(related), do: raise(ArgumentError, "#{inspect(related)} is not a Roost schema")

    Enum.reduce(values, new(related), fn
      %__MODULE__{} = q, acc ->
        case Roost.Schema.relationship(schema, name) do
          {:error, msg} -> raise ArgumentError, msg
          {:ok, _} -> :ok
        end

        if q.schema != related,
          do: raise(ArgumentError, "#{name} loads #{inspect(related)}, the query is over #{inspect(q.schema)}")

        if q.limit != nil or q.offset != nil,
          do: raise(ArgumentError, "#{name}: a nested query cannot have limit or offset")

        sort = order(q.order_by)
        default = Map.get(assoc, :preload_order, [])

        if sort != [] and default != [] and (not is_list(default) or order(default) != sort),
          do: raise(ArgumentError, "#{name}: sort conflicts with preload_order")

        if sort != [] and acc.order_by != [] and sort !== acc.order_by,
          do: raise(ArgumentError, "conflicting sorts for #{name}")

        %{
          acc
          | wheres: acc.wheres ++ q.wheres,
            load: acc.load ++ List.wrap(q.load),
            order_by: if(sort == [], do: acc.order_by, else: sort)
        }

      nested, acc ->
        load(acc, nested)
    end)
  end

  @doc false
  def order(list) do
    Enum.map(List.wrap(list), fn
      {dir, name} when is_atom(name) -> {dir, {:ref, [], name}}
      {dir, e} -> {dir, e}
      name when is_atom(name) -> {:asc, {:ref, [], name}}
    end)
  end
end
