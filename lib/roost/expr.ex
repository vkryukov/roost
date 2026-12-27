defmodule Roost.Expr do
  @moduledoc """
  `expr/1` turns Elixir syntax into inert data. No bindings, no pins for the actor.

  An expression is a tree of tuples:

    * `{:lit, value}`, `{:ref, path, field}`, `{:actor, path}`, `{:scope, path}`, `{:arg, path}`,
      `{:new, field}` for a column of the row a create with `conflict:` would have added
    * `{:op, op, args}` for operators and the functions below
    * `{:agg, function, relationship, field, condition}` for `count` (whose field is `nil`),
      `count_distinct`, `sum`, `min`, `max` and `avg`; `{:exists, relationship, condition}`
    * `{:parent, expression}` in the condition of either, about the row whose related rows they are
    * `{:call, derived_field, args}` for a derived field that takes arguments

  Supported: `== != < <= > >= and or not in`, `+ - * / <>`, `is_nil/1`, `if/2`, `cond/1`,
  `coalesce/2`, `contains/2`, `lower/1`, `now/0`, `ago/2`, `count/1,2`, `count_distinct/1,2`, `sum/1,2`, `min/1,2`, `max/1,2`, `avg/1,2` (over
  `relationship.field`, with an optional condition), `exists/2`, `^value` to splice a value or another
  expression, and `name(arg: value)` to use a derived field that takes arguments.

  A value aggregate takes a column or an argument-free SQL derive over local unmasked
  columns, other such derives, constants and facts. `count_distinct(items.code, active)`
  counts different non-nil integers, IDs, UUIDs or strings. One hidden contribution
  makes the result nil even if the same value is visible elsewhere.

  The condition of an aggregate or of `exists/2` is about the related row. `parent(...)` in it is about the row they
  belong to: `exists(members, user_id == actor.id and parent(seq) <= last_seq)` on a message. It takes any
  expression over that row, also one with relationships, derived fields or aggregates. In a nested condition it is
  the row one step out, and `parent(parent(...))` two.

  Missing values are skipped. With nothing left, `count`, `count_distinct` and `sum` are 0 and
  `min`, `max` and `avg` are nil. So the `sum` of a row that exists is nil only when one of its values is
  hidden from the caller.

  A comparison with a missing side is false, `!=` included, so comparing with a literal or spliced
  `nil` says nothing about a row. It raises, as it does in Ecto; `is_nil/1` is the test.

  The right side of `in` is a list: written out, spliced with `^`, or held in an `actor`, `scope` or
  `arg` fact (`team in actor.teams`). A `nil` fact, or a `nil` in its list, matches nothing.
  Membership is `==` with any of the members.

  `contains(name, arg.text)` says whether a text holds another, letter for letter; the empty text is in every text.
  Like a comparison it is false with a missing side. `lower/1` is the database's own: PostgreSQL knows the
  letters of its locale, SQLite only A to Z. So `contains(lower(name), lower(arg.text))` finds "Ada" by "ada" on both,
  and "Élan" by "élan" on PostgreSQL alone.

  Mixed integer and float pairs promote to float, except direct key comparisons, which must
  stay exact. Division produces a float or nil for a missing operand or zero divisor.
  Use integer units for exact cutoffs. Float rounding can vary between databases.

  An expression that depends on a sum or average of floats or decimals may be displayed.
  Where its type permits, an ordinary read may filter or sort by it. It cannot decide a rule,
  a write or which rows appear on a page. Decimal results themselves are for display only.

  `ago/2` takes a known integer count in any unit from year to microsecond. A row expression
  can count weeks through seconds and needs a whole-second UTC clock.
  """
  @binary [:==, :!=, :<, :<=, :>, :>=, :and, :or, :in, :+, :-, :*, :/, :<>]
  @pairs [:lit, :actor, :scope, :arg, :new, :parent]
  @triples [:op, :ref, :exists, :call]

  defmacro expr(ast), do: build(ast)

  @comparisons [:==, :!=, :<, :<=, :>, :>=]
  @functions [is_nil: 1, if: 2, cond: 1, coalesce: 2, contains: 2, lower: 1, now: 0, ago: 2, count: 1, count: 2] ++
               [exists: 2, parent: 1]
  @aggregates [:count_distinct, :sum, :min, :max, :avg]

  # The field types each aggregate admits. Every pair here is round-tripped on SQLite and
  # PostgreSQL by the aggregate tests; anything else is refused rather than cast. `:time_usec`
  # is left out: ecto_sqlite3 cannot load a `:time_usec` column at all.
  @numeric [:integer, :float, :decimal]
  @ordered @numeric ++
             [:date, :time, :naive_datetime, :naive_datetime_usec, :utc_datetime, :utc_datetime_usec]
  @distinct [:integer, :id, :string, Ecto.UUID]
  @admitted %{count_distinct: @distinct, sum: @numeric, avg: @numeric, min: @ordered, max: @ordered}

  @doc false
  # The Ecto type `fun` over a column of `type` returns, or an error naming what is admitted.
  def aggregate_type(:count_distinct, type) when type in @distinct, do: {:ok, :integer}
  def aggregate_type(:avg, type) when type in @numeric, do: {:ok, :float}

  def aggregate_type(fun, type) when is_map_key(@admitted, fun) do
    if type in @admitted[fun],
      do: {:ok, type},
      else: {:error, "#{fun} takes a field of type #{Enum.join(@admitted[fun], ", ")}, not #{inspect(type)}"}
  end

  @doc false
  # The rule for a position Roost declares as an expression (a rule, a derive, a gate, a domain
  # `where:`): an explicit `expr(...)`, a module attribute, a remote call and a variable bound in
  # the caller stay the Elixir they are; anything else is expression syntax.
  def declared({:expr, _, [_]} = ast, _env), do: ast
  def declared({:@, _, _} = ast, _env), do: ast

  def declared({name, _, ctx} = var, env) when is_atom(name) and is_atom(ctx) do
    if Macro.Env.has_var?(env, {name, ctx}), do: var, else: build(var, env)
  end

  def declared(ast, env), do: if(remote_call?(ast), do: ast, else: build(ast, env))

  @doc false
  # A `set:` value is an expression only when its syntax is one: a bare name, a dotted path, an
  # operator, if/cond or a function listed above. Every other term is the Elixir value it was.
  def declared_value({:^, _, [v]}, _env), do: v

  def declared_value(ast, env) do
    if expression_syntax?(ast) and not bound_aggregate?(ast, env), do: declared(ast, env), else: ast
  end

  # `max(row.a, b)` over a bound variable is Kernel.max/2, not an aggregate.
  defp bound_aggregate?({name, _, [path | _]}, env) when name in @aggregates, do: bound_root?(path, env)
  defp bound_aggregate?(_, _env), do: false

  defp bound_root?(path, env) do
    {name, _, ctx} = root(path)
    env != nil and Macro.Env.has_var?(env, {name, ctx})
  end

  defp expression_syntax?({:expr, _, [_]}), do: true
  defp expression_syntax?({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: true
  defp expression_syntax?({op, _, [_, _]}) when op in @binary, do: true
  defp expression_syntax?({:not, _, [_]}), do: true
  defp expression_syntax?({{:., _, [_, _]}, _, []} = ast), do: not remote_call?(ast)

  defp expression_syntax?({name, _, [path | rest]}) when name in @aggregates and length(rest) <= 1,
    do: match?({:ok, _}, aggregate_path(path))

  defp expression_syntax?({name, _, args}) when is_atom(name) and is_list(args), do: {name, length(args)} in @functions
  defp expression_syntax?(_), do: false

  defp remote_call?({{:., _, [{:__aliases__, _, _}, _]}, _, _}), do: true
  defp remote_call?({{:., _, [{:__MODULE__, _, _}, _]}, _, _}), do: true
  defp remote_call?({{:., _, [mod, _]}, _, _}) when is_atom(mod), do: true
  defp remote_call?(_), do: false

  @doc false
  # With an env (a declared position), a bound variable inside an expression, alone or at the root
  # of a dotted path, is refused: it is ambiguous between the variable and a field or a
  # relationship of the same name.
  def build(ast, env \\ nil)

  # Elixir wraps a parenthesized unary expression such as (not flag) in a block.
  def build({:__block__, _, [a]}, env), do: build(a, env)

  def build({:^, _, [v]}, _env), do: quote(do: Roost.Expr.splice(unquote(v)))

  # The right side must be a list or a fact. A spliced one can only be checked when the expression
  # is built; any other is checked here, since the quoted form of a fact is the fact's own tuple.
  def build({:in, _, [a, b]} = ast, env) do
    source = Macro.to_string(ast)
    right = operand(b, env, source)

    right =
      cond do
        is_list(b) -> right
        match?({:^, _, _}, b) -> quote(do: Roost.Expr.members!(unquote(right), unquote(source)))
        true -> members!(right, source)
      end

    quote(do: {:op, :in, [unquote(operand(a, env, source)), unquote(right)]})
  end

  def build({op, _, [a, b]} = ast, env) when op in [:contains | @comparisons] do
    source = Macro.to_string(ast)
    quote(do: {:op, unquote(op), [unquote(operand(a, env, source)), unquote(operand(b, env, source))]})
  end

  def build({op, _, [a, b]}, env) when op in @binary,
    do: quote(do: {:op, unquote(op), [unquote(build(a, env)), unquote(build(b, env))]})

  def build({:not, _, [a]}, env), do: quote(do: {:op, :not, [unquote(build(a, env))]})
  def build({:is_nil, _, [a]}, env), do: quote(do: {:op, :is_nil, [unquote(build(a, env))]})

  def build({:if, _, [c, [do: t, else: e]]}, env),
    do: quote(do: {:op, :if, [unquote(build(c, env)), unquote(build(t, env)), unquote(build(e, env))]})

  def build({:if, _, [c, [do: t]]}, env),
    do: quote(do: {:op, :if, [unquote(build(c, env)), unquote(build(t, env)), {:lit, nil}]})

  # cond is a chain of ifs. A final `true ->` is the else branch; without one the else is nil.
  def build({:cond, _, [[do: clauses]]}, env) do
    {rest, last} =
      case Enum.reverse(clauses) do
        [{:->, _, [[true], v]} | rest] -> {rest, build(v, env)}
        rest -> {rest, quote(do: {:lit, nil})}
      end

    Enum.reduce(rest, last, fn {:->, _, [[c], v]}, else_ ->
      quote(do: {:op, :if, [unquote(build(c, env)), unquote(build(v, env)), unquote(else_)]})
    end)
  end

  def build({:coalesce, _, [a, b]}, env),
    do: quote(do: {:op, :coalesce, [unquote(build(a, env)), unquote(build(b, env))]})

  def build({:now, _, []}, _env), do: quote(do: {:op, :now, []})

  def build({:ago, _, [n, unit]}, env),
    do: quote(do: {:op, :ago, [unquote(build(n, env)), unquote(unit)]})

  def build({:count, _, [{rel, _, ctx}]}, _env) when is_atom(ctx),
    do: quote(do: {:agg, :count, unquote(rel), nil, nil})

  def build({:count, _, [{rel, _, ctx}, c]}, env) when is_atom(ctx),
    do: quote(do: {:agg, :count, unquote(rel), nil, unquote(build(c, env))})

  def build({fun, _, [path | rest]}, env) when fun in @aggregates and length(rest) <= 1 do
    case aggregate_path(path) do
      {:ok, {rel, field}} ->
        c = Enum.map(rest, &build(&1, env)) |> List.first()

        if bound_root?(path, env),
          do: elixir_inside!(path),
          else: quote(do: {:agg, unquote(fun), unquote(rel), unquote(field), unquote(c)})

      :error ->
        raise ArgumentError, "#{fun}/#{length(rest) + 1} takes relationship.field, got: #{Macro.to_string(path)}"
    end
  end

  def build({:exists, _, [{rel, _, ctx}, c]}, env) when is_atom(ctx),
    do: quote(do: {:exists, unquote(rel), unquote(build(c, env))})

  # A keyword list is the arguments of a derived field that happens to have this name.
  def build({name, _, [e]} = ast, env) when name in [:parent, :lower] do
    cond do
      is_list(e) and e != [] and Keyword.keyword?(e) -> called(ast)
      name == :parent -> quote(do: {:parent, unquote(build(e, env))})
      true -> quote(do: {:op, :lower, [unquote(build(e, env))]})
    end
  end

  def build({:@, _, _} = ast, _env), do: elixir_inside!(ast)

  def build({{:., _, [_, _]}, _, _} = ast, env) do
    if remote_call?(ast), do: elixir_inside!(ast), else: dotted(ast, env)
  end

  def build({name, _, ctx} = ast, env) when is_atom(name) and is_atom(ctx) do
    if bound_root?(ast, env), do: elixir_inside!(ast), else: quote(do: {:ref, [], unquote(name)})
  end

  # overloaded?(max_open: 5): a derived field with arguments. Values are Elixir terms; ^x works.
  def build({name, _, [args]} = ast, _env) when is_atom(name) and is_list(args) and args != [],
    do: if(Keyword.keyword?(args), do: called(ast), else: unsupported({name, [], [args]}))

  # `-1` is an operator applied to a number in Elixir's syntax, and a literal here.
  def build({:-, _, [n]}, _env) when is_number(n), do: quote(do: {:lit, unquote(-n)})

  def build(lit, _env) when is_atom(lit) or is_number(lit) or is_binary(lit),
    do: quote(do: {:lit, unquote(lit)})

  # The elements are Elixir terms; ^x works, as in an argument.
  def build(list, _env) when is_list(list), do: quote(do: {:lit, unquote(Enum.map(list, &unpin/1))})

  def build(other, _env), do: unsupported(other)

  defp called({name, _, [args]}) do
    args = for {k, v} <- args, do: {k, unpin(v)}
    quote(do: {:call, unquote(name), unquote(args)})
  end

  # One side of a comparison. A nil written there is refused at compile time, a spliced one when
  # the expression is built. Written and spliced lists also reject nil members.
  defp operand({:^, _, _} = ast, env, source),
    do: quote(do: Roost.Expr.not_nil!(unquote(build(ast, env)), unquote(source)))

  defp operand(list, env, source) when is_list(list) do
    if nil in list, do: nil_listed!(source)
    quote(do: Roost.Expr.not_nil!(unquote(build(list, env)), unquote(source)))
  end

  defp operand(nil, _env, source), do: nil_compared!(source)
  defp operand(ast, env, _source), do: build(ast, env)

  @doc false
  def not_nil!({:lit, nil}, source), do: nil_compared!(source)
  def not_nil!({:lit, list} = e, source) when is_list(list), do: if(nil in list, do: nil_listed!(source), else: e)
  def not_nil!(e, _source), do: e

  @doc false
  def members!({:lit, list} = e, _source) when is_list(list), do: e
  def members!({kind, _} = e, _source) when kind in [:actor, :scope, :arg], do: e

  def members!(_, source) do
    raise ArgumentError,
          "#{source}: the right side of in must be a list, or an actor, scope or arg fact that holds one"
  end

  defp nil_compared!(source) do
    raise ArgumentError,
          "#{source} compares with nil, which is never true. To test for a missing value use is_nil/1"
  end

  defp nil_listed!(source) do
    raise ArgumentError,
          "#{source} has nil in its list, which never matches. To test for a missing value use is_nil/1"
  end

  defp dotted({{:., _, _}, _, []} = ast, env) do
    case root(ast) do
      {:@, _, _} ->
        elixir_inside!(ast)

      {name, _, ctx} when is_atom(name) and is_atom(ctx) ->
        if env && Macro.Env.has_var?(env, {name, ctx}), do: elixir_inside!(ast), else: path_expr(path(ast))

      _ ->
        unsupported(ast)
    end
  end

  defp dotted(ast, _env), do: unsupported(ast)

  defp path_expr([:actor | p]), do: quote(do: {:actor, unquote(p)})
  defp path_expr([:scope | p]), do: quote(do: {:scope, unquote(p)})
  defp path_expr([:arg | p]), do: quote(do: {:arg, unquote(p)})
  defp path_expr([:new, field]), do: quote(do: {:new, unquote(field)})
  defp path_expr([:new | p]), do: raise(ArgumentError, "new.#{Enum.join(p, ".")}: new. reads a column of the new row")

  defp path_expr(p) do
    {field, rels} = List.pop_at(p, -1)
    quote(do: {:ref, unquote(rels), unquote(field)})
  end

  defp aggregate_path({{:., _, [{rel, _, ctx}, field]}, _, []}) when is_atom(rel) and is_atom(ctx) and is_atom(field),
    do: {:ok, {rel, field}}

  defp aggregate_path(_), do: :error

  defp root({{:., _, [lhs, _]}, _, []}), do: root(lhs)
  defp root(other), do: other

  defp elixir_inside!(ast) do
    raise ArgumentError,
          "#{Macro.to_string(ast)} is Elixir inside an expression; splice its value with ^(#{Macro.to_string(ast)})"
  end

  defp unsupported(ast),
    do: raise(ArgumentError, "expr/1 does not support #{Macro.to_string(ast)}")

  defp unpin({:^, _, [v]}), do: v
  defp unpin(v), do: v

  defp path({{:., _, [lhs, field]}, _, []}), do: path(lhs) ++ [field]
  defp path({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: [name]

  @doc "`^x` splices a value, or another expression, into an expression."
  def splice(v), do: if(expression?(v), do: v, else: {:lit, v})

  @doc "True when the term is an expression rather than a plain value."
  def expression?({tag, _}) when tag in @pairs, do: true
  def expression?({tag, _, _}) when tag in @triples, do: true
  def expression?({:agg, _, _, _, _}), do: true
  def expression?(_), do: false

  @doc false
  # A missing condition means true in SQL, and stays absent in a declaration.
  def conjoin(filters, empty \\ {:lit, true}) do
    case List.wrap(filters) do
      [] -> empty
      [first | rest] -> Enum.reduce(rest, first, &{:op, :and, [&2, &1]})
    end
  end

  @doc "The arguments an expression reads, by name."
  def args(e), do: for({:arg, [name | _]} <- references(e), do: name)

  @doc "The fields of the new row an expression reads."
  def news(e), do: for({:new, field} <- references(e), do: field)

  @doc false
  # Dependencies of the written expression, including skipped branches. Resolve
  # field paths relative to the starting row. A derive's body is a separate
  # expression with its own arguments, expanded only by callers that need it.
  def references(e), do: refs(e, [])

  defp refs({:op, _, args}, path), do: Enum.flat_map(args, &refs(&1, path))
  defp refs({:exists, rel, e}, path), do: refs(e, [rel | path])
  defp refs({:parent, e}, [_ | outer]), do: refs(e, outer)
  defp refs({:agg, _, rel, nil, e}, path), do: refs(e, [rel | path])

  defp refs({:agg, _, rel, field, e}, path),
    do: [{:ref, Enum.reverse([rel | path]), field} | refs(e, [rel | path])]

  defp refs({:ref, rels, field}, path), do: [{:ref, Enum.reverse(path, rels), field}]
  defp refs({:call, name, _}, path), do: [{:ref, Enum.reverse(path), name}]
  defp refs({kind, _} = e, _) when kind in [:actor, :scope, :arg, :new], do: [e]
  defp refs(_, _), do: []

  # ------------------------------------------------------------------ printing

  @doc "Shows an expression in Elixir syntax, as in the rule listing and explanations."
  def format(e), do: print(e)

  defp print({:lit, v}), do: inspect(v, charlists: :as_lists)
  defp print({:ref, rels, f}), do: Enum.map_join(rels ++ [f], ".", &Atom.to_string/1)
  defp print({:actor, p}), do: Enum.map_join([:actor | p], ".", &Atom.to_string/1)
  defp print({:scope, p}), do: Enum.map_join([:scope | p], ".", &Atom.to_string/1)
  defp print({:new, field}), do: "new.#{field}"
  defp print({:arg, p}), do: Enum.map_join([:arg | p], ".", &Atom.to_string/1)
  defp print({:call, name, args}), do: "#{name}(#{Enum.map_join(args, ", ", fn {k, v} -> "#{k}: #{inspect(v)}" end)})"
  defp print({:op, :not, [a]}), do: "not " <> wrap(a, prec(:not))
  defp print({:op, :if, [c, a, b]}), do: "if(#{print(c)}, do: #{print(a)}, else: #{print(b)})"
  # Elixir reads `not x in ys` as `not (x in ys)`.
  defp print({:op, :in, [{:op, :not, _} = a, b]}), do: "(#{print(a)}) in #{print(b)}"
  # `<>` groups to the right, as in Elixir; every other operator to the left.
  defp print({:op, :<>, [a, b]}), do: "#{wrap(a, prec(:<>) + 1)} <> #{wrap(b, prec(:<>))}"
  defp print({:op, op, [a, b]}) when op in @binary, do: "#{wrap(a, prec(op))} #{op} #{wrap(b, prec(op) + 1)}"
  defp print({:op, fun, args}), do: "#{fun}(#{Enum.map_join(args, ", ", &print/1)})"
  defp print({:agg, :count, rel, nil, nil}), do: "count(#{rel})"
  defp print({:agg, :count, rel, nil, c}), do: "count(#{rel}, #{print(c)})"
  defp print({:agg, fun, rel, field, nil}), do: "#{fun}(#{rel}.#{field})"
  defp print({:agg, fun, rel, field, c}), do: "#{fun}(#{rel}.#{field}, #{print(c)})"
  defp print({:parent, e}), do: "parent(#{print(e)})"
  defp print({:exists, rel, c}), do: "exists(#{rel}, #{print(c)})"
  defp print(other), do: inspect(other)

  defp wrap({:op, op, [_, _]} = e, min) when op in @binary do
    if prec(op) < min, do: "(#{print(e)})", else: print(e)
  end

  defp wrap(e, _), do: print(e)

  defp prec(:or), do: 1
  defp prec(:and), do: 2
  defp prec(op) when op in [:==, :!=], do: 3
  defp prec(op) when op in [:<, :<=, :>, :>=], do: 4
  defp prec(:in), do: 5
  defp prec(:<>), do: 6
  defp prec(op) when op in [:+, :-], do: 7
  defp prec(op) when op in [:*, :/], do: 8
  defp prec(:not), do: 9
end
