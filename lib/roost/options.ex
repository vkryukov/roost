defmodule Roost.Options do
  @moduledoc """
  Which options each declaration and each kernel call takes: the one table, and the checks made from
  it. An option that is not in it, looks wrong, or would do nothing is refused.

  The table in the documentation of `Roost.Domain` is printed from this one.
  """

  alias Roost.Schema

  # The forms a declaration can have. Four of them are told apart by an option: a read by `by:`, a
  # delete by `set:`.
  @forms [
    list: "`read`",
    one: "`read`, `by:`",
    create: "`create`",
    update: "`update`",
    transition: "`transition`",
    soft_delete: "`delete`, `set:`",
    delete: "`delete`",
    custom: "`defoperation`",
    custom_write: "`defoperation`, `on:`"
  ]

  @errors {:one_of, [:readable, :opaque, :detailed]}
  @puts [:update, :transition, :soft_delete]
  @on_rows @puts ++ [:delete, :custom_write]

  # {option, what it looks like, the forms that take it}
  @table [
    {:by, :name, [:one]},
    {:from, :states, [:transition]},
    {:to, :any, [:transition]},
    {:on, :name, [:custom_write]},
    {:kind, {:one_of, [:update, :delete]}, [:custom_write]},
    {:allow, :any, [:custom, :custom_write]},
    {:accept, :names, [:create | @puts]},
    {:changeset, {:function, 2}, [:create | @puts]},
    {:validate, {:function, 1}, [:create, :delete | @puts]},
    {:args, :arguments, [:list, :one, :create, :custom | @on_rows]},
    {:where, :conditions, [:list, :one, :create | @on_rows]},
    {:set, :values, [:create | @puts]},
    {:ensure, :condition, [:create | @puts]},
    {:conflict, :names, [:create]},
    {:replace, :replaced, [:create]},
    {:target, {:one_of, [:one, :many, :any]}, @on_rows},
    {:errors, @errors, @on_rows},
    {:ability, :ability, [:list, :one, :create | @on_rows]},
    {:load, :loads, [:list, :one, :create, :custom, :custom_write | @puts]},
    {:order_by, :order, [:list]},
    {:limit, :count, [:list]},
    {:returns, :any, [:create, :custom, :custom_write]},
    {:transaction, {:one_of, [false]}, [:custom]},
    {:description, :text, Keyword.keys(@forms)}
  ]

  @required [one: [:by], transition: [:from, :to], custom: [:allow], custom_write: [:on, :allow]]

  # Two options of which one would be ignored.
  @apart [
    {:accept, :changeset,
     "changeset: builds the changeset in place of accept:, so accept: would be ignored; " <>
       "cast the fields in the changeset function"}
  ]

  # Why a form refuses an option that a reader may expect it to take.
  @hard_delete "has no row to act on after a hard delete; put a condition in where:"
  @one_row "one row by its key has no order and no limit"
  @why %{
    {:delete, :ensure} => @hard_delete,
    {:delete, :accept} => @hard_delete,
    {:delete, :changeset} => @hard_delete,
    {:one, :order_by} => @one_row,
    {:one, :limit} => @one_row,
    {:custom, :run} => "defoperation already has a body",
    {:custom_write, :run} => "defoperation already has a body",
    {:custom_write, :transaction} => "a write on a row undoes itself when it fails, so it needs the transaction"
  }

  # What a call takes at run time: the kernel's functions, and a domain's reads.
  @read [:where, :order_by, :load, :only, :lock, :limit, :offset]
  @calls %{
    read: {"read", @read},
    paged_read: {"read", [:page | @read]},
    key_read: {"read by key", [:where, :load, :only, :lock]},
    query: {"query", [:where, :load, :lock]},
    page: {"page:", [:limit, :after]},
    update: {"update", [:where, :set, :ensure, :args, :errors]},
    delete: {"delete", [:where, :args, :errors]},
    insert: {"insert", [:ensure, :args]}
  }

  # What only: asks in place of fields.
  @questions [:count, :any?, :query]

  @directions [:asc, :asc_nulls_first, :asc_nulls_last, :desc, :desc_nulls_first, :desc_nulls_last]

  @doc "The options a form of declaration takes."
  def of(form), do: for({option, _, forms} <- @table, form in forms, do: option)

  @doc "Whether two options can stand in one declaration of this form."
  def together?(form, a, b) do
    given = of(form)
    a in given and b in given and not Enum.any?(@apart, fn {x, y, _} -> [a, b] in [[x, y], [y, x]] end)
  end

  @doc "The form of a declaration, from its kind and its options."
  def form(:read, opts), do: if(Keyword.has_key?(opts, :by), do: :one, else: :list)
  def form(:delete, opts), do: if(Keyword.has_key?(opts, :set), do: :soft_delete, else: :delete)
  def form(kind, _opts), do: kind

  # --------------------------------------------------------------- declarations

  @doc """
  Refuses a declaration whose options are not the form's, look wrong or would do nothing. `written` are
  the fields the form writes by itself, as a transition does. Returns the names of arguments
  used in expressions so the call can check their values.
  """
  def declaration!(form, label, opts, written \\ []) do
    names!(form, label, opts)
    for {option, shape, _} <- @table, Keyword.has_key?(opts, option), do: shape!(shape, option, opts[option], label)

    for {a, b, why} <- @apart, given?(opts, a) and given?(opts, b), do: refuse(label, why)

    writes!(form, label, opts, written)
    inputs!(form, label, opts)
  end

  @doc "The part that needs only the names, so a macro can ask before anything is evaluated."
  def names!(form, label, opts) do
    once!(opts, label)
    keys = Keyword.keys(opts)
    unknown = keys -- of(form)
    why = Enum.find_value(unknown, &if(why = @why[{form, &1}], do: "#{&1}: #{why}"))
    if unknown != [], do: refuse(label, why || "unknown options #{inspect(unknown)}; it takes #{inspect(of(form))}")

    missing = Keyword.get(@required, form, []) -- keys
    if missing != [], do: refuse(label, "needs #{Enum.map_join(missing, " and ", &"#{&1}:")}")
  end

  # A write says what it writes and accepts, with each name used once.
  defp writes!(form, label, opts, written) do
    if form == :create and not Keyword.has_key?(opts, :accept) and not Keyword.has_key?(opts, :changeset),
      do: refuse(label, "needs accept: or changeset:, or its input would be ignored; accept: [] takes none")

    if form == :update and not Enum.any?([:set, :accept, :changeset], &given?(opts, &1)),
      do: refuse(label, "needs set:, accept: or changeset:, or it would write nothing")

    if form == :soft_delete and not given?(opts, :set),
      do: refuse(label, "set: [] would delete nothing; omit set: for a hard delete")

    if form == :create, do: conflict!(label, opts)
    accept = opts[:accept] || []
    fields = written ++ Keyword.keys(opts[:set] || []) ++ accept
    twice = duplicates(fields)
    if twice != [], do: refuse(label, "#{inspect(twice)} would be written twice by set:, accept: or to:")

    both = for name <- Keyword.keys(opts[:args] || []), name in accept, do: name
    if both != [], do: refuse(label, "#{inspect(both)} are given in both accept: and args:")
  end

  # What a create does about a row that is there already.
  defp conflict!(label, opts) do
    {conflict, replace} = {opts[:conflict], opts[:replace]}

    if Keyword.has_key?(opts, :returns) do
      if opts[:returns] != :outcome, do: refuse(label, "a create only takes returns: :outcome")
      if conflict == nil, do: refuse(label, "returns: :outcome needs conflict:")

      if replace != nil and not given?(opts, :where),
        do: refuse(label, "returns: :outcome with replace: needs where:, or every success writes a row")
    end

    if conflict == [], do: refuse(label, "conflict: names the fields of a unique value")
    if replace != nil and conflict == nil, do: refuse(label, "replace: needs conflict:, which says which row is meant")
    if replace == [], do: refuse(label, "replace: [] replaces nothing; without replace: the row is kept as it is")

    if given?(opts, :where) and replace == nil,
      do: refuse(label, "where: says when the row that is there is replaced, so it needs replace:")

    fields = for entry <- replace || [], do: if(is_atom(entry), do: entry, else: elem(entry, 0))
    twice = duplicates(fields)
    if twice != [], do: refuse(label, "#{inspect(twice)} would be written twice by replace:")

    both = for f <- fields, f in conflict, do: f
    if both != [], do: refuse(label, "#{inspect(both)} in replace: are the same in both rows, as conflict: says")

    # What is taken from the new row has to be in it.
    read = Enum.filter(replace || [], &is_atom/1) ++ Enum.flat_map(expressions(opts), &Roost.Expr.news/1)
    has = (opts[:accept] || []) ++ Keyword.keys(opts[:set] || [])
    lost = if opts[:changeset], do: [], else: Enum.uniq((conflict || []) ++ read) -- has

    if lost != [],
      do: refuse(label, "#{inspect(lost)} in conflict: or replace: are not in accept: or set:, so they have no value")
  end

  # Options that only matter beside another.
  defp inputs!(form, label, opts) do
    if opts[:target] == :many and Keyword.has_key?(opts, :errors),
      do:
        refuse(label, "errors: says what one row answers, and target: :many never names one; a list answers :not_found")

    used = expression_args(opts)
    fields? = form == :create or given?(opts, :accept) or given?(opts, :changeset)
    validates_args? = given?(opts, :validate) and not fields?

    if validates_args? and not given?(opts, :args),
      do: refuse(label, "validate: has nothing to look at without accept:, changeset: or args:")

    # A body or an argument validator can read inputs outside an expression.
    unused = Keyword.keys(opts[:args] || []) -- used

    if unused != [] and form not in [:custom, :custom_write] and not validates_args?,
      do:
        refuse(
          label,
          "nothing reads the arguments #{inspect(unused)}; read them as arg.name in an operation expression"
        )

    used
  end

  defp expression_args(opts) do
    [opts[:ensure], opts[:to] | Keyword.values(opts[:set] || []) ++ expressions(opts)]
    |> Enum.flat_map(&Roost.Expr.args/1)
    |> Enum.uniq()
  end

  defp expressions(opts), do: List.wrap(opts[:where]) ++ for({_field, e} <- opts[:replace] || [], do: e)

  defp given?(opts, option), do: opts[option] not in [nil, []]

  # --------------------------------------------------------------------- shapes

  defp shape!(shape, option, value, label) do
    case shape do
      :condition ->
        if value != nil, do: condition!(value, "#{label}: #{option}")

      # A list means the `and` of its elements.
      :conditions ->
        for e <- List.wrap(value), do: condition!(e, "#{label}: #{option}")

      :ability ->
        ability!(value, label)

      _ ->
        unless fits?(shape, value), do: refuse(label, "#{option}: #{takes(shape)}, got #{inspect(value)}")
    end
  end

  defp condition!(e, label) do
    unless Roost.Expr.expression?(e), do: refuse(label, "expected an expression, got #{inspect(e)}")
  end

  defp ability!(name, label) when name in [:read, :all],
    do: refuse(label, "ability: #{inspect(name)} is reserved; name the ability this operation needs")

  defp ability!(name, label),
    do: unless(fits?(:name, name), do: refuse(label, "ability: expects an atom, got #{inspect(name)}"))

  @doc false
  def write!(kind, ability, opts, target \\ nil) do
    call!(kind, opts, target)
    ability!(ability, kind)
  end

  defp fits?(:any, _), do: true
  defp fits?(:text, v), do: is_binary(v) and String.trim(v) != ""
  defp fits?(:name, v), do: is_atom(v) and v not in [nil, true, false]
  defp fits?(:names, v), do: is_list(v) and Enum.all?(v, &fits?(:name, &1))
  defp fits?(:count, v), do: v == nil or (is_integer(v) and v >= 0)
  defp fits?(:values, v), do: Keyword.keyword?(v)

  defp fits?(:replaced, v),
    do: is_list(v) and Enum.all?(v, &(fits?(:name, &1) or (match?({_, _}, &1) and fits?(:name, elem(&1, 0)))))

  defp fits?(:arguments, v), do: Keyword.keyword?(v) and duplicates(Keyword.keys(v)) == []
  defp fits?(:states, v), do: v not in [nil, []]
  defp fits?({:one_of, allowed}, v), do: v in allowed
  defp fits?({:function, arity}, v), do: is_function(v, arity)

  defp fits?(:loads, v) do
    v
    |> List.wrap()
    |> Enum.all?(fn
      {name, _} -> fits?(:name, name)
      name -> fits?(:name, name)
    end)
  end

  defp fits?(:order, v) do
    v
    |> List.wrap()
    |> Enum.all?(fn
      {dir, by} -> dir in @directions and (fits?(:name, by) or Roost.Expr.expression?(by))
      name -> fits?(:name, name)
    end)
  end

  defp takes(:text), do: "takes a sentence or more of text"
  defp takes(:name), do: "takes a name"
  defp takes(:names), do: "takes a list of fields"
  defp takes(:count), do: "takes a number of rows"
  defp takes(:values), do: "takes a list of field: value"
  defp takes(:replaced), do: "takes a list of fields, or of field: expression"
  defp takes(:arguments), do: "takes a list of name: type, each name once"
  defp takes(:states), do: "takes a state or a list of them"
  defp takes(:loads), do: "takes derived fields and relationships, as names or name: options"
  defp takes(:order), do: "takes field names and dir: expression, where dir is one of #{inspect(@directions)}"

  defp takes({:one_of, [only]}), do: "can only be #{inspect(only)}; leave it out otherwise"

  defp takes({:one_of, allowed}) do
    {rest, [last]} = allowed |> Enum.map(&inspect/1) |> Enum.split(-1)
    "must be #{Enum.join(rest, ", ")} or #{last}"
  end

  defp takes({:function, arity}), do: "takes a function of arity #{arity}"

  # ---------------------------------------------------------------------- calls

  @doc "Refuses unknown and duplicate options and checks an explicit error mode against the target."
  def call!(call, opts, target \\ nil) do
    {name, allowed} = Map.fetch!(@calls, call)
    unknown = Enum.reject(Keyword.keys(opts), &(&1 in allowed))

    if unknown != [],
      do: raise(ArgumentError, "unknown #{name} options #{inspect(unknown)}; it takes #{inspect(allowed)}")

    once!(opts, "#{name} options")

    for key <- [:limit, :offset], Keyword.has_key?(opts, key), call != :page, do: shape!(:count, key, opts[key], name)

    if Keyword.has_key?(opts, :errors) do
      shape!(@errors, :errors, opts[:errors], name)
      if is_list(target) or is_struct(target, Roost.Query), do: refuse(name, "errors: applies only to one row")
    end

    if Keyword.has_key?(opts, :only), do: only!(call, name, opts)
    if call != :query and Keyword.has_key?(opts, :lock), do: lock!(name, opts)
  end

  # Loads and pages are further statements, on rows that are not locked.
  defp lock!(name, opts) do
    unless opts[:lock] in [true, :skip_locked],
      do: refuse(name, "lock: takes true or :skip_locked, got #{inspect(opts[:lock])}")

    for other <- [:load, :page], opts[other] not in [nil, []], do: refuse(name, "lock: does not go with #{other}:")
    if opts[:only] in @questions, do: refuse(name, "only: #{inspect(opts[:only])} gives no rows to lock")
  end

  # An answer in place of rows. What it leaves no room for is refused, as an option that would do nothing.
  defp only!(call, name, opts) do
    only = opts[:only]

    unless fits?(:name, only) or (fits?(:names, only) and only != []),
      do: refuse(name, "only: takes :count, :any?, :query, a field or a list of fields, got #{inspect(only)}")

    for other <- [:load, :page],
        not (other == :load and only == :query),
        opts[other] not in [nil, []],
        do: refuse(name, "#{other}: gives rows, and only: #{inspect(only)} answers without them")

    if only in @questions and call == :key_read,
      do: refuse(name, "only: #{inspect(only)} is a question about a list; one row takes a field or a list of fields")

    if opts[:order_by] not in [nil, []] and not ordered?(opts),
      do: refuse(name, "order_by: makes no difference to only: #{inspect(only)}")
  end

  @doc false
  # A page chooses its own size. Only keep a default order when it can
  # affect the answer, including which rows fall inside a sealed query.
  def read_defaults(opts, op) do
    # Check duplicates before a merge can erase them. All other checks
    # belong to the read that gets the combined options.
    once!(opts, "read options")
    opts = if op.limit && !opts[:page] && is_nil(opts[:limit]), do: Keyword.put(opts, :limit, op.limit), else: opts

    if op.order_by && opts[:order_by] in [nil, []] && ordered?(opts),
      do: Keyword.put(opts, :order_by, op.order_by),
      else: opts
  end

  defp ordered?(opts) do
    case opts[:only] do
      :query -> opts[:limit] != nil or opts[:offset] != nil
      question when question in [:count, :any?] -> false
      _ -> true
    end
  end

  @doc "What `only:` asks of a schema: `:count`, `:any?`, `:query`, `{:one, field}` or `{:fields, fields}`."
  def asked(_schema, only) when only in @questions, do: only

  def asked(schema, only) do
    for f <- List.wrap(only) do
      case Schema.derived(schema, f) do
        %{with: fun} when fun != nil ->
          refuse("read", "only: #{f} is computed in Elixir from other fields; read the rows")

        nil ->
          schema.__schema__(:type, f) || refuse("read", "only: #{inspect(schema)} has no field #{f}")

        _ ->
          :ok
      end
    end

    if is_list(only), do: {:fields, only}, else: {:one, only}
  end

  @doc "Only the first of two `where:`s or `when:`s would be read, and the other guard dropped."
  def once!(opts, label) do
    twice = duplicates(Keyword.keys(opts))
    if twice != [], do: refuse(label, "#{inspect(twice)} are given twice")
  end

  defp duplicates(names), do: Enum.uniq(names -- Enum.uniq(names))

  defp refuse(label, why), do: raise(ArgumentError, "#{label}: #{why}")

  # -------------------------------------------------------------- documentation

  @doc false
  # The table as Markdown, one row an option.
  def markdown do
    head = for {_, name} <- @forms, do: " #{name} |"

    rows =
      for {option, _, forms} <- @table do
        cells =
          for {form, _} <- @forms do
            cond do
              option in Keyword.get(@required, form, []) -> " needed |"
              form in forms -> " yes |"
              true -> "  |"
            end
          end

        "| `#{option}:` |#{cells}"
      end

    Enum.join(["| |#{head}", "|---|#{Enum.map(@forms, fn _ -> "---|" end)}" | rows], "\n")
  end
end
