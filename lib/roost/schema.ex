defmodule Roost.Schema do
  @moduledoc """
  `use Roost.Schema` is `use Ecto.Schema` plus a few words: `predicate` and `derive` for facts about a row, `permit`,
  `forbid` and `hide` for who may do what, and `unique` and `index` for the table. The module it produces is an
  ordinary Ecto schema.

      defmodule Helpdesk.Support.Ticket do
        use Roost.Schema, tenant: :tenant_id

        schema "tickets" do
          field :subject, :string, required: true, min_length: 3
          field :status, Ecto.Enum, values: [:open, :closed], default: :open
          field :sla_hours, :integer, default: 24
          field :internal_notes, :string
          belongs_to :representative, Helpdesk.Support.Representative
          timestamps()

          derive :overdue?, :boolean, status == :open and inserted_at < ago(sla_hours, :hour)
        end

        permit :read, representative.team == actor.team
        hide :internal_notes, unless: actor.role == :admin
      end

  ## Defaults

  The key type, the foreign key type, UTC timestamps and the tenant column are defaults, set once
  per application and overridable per schema:

      config :roost, id: :uuid_v7     # or :uuid, or :id (Ecto's own default)

  With `tenant: :tenant_id` the column is added unless the schema declares it; its type follows
  the key type, or `tenant_type:`. `@primary_key`, `@foreign_key_type` and `@timestamps_opts`
  written after `use` still win.

  Ecto's `load_in_query: false` leaves a column out of a struct. You may still
  filter on it or select it explicitly with `only:`. A primary key, an association's
  owner key, an input to an Elixir derive, a cursor or a published response needs
  the value on the struct.

  ## Field constraints

  `field` takes `required:`, `min_length:`, `max_length:`, `min:`, `max:`, `format:`, `in:` and `items:`,
  hands everything else to Ecto's `field`, and every operation that accepts the field validates
  them, through a changeset Roost builds. `description:` says what the field holds, for an API document
  or an agent's tool list.

  On a list `min_length:` and `max_length:` count its items, and `items: [max_length: 400]` holds each of them
  to constraints of its own.

  ## Derived fields

    * `derive :name, type, expression` - computed by the database, usable everywhere.
    * `derive :name, type, ... arg.x ..., args: [x: [type: :integer, default: 10]]` - with
      arguments, used as `name(x: 5)` in expressions and `load: [name: [x: 5]]`.
    * `derive :name, type, from: [...], with: &Mod.fun/2` - computed in Elixir from the listed
      fields after the rows are read; `fun` receives the row and the scope. It can be loaded,
      not filtered or sorted on.

  Unloaded derived fields read as `%Roost.NotLoaded{}`. A derived field of a related row
  (`ticket.mine?`) does not hold, or is nil, when there is no such row.

  ## Unique values and indexes

  Below the `schema` block, `unique :slug` or `unique [:rep_id, :day]` says that no two rows hold the same
  values. A write that breaks it answers `{:error, changeset}` with an error on the first field. `index
  :status` is for speed alone. `mix roost.gen.migration` writes both. In a schema with a tenant the tenant
  column comes first, so a value is unique within its tenant; `tenant: false` leaves it out. Options:
  `where:`, a condition in SQL for a partial index, `name:`, and for `unique` a `message:`.

  A `belongs_to` gets its foreign key and an index without being asked.

  ## Rules

  Inside a schema, `predicate :mine?, user_id == actor.id` is a boolean SQL derivation.
  In a rule, `permit :read, mine?` and `permit :read, expr(mine?)` compile identically.
  A one-way association needs an exact key on both ends. Use `field :parent_id, :id` for an
  integer foreign key when the child omits `belongs_to`. A direct child query can then recognize
  that comparisons to this field must stay exact.

  Every declared expression position (`derive`, `predicate`, `permit`, `forbid`, `hide`,
  a domain's `where:`) takes the bare form. An explicit `expr(...)`, a module attribute, a remote
  call (`Priority.one_step_up()`) and a bound variable stay Elixir; inside an expression, splice
  such a value with `^`. So a condition that several schemas share is a function that returns an `expr(...)`.

  A row is allowed when some `permit` matches and no `forbid` does. Order never matters.
  `:read` is the visibility rule; a write's ability is its operation's name. An operation of either kind
  may name another with `ability:`, and several may share one; `:all` matches every ability.
  """

  @constraints [:required, :min_length, :max_length, :min, :max, :format, :in, :items]

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      opts = Keyword.validate!(opts, [:id, :tenant, :tenant_type])
      use Ecto.Schema
      import Ecto.Schema, except: [schema: 2, field: 1, field: 2, field: 3]
      import Roost.Schema, except: [field: 1, field: 2, field: 3]
      import Roost.Expr, only: [expr: 1]

      for attr <- [:roost_derives, :roost_rules, :roost_hidden, :roost_fields, :roost_descriptions, :roost_indexes],
          do: Module.register_attribute(__MODULE__, attr, accumulate: true)

      {pk, fk, tenant_type} = Roost.Schema.__keys__(opts)
      if pk, do: Module.put_attribute(__MODULE__, :primary_key, pk)
      if fk, do: Module.put_attribute(__MODULE__, :foreign_key_type, fk)
      @timestamps_opts [type: :utc_datetime]
      @roost_tenant opts[:tenant]
      @roost_tenant_type opts[:tenant_type] || tenant_type
      @before_compile Roost.Schema
      @after_verify Roost.Schema
    end
  end

  @doc false
  def __keys__(opts) do
    case Keyword.get_lazy(opts, :id, fn -> Application.get_env(:roost, :id) end) do
      :uuid_v7 -> {{:id, Ecto.UUID, autogenerate: [version: 7]}, Ecto.UUID, Ecto.UUID}
      :uuid -> {{:id, Ecto.UUID, autogenerate: true}, Ecto.UUID, Ecto.UUID}
      nil -> {nil, nil, :id}
      :id -> {nil, nil, :id}
      other -> raise ArgumentError, "unknown id type #{inspect(other)}; use :uuid_v7, :uuid or :id"
    end
  end

  @doc """
  Ecto's `schema/2`, with Roost's `field` and the tenant column. Inside the block, `field`
  takes constraint options; everything else is Ecto's.
  """
  defmacro schema(source, do: block) do
    block = qualify_field(block)

    quote do
      Ecto.Schema.schema unquote(source) do
        unquote(block)

        if @roost_tenant && !List.keymember?(Module.get_attribute(__MODULE__, :ecto_fields), @roost_tenant, 0),
          do: Ecto.Schema.field(@roost_tenant, @roost_tenant_type)

        Ecto.Schema.field(:can, :map,
          virtual: true,
          default: %Roost.NotLoaded{field: :can},
          skip_default_validation: true
        )
      end
    end
  end

  # Ecto imports its own `field` inside the block; calls to it are rewritten to ours.
  # An inline embed is a plain Ecto schema: its fields stay Ecto's, which refuses a constraint
  # option that nothing would check.
  defp qualify_field({embed, _, args} = ast) when embed in [:embeds_one, :embeds_many] and is_list(args), do: ast

  defp qualify_field({:field, meta, args}) when is_list(args),
    do: {{:., meta, [{:__aliases__, [alias: false], [:Roost, :Schema]}, :field]}, meta, args}

  defp qualify_field({form, meta, args}), do: {qualify_field(form), meta, qualify_field(args)}
  defp qualify_field({a, b}), do: {qualify_field(a), qualify_field(b)}
  defp qualify_field(list) when is_list(list), do: Enum.map(list, &qualify_field/1)
  defp qualify_field(ast), do: ast

  @doc false
  def __constraint_keys__, do: @constraints

  @doc "Ecto's `field`, plus constraint options."
  defmacro field(name, type \\ :string, opts \\ []) do
    quote bind_quoted: [name: name, type: type, opts: opts] do
      {description, opts} = Keyword.pop(opts, :description)
      if description, do: Module.put_attribute(__MODULE__, :roost_descriptions, {name, description})
      {constraints, ecto_opts} = Keyword.split(opts, Roost.Schema.__constraint_keys__())
      @roost_fields {name, Roost.Schema.__constraints__(constraints, name, type)}
      Ecto.Schema.field(name, type, ecto_opts)
    end
  end

  # A regex cannot be stored in a module attribute, so it is kept as its source and options.
  @doc false
  def __constraints__(constraints, name, type) do
    Enum.map(constraints, fn
      {:items, given} ->
        {:items, items!(given, name, type)}

      {key, value} ->
        unless constraint?(key, value),
          do: raise(ArgumentError, "#{name}: #{key}: does not take #{inspect(value)}")

        if key == :format, do: {:format, {Regex.source(value), Regex.opts(value)}}, else: {key, value}
    end)
  end

  defp items!(given, name, {:array, type}) do
    allowed = @constraints -- [:required]

    unless Keyword.keyword?(given) and given != [] and Keyword.keys(given) -- allowed == [],
      do: raise(ArgumentError, "#{name}: items: takes some of #{inspect(allowed)}, got #{inspect(given)}")

    __constraints__(given, "#{name}: items", type)
  end

  defp items!(_given, name, type),
    do: raise(ArgumentError, "#{name}: items: is about the items of a list, and the type is #{inspect(type)}")

  defp constraint?(:required, v), do: is_boolean(v)
  defp constraint?(key, v) when key in [:min_length, :max_length], do: is_integer(v) and v >= 0
  defp constraint?(key, v) when key in [:min, :max], do: is_number(v) or is_struct(v, Decimal)
  defp constraint?(:format, v), do: is_struct(v, Regex)
  defp constraint?(:in, v), do: is_list(v) or (is_struct(v) and Enumerable.impl_for(v) != nil)

  @doc "A boolean SQL derivation. References use the same expression syntax as a rule."
  defmacro predicate(name, condition) do
    quote do
      Roost.Schema.derive(unquote(name), :boolean, unquote(condition))
    end
  end

  @doc """
  A field computed from the row, by the database or, with `from:`/`with:`, in Elixir.
  Elixir calculations take no arguments. Their dependencies must be loadable by name alone.
  Within one load, a dependency explicitly requested with arguments has that
  same value in the calculation. Repeat those arguments on a later load.
  """
  defmacro derive(name, type, definition, opts \\ []) do
    definition = if Keyword.keyword?(definition), do: definition, else: Roost.Expr.declared(definition, __CALLER__)

    quote bind_quoted: [name: name, type: type, definition: definition, opts: opts] do
      derive = Roost.Schema.__derive__(name, type, definition, opts)
      @roost_derives derive
      Ecto.Schema.field(name, type,
        virtual: true,
        default: %Roost.NotLoaded{field: name},
        skip_default_validation: true
      )
    end
  end

  @doc false
  def __derive__(name, type, definition, opts) do
    base = %{name: name, type: type, expr: nil, args: [], from: [], with: nil}

    cond do
      Roost.Expr.expression?(definition) ->
        opts = Keyword.validate!(opts, args: [])
        %{base | expr: definition, args: Roost.Args.specs(opts[:args])}

      Keyword.keyword?(definition) and Keyword.has_key?(definition, :with) ->
        if opts != [],
          do:
            raise(
              ArgumentError,
              "derive #{name}: #{inspect(Keyword.keys(opts))} do not apply to a field computed in Elixir"
            )

        definition = Keyword.validate!(definition, [:with, from: []])
        fun = Keyword.fetch!(definition, :with)
        if not is_function(fun, 2), do: raise(ArgumentError, "derive #{name}: with: must be a function of arity 2")
        %{base | from: Keyword.get(definition, :from, []), with: fun}

      true ->
        raise ArgumentError, "derive #{name} needs an expression or from:/with:"
    end
  end

  @doc "Allows `abilities` where the expression holds."
  defmacro permit(abilities, definition), do: rule(:permit, abilities, definition, __CALLER__)

  @doc "Denies `abilities` where the expression holds, whatever any permit says."
  defmacro forbid(abilities, definition), do: rule(:forbid, abilities, definition, __CALLER__)

  defp rule(kind, abilities, definition, env) do
    condition = Roost.Expr.declared(definition, env)

    quote do
      @roost_rules Roost.Schema.__rule__(unquote(kind), unquote(abilities), unquote(condition))
    end
  end

  @doc false
  def __rule__(kind, abilities, condition) do
    abilities = List.wrap(abilities)
    if abilities == [], do: raise(ArgumentError, "#{kind} names no ability")

    unless Roost.Expr.expression?(condition),
      do: raise(ArgumentError, "#{kind} takes a condition, got #{inspect(condition)}")

    {kind, abilities, condition}
  end

  @doc "No two rows hold the same values in `fields`. See \"Unique values and indexes\" above."
  defmacro unique(fields, opts \\ []), do: index_ast(fields, opts, true)

  @doc "An index on `fields`. See \"Unique values and indexes\" above."
  defmacro index(fields, opts \\ []), do: index_ast(fields, opts, false)

  defp index_ast(fields, opts, unique?) do
    quote do
      @roost_indexes Roost.Schema.__index__(unquote(fields), unquote(opts), unquote(unique?), @roost_tenant)
    end
  end

  @doc false
  def __index__(fields, opts, unique?, tenant) do
    opts = Keyword.validate!(opts, [:where, :name, tenant: true] ++ if(unique?, do: [:message], else: []))
    fields = List.wrap(fields)
    if fields == [], do: raise(ArgumentError, "an index names at least one field")
    first = if tenant != nil and opts[:tenant] and tenant not in fields, do: [tenant], else: []
    name = opts[:name] && to_string(opts[:name])

    %{
      fields: first ++ fields,
      on: hd(fields),
      unique: unique?,
      where: opts[:where],
      name: name,
      message: opts[:message]
    }
  end

  @doc false
  # The indexes of a schema, with the name Ecto gives one that has none.
  def indexes(schema) do
    table = schema.__schema__(:source)

    for index <- schema.__roost__(:indexes) do
      columns = Enum.map(index.fields, &schema.__schema__(:field_source, &1))
      usual = Enum.join([table | columns] ++ ["index"], "_")
      # SQLite reports the columns of a violated index and not its name, which Ecto then calls so.
      Map.merge(index, %{columns: columns, name: index.name || usual, names: Enum.uniq([index.name || usual, usual])})
    end
  end

  @doc false
  # The columns of the unique value that `fields` name: the primary key or a `unique`, with the tenant
  # it is under.
  def unique!(schema, fields, where) do
    tenant = List.wrap(schema.__roost__(:tenant))

    keys = [
      schema.__schema__(:primary_key) | for(%{unique: true, where: nil} = i <- schema.__roost__(:indexes), do: i.fields)
    ]

    Enum.find(keys, &(Enum.sort(&1) == Enum.sort(Enum.uniq(tenant ++ fields)))) ||
      Enum.find(keys, &(Enum.sort(&1) == Enum.sort(fields))) ||
      raise(
        ArgumentError,
        "#{where} #{inspect(fields)} is not the primary key nor a unique of #{inspect(schema)}; declare unique #{inspect(fields)}"
      )
  end

  @doc """
  Masks `field`, a column, so that it reads as nil unless the expression
  holds. A derived field reads the masked value of each column it names; to mask what it
  shows, hide those columns. The primary key and a column a relationship joins on are refused: the
  relationship would reveal them.
  """
  defmacro hide(field, unless: visible) do
    quote do
      @roost_hidden {unquote(field), Roost.Schema.__visible__(unquote(Roost.Expr.declared(visible, __CALLER__)))}
    end
  end

  @doc false
  def __visible__(condition) do
    if Roost.Expr.expression?(condition),
      do: condition,
      else: raise(ArgumentError, "hide ..., unless: takes a condition, got #{inspect(condition)}")
  end

  defmacro __before_compile__(env) do
    get = &Module.get_attribute(env.module, &1)
    derives = get.(:roost_derives) |> Enum.reverse() |> Macro.escape()
    rules = get.(:roost_rules) |> Enum.reverse() |> Macro.escape()
    hidden = get.(:roost_hidden) |> Enum.reverse() |> Macro.escape()
    fields = get.(:roost_fields) |> Enum.reverse() |> Macro.escape()
    descriptions = get.(:roost_descriptions) |> Enum.reverse()
    indexes = get.(:roost_indexes) |> Enum.reverse() |> Macro.escape()
    masked = Keyword.keys(get.(:roost_hidden))
    twice = Enum.uniq(masked -- Enum.uniq(masked))

    if twice != [],
      do: raise(ArgumentError, "#{inspect(env.module)} hides #{inspect(twice)} twice; write one condition")

    quote do
      @doc false
      def __roost__(:derives), do: unquote(derives)
      def __roost__(:rules), do: unquote(rules)
      def __roost__(:hidden), do: unquote(hidden)
      def __roost__(:tenant), do: unquote(get.(:roost_tenant))
      def __roost__(:constraints), do: unquote(fields)
      def __roost__(:descriptions), do: unquote(descriptions)
      def __roost__(:indexes), do: unquote(indexes)
    end
  end

  @doc false
  def __after_verify__(module), do: Roost.Verify.schema!(module)

  @doc "True when `module` is a Roost schema."
  def schema?(module),
    do:
      is_atom(module) and Code.ensure_loaded?(module) and function_exported?(module, :__roost__, 1) and
        function_exported?(module, :__schema__, 1)

  @doc false
  def primary_key!(schema, operation) do
    case schema.__schema__(:primary_key) do
      [key] -> key
      _ -> raise ArgumentError, "#{operation} needs one primary key on #{inspect(schema)}"
    end
  end

  @doc false
  # A create names its row by the whole key; a write on a row that is there takes one value.
  def keys!(schema, operation) do
    case schema.__schema__(:primary_key) do
      [] -> raise ArgumentError, "#{operation} needs a primary key on #{inspect(schema)}"
      keys -> keys
    end
  end

  @doc false
  # What names a row: the value of its key, or a map when the key has several columns.
  def id(schema, row) do
    case schema.__schema__(:primary_key) do
      [key] -> Map.fetch!(row, key)
      keys -> Map.new(keys, &{&1, Map.fetch!(row, &1)})
    end
  end

  @doc "The constraints declared on `field`, as a keyword list."
  def constraints(schema, field), do: schema.__roost__(:constraints) |> List.keyfind(field, 0, {field, []}) |> elem(1)

  @doc false
  # A column a `:create` or an `:update` may write, with its type. Every field named by accept: or
  # set: is asked about here, and so is every field a changeset function writes in an update.
  def written!(schema, field, kind, where) do
    type = column!(schema, field, where)
    refuse = fn why -> raise ArgumentError, "#{where} #{inspect(schema)}.#{field} #{why}" end

    cond do
      field == schema.__roost__(:tenant) ->
        refuse.("is the tenant field, which comes from the scope")

      kind == :update and field in schema.__schema__(:primary_key) ->
        refuse.("is the primary key, which an update cannot change")

      kind == :update and field in elem(schema.__schema__(:updatable_fields), 1) ->
        refuse.("is not writable in an update (writable: on the field)")

      kind == :create and field in elem(schema.__schema__(:insertable_fields), 1) ->
        refuse.("is not writable (writable: :never on the field)")

      true ->
        type
    end
  end

  @doc false
  # A column whose value can be cast from input or looked up by.
  def scalar!(schema, field, where) do
    type = column!(schema, field, where)

    if field in schema.__schema__(:embeds),
      do:
        raise(
          ArgumentError,
          "#{where} #{inspect(schema)}.#{field} is an embed, which is neither cast from input nor looked up by"
        ),
      else: type
  end

  @doc false
  def column!(schema, field, where),
    do: schema.__schema__(:type, field) || raise(ArgumentError, "#{where} #{inspect(schema)} has no field #{field}")

  @doc false
  # A column used in SQL need not be selected. A consumer of the struct would
  # silently get its default in place of the stored value.
  def query_field!(schema, field, where) do
    if field not in schema.__schema__(:query_fields) and schema.__schema__(:type, field) != nil,
      do: raise(ArgumentError, "#{where} needs #{inspect(schema)}.#{field} on the row, but it has load_in_query: false")
  end

  @doc false
  # The schema a relationship ends at; a `through` is followed to its last step.
  def related(schema, rel) do
    case schema.__schema__(:association, rel) do
      nil -> nil
      %Ecto.Association.HasThrough{through: path} -> Enum.reduce(path, schema, &(&2 && related(&2, &1)))
      %{related: related} -> related
    end
  end

  @doc false
  # The schema `load:` reads a relationship from.
  def loaded!(schema, rel) do
    case schema.__schema__(:association, rel) do
      nil ->
        raise ArgumentError, "#{inspect(schema)} has no field or relationship #{rel}"

      %Ecto.Association.HasThrough{through: path} ->
        raise ArgumentError, "#{inspect(schema)}.#{rel} goes through #{inspect(path)}; load those relationships, nested"

      %{queryable: {table, _}} ->
        raise ArgumentError, "#{inspect(schema)}.#{rel} #{other_table(table)}"

      # Ecto reads the join table itself, past the rules, the masks and the tenant of its schema. A
      # table given by its name has none that Roost could know of.
      %Ecto.Association.ManyToMany{join_through: join, related: related} ->
        if is_atom(join) and Roost.Strict.protected?(join),
          do:
            raise(
              ArgumentError,
              "#{inspect(schema)}.#{rel} goes through #{inspect(join)}, whose rules a load would skip; " <>
                "declare a relationship to it and load through that, nested"
            )

        related

      %{related: related, owner_key: owner, related_key: key} ->
        Roost.Check.join!(schema.__schema__(:type, owner), related.__schema__(:type, key), "#{inspect(schema)}.#{rel}")
        related
    end
  end

  defp other_table(table), do: "reads the table #{inspect(table)}, and Roost reads a schema from its own"

  @doc false
  # A relationship an expression can follow: `:one` for a dotted path, any for `exists` and the
  # aggregates. Both the compiler and the compile-time checks ask here.
  def relationship(schema, rel, cardinality \\ :any) do
    where = "#{inspect(schema)}.#{rel}"

    case schema.__schema__(:association, rel) do
      nil ->
        {:error, "#{inspect(schema)} has no relationship #{rel}"}

      %kind{} when kind in [Ecto.Association.ManyToMany, Ecto.Association.HasThrough] ->
        {:error, "#{where} goes through another table; an expression follows belongs_to, has_one and has_many"}

      %{where: [_ | _]} ->
        {:error, "#{where} has its own where:, which an expression would ignore; write the condition in the expression"}

      %{queryable: {table, _}} ->
        {:error, "#{where} #{other_table(table)}"}

      %{cardinality: :many} when cardinality == :one ->
        {:error, "#{where} is many rows; use exists, count or another aggregate"}

      assoc ->
        {:ok, assoc}
    end
  end

  @doc "The definition of a derived field, or nil."
  def derived(schema, name), do: Enum.find(schema.__roost__(:derives), &(&1.name == name))

  @doc false
  def derive_args!(%{args: []}, [], _where), do: %{}

  def derive_args!(d, given, where) do
    unless Keyword.keyword?(given), do: raise(ArgumentError, "#{where}: #{d.name} takes keyword arguments")
    unknown = Keyword.keys(given) -- Keyword.keys(d.args)
    if unknown != [], do: raise(ArgumentError, "#{where}: #{d.name} has no arguments #{inspect(unknown)}")
    Roost.Args.cast!(d.args, given, "#{where}: #{d.name}")
  end
end
