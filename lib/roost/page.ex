defmodule Roost.Page do
  @moduledoc """
  One page of a keyset-paginated read. Pass `after` unchanged to get the next page.
  It is nil on the last page. The cursor encodes the sort values and primary key
  in readable form. Only give it to someone allowed to see those fields.
  """
  defstruct entries: [], after: nil, more?: false

  @type t :: %__MODULE__{entries: list, after: String.t() | nil, more?: boolean}

  @doc false
  def encode(order, row) do
    order
    |> Enum.map(fn {_, f} ->
      case Map.get(row, f) do
        %Roost.NotLoaded{} -> raise ArgumentError, "cannot page by #{f}: it was not loaded"
        v -> plain(v, row.__struct__.__schema__(:type, f))
      end
    end)
    |> JSON.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp plain(v, {:parameterized, {Ecto.Enum, _}} = type), do: elem(Ecto.Type.dump(type, v), 1)
  defp plain(v, _), do: plain(v)

  defp plain(%DateTime{} = v), do: DateTime.to_iso8601(v)
  defp plain(%NaiveDateTime{} = v), do: NaiveDateTime.to_iso8601(v)
  defp plain(%Date{} = v), do: Date.to_iso8601(v)
  defp plain(%Time{} = v), do: Time.to_iso8601(v)
  defp plain(v) when is_atom(v) and v not in [nil, true, false], do: Atom.to_string(v)
  defp plain(v), do: v

  @doc false
  # The cursor is untrusted input: it is JSON, and each value is cast by its field's Ecto type.
  def decode!(schema, order, cursor) do
    with true <- is_binary(cursor),
         {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, values} when is_list(values) and length(values) == length(order) <- JSON.decode(json) do
      Enum.zip_with(order, values, fn {_, f}, v ->
        type = schema.__schema__(:type, f) || schema.__schema__(:virtual_type, f)

        with {:ok, value} <- component(type, v),
             true <- value != nil or f not in schema.__schema__(:primary_key) do
          value
        else
          _ -> raise ArgumentError, "invalid page cursor"
        end
      end)
    else
      _ -> raise ArgumentError, "invalid page cursor"
    end
  end

  defp component(_, nil), do: {:ok, nil}
  defp component({:parameterized, {Ecto.Enum, _}} = type, v), do: Ecto.Type.load(type, v)
  defp component(type, v), do: Roost.Check.cast_external(type, v)
end

defmodule Roost.Target do
  @moduledoc """
  What the body of a `defoperation ..., on: Schema` receives: the operation's rows, with the
  tenant and the operation's rule already applied. Pass it to `Roost.update/2` or
  `Roost.delete/1`, or turn it into an Ecto query with `to_query/1`.

  It also carries the operation's declared `where:` and its cast arguments:
  `Roost.update/2` and `Roost.delete/2` add the declared `where:` to any `where:` the body
  passes, as one conjunction in the guarded statement, and give its `arg.` references the
  operation's arguments. `to_query/1` applies the tenant, the rule, the declared `where:` and
  the target.
  """
  defstruct [
    :repo,
    :scope,
    :schema,
    :ability,
    :target,
    :domain,
    :operation,
    :where,
    :specs,
    args: %{},
    errors: :readable
  ]

  @doc """
  The target as an Ecto query over the rows this actor may act on (trusted, unmasked): the rows
  `Roost.update/2` and `Roost.delete/2` would write. A target that cannot name a row matches none.
  """
  def to_query(%__MODULE__{} = t) do
    import Ecto.Query
    scope = Roost.Scope.prepare(t.scope)

    case Roost.normalize_target(t.schema, t.target) do
      :miss -> from(x in t.schema, as: ^Roost.root(), where: false)
      target -> Roost.guarded(scope, t.schema, t.ability, target, where: t.where, args: t.args, specs: t.specs)
    end
  end
end
