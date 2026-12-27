defmodule Roost.Strict do
  @moduledoc """
  Strict mode: in the environments you choose, an Ecto query that reads a protected schema
  without going through Roost raises, unless the Repo call says `trusted: true`.

  Turn it on with one line in the application's Repo, after `use Ecto.Repo`:

      defmodule MyApp.Repo do
        use Ecto.Repo, otp_app: :my_app, adapter: Ecto.Adapters.Postgres
        use Roost.Strict, enabled: Mix.env() == :test
      end

  `enabled:` is required and is the only switch. When it is true, `use Roost.Strict` defines
  `prepare_query/3`; when it is false, it defines nothing. A Repo that already defines
  `prepare_query/3` calls `Roost.Strict.check!(query, opts)` from it instead.

  A schema is protected when it has a tenant, a rule (`permit` or `forbid`) or a `hide` mask.
  Roost passes `roost: true` on its own calls. A query composed around `Roost.query/3` passes,
  because the protected table is reached only through Roost's sealed query; the same query with
  a direct join to a protected schema raises. One spelling marks trusted access:

      Repo.all(Ticket, trusted: true)

  ## Limits

    * Only queries are checked. Ecto has no hook for `Repo.insert`, `update` or `delete` of a
      struct or changeset, or for `insert_all` of rows.
    * Only the query's `from` and joins are inspected, not CTEs, unions, or subqueries inside
      `where` and `select`.
    * A query Roost built is recognized by its root binding. The unmasked query
      `Roost.Target.to_query/1` returns has the same root and passes; a protected schema the
      caller joins to it raises.
    * `Repo.preload`, `Repo.get`, `Repo.reload` and `Ecto.Changeset.unsafe_validate_unique`
      issue queries too, so they need the option passed to them:
      `Repo.preload(ticket, :representative, trusted: true)`.
    * It is a development aid, not a security boundary.
  """

  defmacro __using__(opts) do
    unless Keyword.has_key?(opts, :enabled) do
      raise ArgumentError, "use Roost.Strict needs enabled:, for example enabled: Mix.env() == :test"
    end

    case Keyword.keys(opts) -- [:enabled] do
      [] -> :ok
      other -> raise ArgumentError, "use Roost.Strict takes only enabled:, got #{inspect(other)}"
    end

    quote do
      if unquote(opts[:enabled]) do
        @impl Ecto.Repo
        def prepare_query(_operation, query, opts), do: {Roost.Strict.check!(query, opts), opts}
      end
    end
  end

  @doc """
  Returns `query` when it came from Roost, was marked `trusted: true`, or reads no protected
  schema outside a sealed Roost query. Raises `ArgumentError` otherwise.
  """
  def check!(query, opts) do
    if opts[:roost] || opts[:trusted], do: query, else: check_query!(query)
  end

  @doc "True when `schema` has a tenant, a rule or a mask."
  def protected?(schema) do
    Roost.Schema.schema?(schema) and
      (schema.__roost__(:tenant) != nil or schema.__roost__(:rules) != [] or schema.__roost__(:hidden) != [])
  end

  defp check_query!(%Ecto.Query{} = q) do
    bound = if sealed?(q), do: bound_schema(q), else: check_source!(q.from, [])

    Enum.reduce(q.joins, [bound], fn join, bound ->
      bound ++ [if(sealed?(q) and ours?(join), do: nil, else: check_source!(join, bound))]
    end)

    q
  end

  defp check_query!(other), do: other

  defp sealed?(%Ecto.Query{from: %{as: as}}), do: as == Roost.root()
  defp sealed?(_), do: false

  # The joins of a query Roost built are named after its root: `roost.rep`, `roost#tickets#0`.
  defp ours?(%{as: as}) when is_atom(as),
    do: String.starts_with?(Atom.to_string(as), ["#{Roost.root()}.", "#{Roost.root()}#"])

  defp ours?(_), do: false

  # Checks one source and returns the schema it binds, so a later `assoc/2` join can be resolved.
  defp check_source!(%{source: %Ecto.SubQuery{query: inner}}, _bound) do
    check_query!(inner)
    bound_schema(inner)
  end

  defp check_source!(%{assoc: {ix, name}}, bound) do
    case Enum.at(bound, ix) do
      nil -> nil
      owner -> check_assoc!(owner, name)
    end
  end

  defp check_source!(%{source: {_table, schema}}, _bound) when is_atom(schema), do: check_schema!(schema)
  defp check_source!(_, _bound), do: nil

  # Every table the association reads: the steps of a `through`, and a join schema.
  defp check_assoc!(owner, name) do
    case owner.__schema__(:association, name) do
      nil ->
        nil

      %Ecto.Association.HasThrough{through: path} ->
        Enum.reduce(path, owner, &(&2 && check_assoc!(&2, &1)))

      %{related: related} = assoc ->
        with %{join_through: join} when is_atom(join) <- assoc, do: check_schema!(join)
        check_schema!(related)
    end
  end

  defp bound_schema(%Ecto.Query{from: %{source: %Ecto.SubQuery{query: inner}}}), do: bound_schema(inner)
  defp bound_schema(%Ecto.Query{from: %{source: {_table, schema}}}), do: schema
  defp bound_schema(_), do: nil

  defp check_schema!(nil), do: nil

  defp check_schema!(schema) do
    if protected?(schema) do
      raise ArgumentError,
            "strict mode: #{inspect(schema)} is a protected schema queried outside Roost. " <>
              "Start from Roost.query/3, or pass trusted: true to the Repo call"
    end

    schema
  end
end
