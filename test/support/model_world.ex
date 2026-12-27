defmodule Roost.Test.Model.Clock do
  @moduledoc "The time `timestamps()` writes in an item: always the same, so the model can foresee it."
  def tick, do: ~U[2030-01-01 00:00:00Z]
end

defmodule Roost.Test.Model.Group do
  use Roost.Schema, tenant: :tenant_id

  schema "model_groups" do
    field(:tenant_id, :integer)
    field(:name, :string)
    field(:level, :integer)
    field(:open, :boolean)
    has_many(:parents, Roost.Test.Model.Parent, foreign_key: :group_id)

    derive :quiet?, :boolean, is_nil(level) or level < 0
    derive :sign, :string, coalesce(name, "none")
  end

  permit :read, actor.admin or open
  # For some callers who is asking decides all there is to see, the mask included.
  permit :read, actor.level > 1
  permit [:add_group, :change_group], open or name == "b"
  hide :level, unless: actor.admin
end

defmodule Roost.Test.Model.Parent do
  use Roost.Schema, tenant: :tenant_id

  schema "model_parents" do
    field(:tenant_id, :integer)
    field(:name, :string)
    field(:score, :integer)
    field(:open, :boolean)
    belongs_to(:group, Roost.Test.Model.Group)
    # The masking property compares two complete loads, including the child order.
    has_many(:items, Roost.Test.Model.Item, foreign_key: :parent_id, preload_order: [:id])

    has_many(:children, Roost.Test.Model.Item, foreign_key: :parent_id)

    derive :weights, :integer, sum(items.weight)
    derive :distinct_secrets, :integer, count_distinct(items.secret)
    derive :states, :integer, count_distinct(items.state, kept?)
    derive :names, :integer, count_distinct(items.s)
    derive :owners, :integer, count_distinct(items.parent_id)
    derive :title, :string, coalesce(name, "none")
    derive :size, :integer, count(items)
    derive :top, :integer, max(items.n)
    derive :busy?, :boolean, count(items, b) >= 2
    derive :closed?, :boolean, is_nil(open) or open == false
    derive :secrets, :integer, sum(items.secret)
    derive :best, :integer, max(items.secret, kept?)
    derive :least, :decimal, min(items.d)
    derive :latest, :utc_datetime_usec, max(items.at_us, n > 0)
    derive :under, :string, group.sign <> name
    derive :first_day, :date, min(items.day)
    # Loaded and compared, but kept out of larger expressions: a third is not exact.
    derive :mean, :float, avg(items.n)
    derive :mean_d, :float, avg(items.d, b)
  end

  permit :read, actor.admin
  permit :read, open
  permit [:rename_parent, :shut_parents], open or name == "b"
  hide :score, unless: actor.admin or name == "a"
end

defmodule Roost.Test.Model.Item do
  use Roost.Schema, tenant: :tenant_id

  schema "model_items" do
    field(:tenant_id, :integer)
    field(:n, :integer, default: 1, required: true, max: 50)
    field(:x, :float)
    field(:d, :decimal)
    field(:s, :string, max_length: 3)
    field(:b, :boolean)
    field(:st, Ecto.Enum, values: [:new, :live, :gone], default: :new)
    field(:at, :utc_datetime)
    field(:at_us, :utc_datetime_usec)
    field(:naive, :naive_datetime)
    field(:naive_us, :naive_datetime_usec)
    field(:day, :date)
    field(:t, :time)
    field(:secret, :integer)
    field(:pin, :integer)
    field(:mood, Ecto.Enum, values: [:new, :live, :gone])
    # What the creates with conflict: find a row by.
    field(:code, :integer)
    field(:note, :string, default: "")
    belongs_to(:parent, Roost.Test.Model.Parent)
    timestamps(inserted_at: false, updated_at: :touched, autogenerate: {Roost.Test.Model.Clock, :tick, []})

    derive :late?, :boolean, at < ago(2, :hour)
    derive :weight, :integer, if(b, do: n, else: 0)
    derive :family, :string, coalesce(parent.name, "none") <> s
    derive :over?, :boolean, n >= arg.min, args: [min: [type: :integer, default: 1]]
    derive :kept?, :boolean, st != :gone
    derive :due, :utc_datetime, coalesce(ago(n, :hour), at)
    derive :total, :float, x + n * 2
    derive :seen, :utc_datetime_usec, coalesce(at_us, parent.latest)
    derive :since, :utc_datetime, ago(n, :hour)
    derive :local, :naive_datetime, if(b, do: naive)
    derive :calm?, :boolean, parent.group.quiet?
    derive :folded?, :boolean, not if(true, do: not parent.closed?, else: false)
    derive :state, :string, if(b, do: "on", else: "off")
    derive :plain, :string, lower(s)
    derive :rate, :float, coalesce(n / secret, 0)
  end

  unique :code

  permit :all, actor.admin
  permit :read, actor.level >= n
  permit :read, parent.busy?
  # A rule reads the column its caller cannot.
  permit :read, pin == actor.level and not parent.group.quiet?
  permit :edit, b or parent_id == actor.parent_id
  permit :edit, not parent.closed?
  # The operations of Roost.Test.Model.Ops that do not share :edit.
  permit [:make, :make_tidy, :make_sound, :make_by_hand, :make_abroad, :make_set, :make_set_only], actor.level > 0 or b

  permit [
           :keep,
           :keep_hand,
           :put_in,
           :put_tidy,
           :put_hand,
           :tally,
           :put_when,
           :put_less,
           :put_hand_args,
           :keep_args,
           :make_args,
           :make_set_args,
           :keep_set
         ],
         n > 0 or b

  permit [:bump, :swap, :stamp, :sink, :finish, :revive], actor.level >= 0 or b

  permit [:edit_text, :edit_hand, :edit_tidy, :edit_sound, :edit_any, :edit_told, :edit_where, :put, :retouch],
         n > 0 or b

  permit [:drop, :drop_many, :drop_old, :drop_told, :drop_arg, :drop_tidy], kept? and n != 2
  permit [:hide, :hide_sound, :hide_edit, :hide_tidy, :hide_hand], kept? or b
  permit [:hide_arg, :hide_where, :hide_told, :hide_many], n > 0 or b
  forbid :all, st == :gone and not actor.admin
  hide :secret, unless: actor.admin or b
  hide :note, unless: actor.admin
  hide :pin, unless: actor.admin
  hide :mood, unless: actor.admin or b
end

defmodule Roost.Test.Model.Gen do
  @moduledoc """
  Generators for the property tests: worlds of rows, scopes, and expressions that are well typed.

  Values come from tiny pools, so that rows tie, comparisons land on their boundary and foreign
  keys point at missing rows and into another tenant. Numbers are halves, which every type holds
  exactly. Generate division too, including zero and missing denominators.
  String ordering follows database collation and is outside these comparisons.
  """
  import StreamData
  import ExUnitProperties, only: [gen: 2]
  alias Roost.Test.Model
  alias Roost.Test.Model.{Group, Item, Parent}

  @now ~U[2026-12-17 12:00:00Z]

  # ------------------------------------------------------------------ rows, scopes

  def world do
    gen all(
          groups <- list_of(group(), length: 3),
          parents <- list_of(parent(), length: 4),
          items <- list_of(tied(item()), min_length: 1, max_length: 8)
        ) do
      items = items |> number(Item) |> Enum.map_reduce([], &coded/2) |> elem(0)
      %{Group => number(groups, Group), Parent => number(parents, Parent), Item => items}
    end
  end

  # No two rows of a tenant have the same code; the later of two loses it.
  defp coded(row, seen) do
    key = {row.tenant_id, row.code}
    if key in seen, do: {%{row | code: nil}, seen}, else: {row, [key | seen]}
  end

  defp number(rows, schema),
    do: rows |> Enum.with_index(1) |> Enum.map(fn {r, id} -> struct(schema, Map.put(r, :id, id)) end)

  defp group do
    fixed_map(%{
      tenant_id: frequency([{4, constant(1)}, {1, constant(2)}]),
      name: maybe(string()),
      level: maybe(int()),
      open: maybe(boolean())
    })
  end

  defp parent do
    fixed_map(%{
      group_id: maybe(integer(1..4)),
      tenant_id: frequency([{4, constant(1)}, {1, constant(2)}]),
      name: maybe(string()),
      score: maybe(int()),
      open: maybe(boolean())
    })
  end

  # In half of the rows the two precisions of an instant hold the same second, with a fraction or
  # without one. Left to chance that is rare, and it is the case they can disagree on.
  defp tied(item) do
    gen all(row <- item, tie <- boolean(), us <- member_of([0, 500_000])) do
      if tie, do: %{row | at_us: finer(row.at, us), naive_us: finer(row.naive, us)}, else: row
    end
  end

  defp finer(nil, _us), do: nil
  defp finer(t, us), do: %{t | microsecond: {us, 6}}

  defp item do
    fixed_map(%{
      tenant_id: frequency([{6, constant(1)}, {1, constant(2)}]),
      parent_id: maybe(integer(1..5)),
      n: maybe(int()),
      x: maybe(half()),
      d: maybe(map(half(), &Decimal.from_float/1)),
      s: maybe(string()),
      b: maybe(boolean()),
      st: maybe(status()),
      at: maybe(instant([0])),
      at_us: maybe(map(instant([0, 500_000]), &usec/1)),
      naive: maybe(map(instant([0]), &DateTime.to_naive/1)),
      naive_us: maybe(map(instant([0, 500_000]), &(&1 |> usec() |> DateTime.to_naive()))),
      day: maybe(day()),
      t: maybe(map(instant([0]), &DateTime.to_time/1)),
      secret: maybe(int()),
      pin: maybe(int()),
      mood: maybe(status()),
      code: maybe(int()),
      note: maybe(string()),
      touched: maybe(instant([0]))
    })
  end

  # Form input alongside its meaning. The oracle never calls the library's caster.
  def read_inputs do
    gen all(
          floor <- maybe(int()),
          omit <- maybe(int()),
          ids <- maybe(list_of(integer(1..8), max_length: 6))
        ) do
      raw = if floor, do: %{"floor" => to_string(floor)}, else: %{}
      raw = if omit, do: Map.put(raw, "omit", to_string(omit)), else: raw
      raw = if ids, do: Map.put(raw, "ids", Enum.map(ids, &to_string/1)), else: raw
      {raw, %{floor: floor || 0, omit: omit, ids: ids}}
    end
  end

  def scope do
    gen all(
          admin <- boolean(),
          level <- maybe(int()),
          parent_id <- maybe(integer(1..5)),
          ints <- maybe(list_of(maybe(int()), max_length: 3)),
          # A nil before the others, which a list read only up to its first nil would lose.
          gap <- boolean()
        ) do
      ints = if gap and ints != nil, do: [nil | ints], else: ints
      actor = %{admin: admin, level: level, parent_id: parent_id, ints: ints}
      %{actor: actor, tenant: 1, now: @now}
    end
  end

  defp int, do: integer(-2..3)
  defp half, do: map(integer(-4..6), &(&1 / 2))
  defp string, do: member_of(["a", "b", "ab", "A", ""])
  defp status, do: member_of([:new, :live, :gone])
  defp day, do: map(integer(-2..1), &Date.add(~D[2026-12-17], &1))
  defp maybe(gen), do: frequency([{1, constant(nil)}, {4, gen}])

  defp instant(fractions) do
    gen all(hours <- integer(0..3), seconds <- member_of([-1, 0, 1]), us <- member_of(fractions)) do
      @now |> DateTime.add(-hours, :hour) |> DateTime.add(seconds) |> fraction(us)
    end
  end

  # ------------------------------------------------------------------------- calls

  @doc """
  One call of an operation of `domain`: the operation, its target and its input, each of the last two
  as the caller writes it and as `Roost.Test.Model.Call` reads it.

  Most targets are rows the scope may write, and most others rows it may not. Keys drawn at random
  mostly name nothing, and then every call is the same `:not_found`.
  """
  def call(domain, world, scope, names \\ nil) do
    gen all(
          op <- member_of(for op <- domain.__roost__(:operations), names == nil or op.name in names, do: op),
          {target, rows} <- target(op, world, scope),
          {input, given} <- input(op)
        ) do
      %{op: op, target: target, rows: rows, input: input, given: given}
    end
  end

  @doc """
  Several calls by two callers, the second sometimes of the other tenant, with transactions among
  them: the steps of `Roost.Test.Model.Script`. Targets are drawn from the rows there are at the start.
  """
  def script(domain, world) do
    gen all(
          a <- scope(),
          b <- scope(),
          tenant <- member_of([1, 1, 2]),
          step = step(domain, world, [a, %{b | tenant: tenant}], 2),
          steps <- list_of(step, min_length: 1, max_length: 4)
        ) do
      steps
    end
  end

  # Bracket each transaction with two distinguishable callbacks. A failed step
  # may prevent the second one from being registered, and neither may run.
  def callbacks(steps, depth \\ 0) do
    Enum.map(steps, fn
      {:transact, inner, ending} ->
        first = {:after_commit, {:first, depth}}
        last = {:after_commit, {:last, depth}}
        {:transact, [first | callbacks(inner, depth + 1)] ++ [last], ending}

      call ->
        call
    end)
  end

  @doc """
  Two or three calls by two callers, to run at the same time. Each writes one item that it names, or creates
  one; half the time all of them insert or update the row with one code, which none of them has seen.
  """
  def at_once(domain, world) do
    named? = fn {:call, _, %{op: op, rows: {kind, _}}} -> op.schema == Item and kind == :id end
    meets? = fn {:call, _, %{op: op}} -> op.kind == :create and op.conflict == [:code] end
    code = 1 + (world[Item] |> Enum.map(&(&1.code || 0)) |> Enum.max(fn -> 0 end))

    gen all(
          a <- scope(),
          b <- scope(),
          meet? <- boolean(),
          steps <- calls(domain, world, [a, b], named?, meets?, meet?)
        ) do
      if meet?, do: Enum.map(steps, &with_code(&1, code)), else: steps
    end
  end

  defp calls(domain, world, scopes, named?, meets?, meet?) do
    wanted? = if meet?, do: meets?, else: named?
    ops = for op <- domain.__roost__(:operations), op.kind == :create, op.conflict == [:code], do: op.name
    one = bind(member_of(scopes), fn s -> map(call(domain, world, s, if(meet?, do: ops)), &{:call, s, &1}) end)
    one |> filter(wanted?, 200) |> list_of(min_length: 2, max_length: 3)
  end

  defp with_code({:call, scope, call}, code) do
    input =
      case call.input do
        list when is_list(list) ->
          Keyword.put(list, :code, code)

        %{} = map ->
          if Enum.any?(map, &is_binary(elem(&1, 0))), do: Map.put(map, "code", code), else: Map.put(map, :code, code)
      end

    {:call, scope, %{call | input: input, given: Map.put(call.given, :code, {:ok, code})}}
  end

  defp step(domain, world, scopes, depth) do
    one = bind(member_of(scopes), fn s -> map(call(domain, world, s), &{:call, s, &1}) end)
    # Half of all calls fail, and then few transactions would ever commit.
    first = fn n, wanted? -> map(list_of(one, length: n), &Enum.find(&1, hd(&1), wanted?)) end
    # Invalid input is the one failure that undoes nothing by itself.
    calls = frequency([{8, first.(4, &succeeds?(world, &1))}, {2, one}, {3, first.(6, &invalid?/1)}])

    if depth == 0 do
      calls
    else
      inner = list_of(step(domain, world, scopes, depth - 1), max_length: 3)

      ending =
        frequency(
          [{6, constant(:ok)}, {4, constant(:with)}] ++ for(e <- [:mine, :raise, :rescued], do: {1, constant(e)})
        )

      frequency([{3, calls}, {2, map({inner, ending}, fn {steps, ending} -> {:transact, steps, ending} end)}])
    end
  end

  defp invalid?({:call, _scope, call}), do: :invalid in Map.values(call.given)

  defp succeeds?(world, {:call, scope, call}),
    do: match?({{:ok, _}, _, [_ | _]}, Model.Call.run(world, call.op, scope, call.rows, call.given, :new))

  defp target(%{kind: :create}, _world, _scope), do: constant({nil, {:id, :none}})

  # Mostly the shape the operation takes, now and then another.
  defp target(op, world, scope) do
    rows = world[op.schema]
    writable = for r <- rows, Model.allowed?(world, scope, op.schema, op.ability, r, {:lit, true}), do: r.id
    readable = world |> Model.read(scope, op.schema, {:lit, true}) |> Enum.map(& &1.id)

    good =
      good_key(op.schema, [
        {1, Enum.to_list(1..9)},
        {5, Enum.map(rows, & &1.id)},
        {if(op.errors == :detailed, do: 12, else: 5), readable -- writable},
        {12, writable}
      ])

    one = map(frequency([{16, good}, {1, bad_key(op.schema)}]), fn {v, id} -> {v, {:id, id}} end)

    many =
      map(list_of(frequency([{30, good}, {1, bad_key(op.schema)}]), max_length: 3), fn keys ->
        ids = Enum.map(keys, &elem(&1, 1))
        {Enum.map(keys, &elem(&1, 0)), {:ids, if(:none in ids, do: :none, else: ids)}}
      end)

    chosen =
      bind(filter_of(op), fn e ->
        member_of([{%Roost.Query{schema: op.schema, wheres: [e]}, {:where, e}}, {[where: e], {:where, e}}])
      end)

    case op.target do
      :one -> frequency([{30, one}, {1, many}, {1, chosen}])
      :many -> frequency([{15, many}, {15, chosen}, {1, one}])
      :any -> frequency([{10, one}, {10, many}, {10, chosen}])
    end
  end

  # A caller's filter may read the operation's arguments.
  defp filter_of(op) do
    # Now and then every row, or a write of many is rare.
    e = frequency([{3, condition(op.schema)}, {1, constant({:lit, true})}])
    with_arg = map(e, &op(:or, [&1, op(:==, [{:ref, [], :n}, {:arg, [:k]}])]))
    if op.schema == Item and Keyword.has_key?(op.args, :k), do: one_of([e, with_arg]), else: e
  end

  defp good_key(schema, pools) do
    id = frequency(for {weight, ids} <- pools, ids != [], do: {weight, member_of(ids)})

    map({id, member_of([:id, :text, :struct])}, fn
      {id, :id} -> {id, id}
      {id, :text} -> {Integer.to_string(id), id}
      {id, :struct} -> {struct(schema, id: id), id}
    end)
  end

  # A struct of another schema among them.
  defp bad_key(schema) do
    other = if schema == Group, do: Parent, else: Group
    map(member_of([nil, %{}, "x", {1, 2}, struct(other, id: 1)]), &{&1, :none})
  end

  defp input(op) do
    by_hand = if op.changeset, do: Roost.Test.Model.Checks.by_hand_fields(op.changeset), else: []
    columns = for f <- op.accept ++ by_hand, do: {f, op.schema.__schema__(:type, f)}
    fields = Enum.uniq_by(columns ++ for({f, s} <- op.args, do: {f, s.type}), &elem(&1, 0))

    given =
      for {f, type} <- fields, into: %{} do
        value = if Keyword.has_key?(columns, f), do: raw(type), else: raw_arg(type)
        {f, frequency([{1, constant(:left_out)}, {4, value}])}
      end

    gen all(given <- fixed_map(given), style <- member_of([:text, :atoms, :list]), extra <- boolean()) do
      given = for {f, {v, meaning}} <- given, into: %{}, do: {f, {v, meaning}}
      params = for {f, {v, _}} <- given, do: {f, v}
      # What an operation does not accept is ignored, the tenant above all.
      params = if extra, do: params ++ [tenant_id: 2, unknown: 1], else: params

      params =
        case style do
          :text -> Map.new(params, fn {f, v} -> {Atom.to_string(f), v} end)
          :atoms -> Map.new(params)
          :list -> params
        end

      {params, Map.new(given, fn {f, {_, meaning}} -> {f, meaning} end)}
    end
  end

  # These values cast successfully, then fail at the boundary of a typed expression.
  defp raw_arg(:integer) do
    too_large = Integer.pow(2, 63)
    frequency([{9, raw(:integer)}, {1, constant({Integer.to_string(too_large), {:ok, too_large}})}])
  end

  defp raw_arg(:string), do: frequency([{9, raw(:string)}, {1, constant({<<0>>, {:ok, <<0>>}})}])
  defp raw_arg(type), do: raw(type)

  # A value as a caller may send it, and what it is cast to.
  defp raw(type) do
    ok = fn gen -> map(gen, &{&1, {:ok, &1}}) end
    blank = map(member_of(["", "  "]), &{&1, :blank})
    none = constant({nil, {:ok, nil}})

    {good, written, bad} =
      case type do
        :integer ->
          {ok.(int()), map(int(), &{Integer.to_string(&1), {:ok, &1}}), ["x", 1.5]}

        :id ->
          {ok.(integer(1..5)), map(integer(1..5), &{Integer.to_string(&1), {:ok, &1}}), ["x"]}

        :string ->
          {ok.(member_of(["a", "b", "ab", "abc"])), ok.(constant("abcd")), [5]}

        :float ->
          {ok.(half()), map(half(), &{Float.to_string(&1), {:ok, &1}}), ["x"]}

        :boolean ->
          {ok.(boolean()), map(boolean(), &{Atom.to_string(&1), {:ok, &1}}), ["maybe"]}

        :utc_datetime ->
          {ok.(instant([0])), map(instant([500_000]), &{&1, {:ok, DateTime.truncate(&1, :second)}}), ["x"]}

        {:parameterized, _} ->
          {ok.(status()), map(status(), &{Atom.to_string(&1), {:ok, &1}}), ["zz"]}
      end

    big = if type == :integer, do: [{1, constant({99, {:ok, 99}})}], else: []
    frequency([{10, good}, {3, written}, {1, map(member_of(bad), &{&1, :invalid})}, {1, blank}, {1, none}] ++ big)
  end

  defp fraction(t, 0), do: t
  defp fraction(t, us), do: %{t | microsecond: {us, 6}}
  defp usec(%{microsecond: {us, _}} = t), do: %{t | microsecond: {us, 6}}

  # ------------------------------------------------------------------- expressions

  @columns %{
    Item => %{
      integer: [:n, :secret, :pin, :weight],
      number: [:x, :total, :rate],
      string: [:s, :note, :family, :state, :plain],
      status: [:st, :mood],
      instant: [:at, :due, :since],
      us: [:at_us, :seen],
      naive: [:naive, :local],
      naive_us: [:naive_us],
      date: [:day],
      time: [:t],
      boolean: [:b, :late?, :over?, :kept?, :calm?]
    },
    Parent => %{
      integer: [:score, :size, :top, :secrets, :best],
      number: [],
      string: [:name, :title, :under],
      status: [],
      instant: [],
      us: [:latest],
      naive_us: [],
      naive: [],
      date: [:first_day],
      time: [],
      boolean: [:open, :busy?, :closed?]
    },
    Group => %{
      integer: [:level],
      number: [],
      string: [:name, :sign],
      status: [],
      instant: [],
      us: [],
      naive_us: [],
      naive: [],
      date: [],
      time: [],
      boolean: [:open, :quiet?]
    }
  }
  # Two steps, so that the row in the middle can be the one that is missing or out of sight.
  @paths %{Item => [{[:parent], Parent}, {[:parent, :group], Group}], Parent => [{[:group], Group}], Group => []}
  @kinds [:integer, :number, :string, :status, :instant, :us, :naive, :naive_us, :date, :time, :boolean]
  @ordered [:integer, :number, :instant, :us, :naive, :naive_us, :date, :time]

  @doc "A condition over a row of `schema`."
  def condition(schema), do: sized(&expr(:boolean, schema, min(&1, 24)))

  @doc """
  One comparison of two simple values of a kind, or its negation. Large expressions rarely set two
  given columns side by side, and that is where types and precisions meet.
  """
  def comparison(schema) do
    gen all(
          kind <- member_of(@ordered ++ [:string, :status, :boolean]),
          e <- one_of([pair(kind, schema), among(kind, schema)]),
          negated <- boolean()
        ) do
      if negated, do: op(:not, [e]), else: e
    end
  end

  # A column on either side.
  defp pair(kind, schema) do
    ops = if kind in @ordered, do: one_of([equality(), ordering()]), else: equality(kind)
    sides = {ops, column(kind, schema), one_of([column(kind, schema), leaf(kind, schema)]), boolean()}
    map(sides, fn {o, a, b, turned} -> op(o, if(turned, do: [b, a], else: [a, b])) end)
  end

  defp among(:boolean, schema), do: pair(:boolean, schema)
  defp among(kind, schema), do: member(kind, fn kind -> one_of([column(kind, schema), leaf(kind, schema)]) end)

  defp column(kind, schema), do: member_of(for c <- @columns[schema][kind], do: {:ref, [], c})

  # Row-dependent atom branches require an enum context. Always put a typed
  # column in one arm. Other schemas have only literal status values.
  defp expr(:status, Item, size) when size >= 2 do
    one_of([
      leaf(:status, Item),
      map({expr(:boolean, Item, div(size, 2)), literal(:status)}, fn {c, v} ->
        op(:if, [c, {:ref, [], :st}, {:lit, v}])
      end)
    ])
  end

  defp expr(:status, schema, _), do: leaf(:status, schema)
  defp expr(kind, schema, size) when size < 2, do: leaf(kind, schema)

  defp expr(kind, schema, size) do
    half = div(size, 2)
    sub = &expr(&1, schema, half)

    branch =
      one_of([
        map({sub.(:boolean), sub.(kind), sub.(kind)}, fn {c, a, b} -> op(:if, [c, a, b]) end),
        map({sub.(kind), sub.(kind)}, fn {a, b} -> op(:coalesce, [a, b]) end)
      ])

    frequency([{2, leaf(kind, schema)}, {2, branch}] ++ compound(kind, schema, sub, half))
  end

  defp compound(:boolean, schema, sub, half) do
    operand = member_of(@kinds)

    [
      {6, map({member_of([:and, :or]), sub.(:boolean), sub.(:boolean)}, fn {o, a, b} -> op(o, [a, b]) end)},
      {4, map(sub.(:boolean), &op(:not, [&1]))},
      {4, bind(operand, fn k -> map({equality(k), sub.(k), sub.(k)}, fn {o, a, b} -> op(o, [a, b]) end) end)},
      {5,
       bind(member_of(@ordered), fn k ->
         map({ordering(), sub.(k), sub.(k)}, fn {o, a, b} -> op(o, [a, b]) end)
       end)},
      {2, bind(operand, fn k -> map(sub.(k), &op(:is_nil, [&1])) end)},
      {3, bind(member_of(@kinds -- [:boolean]), &member(&1, sub))}
    ] ++ exists(schema, half)
  end

  defp compound(:integer, schema, sub, half),
    do: [{2, arithmetic(sub.(:integer), sub.(:integer))}] ++ aggregate(:integer, schema, half)

  defp compound(:number, schema, sub, half) do
    any = one_of([sub.(:number), sub.(:integer)])

    [{3, arithmetic(any, any)}, {2, map({any, any}, fn {a, b} -> op(:/, [a, b]) end)}, {1, sub.(:integer)}] ++
      aggregate(:number, schema, half)
  end

  defp compound(:string, _schema, sub, _half),
    do: [
      {2, map({sub.(:string), sub.(:string)}, fn {a, b} -> op(:<>, [a, b]) end)},
      {1, map(sub.(:string), &op(:lower, [&1]))}
    ]

  defp compound(kind, schema, _sub, half) when kind in [:instant, :us, :naive, :naive_us, :date, :time],
    do: aggregate(kind, schema, half)

  defp equality, do: member_of([:==, :!=])
  # Text is compared by what it holds, too.
  defp equality(:string), do: member_of([:==, :!=, :contains, :contains])
  defp equality(_kind), do: equality()
  defp ordering, do: member_of([:<, :<=, :>, :>=])
  defp arithmetic(a, b), do: map({member_of([:+, :-, :*]), a, b}, fn {o, a, b} -> op(o, [a, b]) end)

  defp member(:integer, sub) do
    list = one_of([constant({:actor, [:ints]}), literal_list(:integer)])
    map({sub.(:integer), list}, fn {a, l} -> op(:in, [a, l]) end)
  end

  defp member(kind, sub), do: map({sub.(kind), literal_list(kind)}, fn {a, l} -> op(:in, [a, l]) end)

  defp literal_list(kind), do: map(list_of(literal(kind), max_length: 3), &{:lit, &1})

  defp exists(Parent, half), do: [{3, map(child_condition(half), &{:exists, :items, &1})}]
  defp exists(_schema, _half), do: []

  # A condition over an item of a parent, often one that compares the two.
  defp child_condition(size) do
    plain = expr(:boolean, Item, size)
    outer = fn kind -> map(expr(kind, Parent, div(size, 2)), &{:parent, &1}) end
    kinds = [:integer, :number, :string, :us, :date, :boolean]

    compared =
      gen all(
            kind <- member_of(kinds),
            o <- if(kind in @ordered, do: one_of([equality(), ordering()]), else: equality(kind)),
            a <- expr(kind, Item, div(size, 2)),
            b <- outer.(kind),
            turned <- boolean()
          ) do
        op(o, if(turned, do: [b, a], else: [a, b]))
      end

    joined =
      map({member_of([:and, :or]), plain, one_of([compared, outer.(:boolean)])}, fn {o, a, b} -> op(o, [a, b]) end)

    frequency([{3, plain}, {2, compared}, {2, joined}])
  end

  defp aggregate(kind, Parent, half) do
    {funs, fields} =
      case kind do
        :integer -> {[:count, :count_distinct, :sum, :min, :max], [:n, :secret, :pin, :weight]}
        :number -> {[:min, :max], [:x]}
        :instant -> {[:min, :max], [:at]}
        :us -> {[:min, :max], [:at_us]}
        :naive -> {[:min, :max], [:naive]}
        :naive_us -> {[:min, :max], [:naive_us]}
        :date -> {[:min, :max], [:day]}
        :time -> {[:min, :max], [:t]}
      end

    [
      {3,
       gen all(fun <- member_of(funs), field <- member_of(fields), c <- maybe(child_condition(half))) do
         {:agg, fun, :items, if(fun != :count, do: field), c}
       end}
    ]
  end

  defp aggregate(_kind, _schema, _half), do: []

  defp leaf(kind, schema) do
    own = for c <- @columns[schema][kind], do: {:ref, [], c}
    far = for {path, related} <- @paths[schema], c <- @columns[related][kind], do: {:ref, path, c}
    literal = map(literal(kind), &{:lit, &1})
    refs = if own ++ far == [], do: [], else: [{5, member_of(own ++ far)}]
    frequency(refs ++ [{2, literal}] ++ facts(kind, schema))
  end

  defp facts(:integer, _), do: [{1, constant({:actor, [:level]})}]

  defp facts(:boolean, schema) do
    call = if schema == Item, do: [{1, map(int(), &{:call, :over?, [min: &1]})}], else: []
    [{1, constant({:actor, [:admin]})}] ++ call
  end

  defp facts(:instant, schema) do
    # By a column the database subtracts, by a literal Elixir does, in every unit.
    column = member_of(for c <- @columns[schema].integer, do: {:ref, [], c})
    any = ~w(year month week day hour minute second)a
    ago = fn count, units -> map({count, member_of(units)}, fn {n, unit} -> op(:ago, [n, unit]) end) end

    [
      {1, constant(op(:now, []))},
      {1, ago.(column, [:week, :day, :hour, :minute, :second])},
      {1, ago.(map(integer(-1..3), &{:lit, &1}), any)}
    ]
  end

  defp facts(_, _), do: []

  defp literal(:integer), do: int()
  defp literal(:number), do: one_of([int(), half()])
  defp literal(:string), do: string()
  defp literal(:status), do: status()
  defp literal(:boolean), do: boolean()
  defp literal(:instant), do: instant([0])
  defp literal(:us), do: map(instant([0, 500_000]), &usec/1)
  defp literal(:naive_us), do: map(literal(:us), &DateTime.to_naive/1)
  defp literal(:naive), do: map(instant([0]), &DateTime.to_naive/1)
  defp literal(:date), do: day()
  defp literal(:time), do: map(instant([0]), &DateTime.to_time/1)

  # Construct a contradiction independently of the checker, then hide it at
  # different depths, including in a branch that cannot be reached at run time.
  def invalid do
    atom_branch = op(:if, [{:ref, [], :b}, {:lit, :open}, {:lit, :closed}])
    empty_membership = map(member_of([{:ref, [], :d}, atom_branch]), &op(:in, [&1, {:lit, []}]))
    invalid = frequency([{9, invalid_pair()}, {1, empty_membership}])

    gen all(bad <- invalid, wrap <- member_of([:not, :or, :if, :is_nil])) do
      test = op(:is_nil, [bad])

      case wrap do
        :or -> op(:or, [{:lit, true}, test])
        :if -> op(:if, [{:lit, false}, test, {:lit, true}])
        :not -> op(:not, [test])
        :is_nil -> test
      end
    end
  end

  defp invalid_pair do
    gen all(
          {a, b} <-
            member_of([
              {:day, :n},
              {:day, :at},
              {:at, :naive},
              {:at_us, :at},
              {:naive_us, :naive},
              {:n, :s},
              {:s, :st},
              {:b, :n},
              {:x, :d}
            ]),
          op <- member_of([:==, :!=, :<, :>=, :coalesce, :+]),
          swap <- boolean()
        ) do
      args = [{:ref, [], a}, {:ref, [], b}]
      op(op, if(swap, do: Enum.reverse(args), else: args))
    end
  end

  defp op(name, args), do: {:op, name, args}
end
