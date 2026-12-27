# Breaks the library on purpose, one line at a time, and checks that the property tests notice.
#
#     elixir test/breaks.exs                   on SQLite (PostgreSQL-only defects should pass)
#     ROOST_PG=1 elixir test/breaks.exs        on PostgreSQL too
#     elixir test/breaks.exs forbid tenant     only the breaks whose name holds one of these words
#
# Run it after changing test/support/model_world.ex or test/property_test.exs. A green property run
# says little by itself: adding columns to the generator once made the tests miss two breaks they had
# caught before. Add a break when a defect is fixed that the property tests could have caught.
#
# Each break is applied to a copy of the checkout in the system's temporary directory, so the
# checkout is never touched, uncommitted work is included, and an interrupted run leaves nothing
# broken behind. Run at most one copy per scheduler, up to six.
defmodule Breaks do
  @compiler "lib/roost/compiler.ex"
  @checker "lib/roost/check.ex"
  @kernel "lib/roost.ex"
  @domain "lib/roost/domain.ex"
  @transaction "lib/roost/transaction.ex"
  @changeset "lib/roost/changeset.ex"
  # One seed misses a break now and then: 1 in 12 for the rarest, when it was measured. So a break is
  # unnoticed only when two seeds miss it.
  @seeds ["7", "8"]
  @seconds 180

  # {name, file, the text to change, what to change it to}. The text must occur exactly once.
  # `:same_answers` marks a change that is only about speed: the tests must still pass.
  # `:postgres` marks a change whose answers differ on PostgreSQL alone.
  def all do
    [
      {"a read loses its arguments and condition", @domain, "else: [{op, args}]", "else: ( _ = args; [] )"},
      {"a predicate holds for a missing related row", @compiler, ":related -> {q, and_(present(related), d)}",
       ":related -> {q, d}"},
      {"a negated predicate fails for a missing related row", @compiler, ":absent_or -> {q, or_(absent(related), d)}",
       ":absent_or -> {q, d}"},
      {"a folded negative is nil on a missing related row", @checker,
       "{:predicate, %{v | expr: {:related, path, negate(body)}}}", "{:related, path, negate(body)}"},
      {"not of a comparison with a missing side is unknown", @checker, "Enum.reduce(args, cmp, &or_missing/2)", "cmp"},
      {"negation keeps the connective", @checker, "{:op, :or, Enum.map(args, &negate/1)}",
       "{:op, :and, Enum.map(args, &negate/1)}"},
      {"a rule's join leaves the tenant", @compiler, "case and_(on, tenant) do", "case and_(on, tenant && true) do"},
      {"a scalar aggregate reads every parent", @compiler, "base |> where(^on) |> select(^%{v: result})",
       "base |> select(^%{v: result})"},
      {"an aggregate over hidden values is partial", @compiler, "if masked, do: dynamic([], fragment(",
       "if false and masked, do: dynamic([], fragment("},
      {"distinct counts include duplicates", @compiler, "count(^v, :distinct)", "count(^v)"},
      {"a child query loses a filter", "lib/roost/query.ex", "wheres: acc.wheres ++ q.wheres", "wheres: q.wheres"},
      {"two row precisions compare", @checker, "known?(b) or b.expr == :deferred -> x", "b.type in @time -> x"},
      {"a quotient is assigned to an integer", @checker, "op == :assign and x in @whole and y == :float ->",
       "false ->"},
      {"a float aggregate loses its order-sensitive mark", @checker,
       "filter.order_sensitive? or (fun in [:sum, :avg] and t in [:float, :decimal])", "filter.order_sensitive?"},
      {"division raises on zero", @compiler, ~S|^x / fragment("NULLIF(?, 0)", ^y)|, "^x / ^y", :postgres},
      {"a fact's list stops at the first nil", @checker, "Enum.reject(vs, &is_nil/1)",
       "Enum.take_while(vs, &(not is_nil(&1)))"},
      {"an empty membership skips the left fact", @checker, "a = walk(c, a)\n    list = walk(c, right)",
       "list = walk(c, right)\n    a = walk(skip(c, list.expr == {:lit, []}), a)"},
      {"empty untyped membership accepts any operand", @checker, "compare(c, :==, a, node(:unknown, :deferred))",
       ":ok"},
      {"forbid is ignored", @compiler, "{:op, :not, [any.(:forbid)]}",
       "{:op, :not, [{:op, :and, [any.(:forbid), {:lit, false}]}]}"},
      {"a write's filter sees rows the caller cannot read", @kernel,
       "q = C.restrict(q, schema, @root, scope, :read, dml: true)", "q = q"},
      {"can is not typed as a boolean", @kernel, "dynamic([], type(^C.dyn(v, :boolean), :boolean))",
       "C.dyn(v, :boolean)"},
      {"a page loses the rows whose sort field is nil", @kernel,
       "defp later(false, dir, f, v), do: {:op, :or, [past(dir, f, v), same(f, nil)]}",
       "defp later(false, dir, f, v), do: past(dir, f, v)"},
      {"a mask is not applied to a filter", @compiler,
       "      false -> {:const, nil}\n      d -> {:dyn, dynamic([], fragment(",
       "      false -> {:dyn, col, type}\n      d -> {:dyn, dynamic([], fragment("},
      {"ensure: is not checked", @kernel,
       "if repo.exists?(C.where_(q, d), roost: true), do: repo.rollback(:ensure_failed)", "_ = {repo, q, d}"},
      {"ensure: looks at the first row only", @kernel,
       "named(schema, ids)\n        {q, d} = C.pred(q, c, {:op, :not, [e]})",
       "named(schema, Enum.take(ids, 1))\n        {q, d} = C.pred(q, c, {:op, :not, [e]})"},
      {"ensure: does not get the arguments", @kernel,
       "mode: :trusted, args: opts[:args] || %{}, specs: opts[:specs]}\n        q = from",
       "mode: :trusted, args: Map.new(opts[:args] || %{}, fn {k, _} -> {k, nil} end), specs: opts[:specs]}\n        q = from"},
      {"an update with nothing to set answers for one row", @kernel,
       "rows = repo.all(q, roost: true)\n    {length(rows), rows}",
       "rows = repo.all(q, roost: true)\n    {length(rows), Enum.take(rows, 1)}"},
      {"a create's changeset chooses the tenant", @kernel,
       "Ecto.Changeset.force_change(cs, tenant, Scope.fetch!(scope, [:tenant]))",
       "if cs.changes[tenant], do: cs, else: Ecto.Changeset.force_change(cs, tenant, Scope.fetch!(scope, [:tenant]))"},
      {"a list is written in part", @kernel, "if count != length(wanted), do: repo.rollback(:not_found)", "_ = count"},
      {"a write returns what its caller may not read", @kernel,
       "all(repo, scope, schema, where: ids_are(schema, ids), load: load && load.())",
       "(_ = &ids_are/2; repo.all(schema, roost: true))"},
      {"a write loses the fields it was asked to load", @kernel, "load: load && load.())", "load: nil)"},
      {"a text holds only itself", @compiler,
       "defp without(true, text, part), do: dynamic([], fragment(\"replace(?, ?, '')\", ^text, ^part) != ^text)",
       "defp without(true, text, part), do: dynamic([], ^part == ^text)"},
      {"the empty text is in no text", @compiler, "do: dynamic([], not is_nil(^text)), else: false)",
       "do: false, else: dynamic([], not is_nil(^text)))"},
      {"a text that is missing holds what it is asked for", @checker,
       "cmp = %{v | expr: {:op, Map.fetch!(@inverse, op), args}}\n    {:predicate, Enum.reduce(args, cmp, &or_missing/2)}",
       "cmp = %{v | expr: {:op, Map.fetch!(@inverse, op), args}}\n    if op == :contains, do: {:predicate, cmp}, else: {:predicate, Enum.reduce(args, cmp, &or_missing/2)}"},
      {"lower does nothing", @compiler, "fragment(\"lower(?)\", ^text)", "fragment(\"(?)\", ^text)"},
      {"set: of a create keeps the default over a nil", @domain, "Ecto.Changeset.force_change(cs, f, v)",
       "if is_nil(v), do: cs, else: Ecto.Changeset.force_change(cs, f, v)"},
      {"set: of a create reads the arguments as they came", @domain,
       "create(domain, op, scope, stamped(cs, op, scope, args), args)",
       "create(domain, op, scope, stamped(cs, op, scope, Map.new(args, fn {k, _} -> {k, nil} end)), args)"},
      {"a create does not check its rule", @kernel,
       "unless facts.allowed? == true and same_tenant?(scope, schema, row)", "unless true"},
      {"a checked insert returns a row it cannot read", @kernel,
       "if(row.can.read == true, do: masked(scope, schema), else: :nothing)", "masked(scope, schema)"},
      {"a rule the scope decides is not asked for its answer", @compiler, "if is_boolean(d), do: d",
       "if is_boolean(d), do: true"},
      {"a masked column loses its type", @kernel, "defp typed(v, type), do: dynamic([], type(^C.dyn(v, type), ^type))",
       "defp typed(v, type), do: C.dyn(v, type)"},
      {"parent() reads the related row itself", @compiler, "defp up(c, n), do: up(c.parent, n - 1)",
       "defp up(c, n), do: up(if(n > 1, do: c, else: c.parent), n - 1)"},
      {"a group answers for a condition that looks at the parent", @compiler, "if c.correlate or cond_expr.up > 0 do",
       "if c.correlate do"},
      {"a negated exists out of the row is not negated", @checker,
       "defp negative(%{expr: {:up, _, {:exists, _, _}}} = v), do: {:op, :not, [v]}",
       "defp negative(%{expr: {:up, _, {:exists, _, _}}} = v), do: v.expr"},
      {"a locked read forgets the lock's own rows", @kernel, "defp locked(q, true), do: lock(q, \"FOR UPDATE\")",
       "defp locked(q, true), do: q |> limit(1) |> lock(\"FOR UPDATE\")", :postgres},
      {"an Ecto report can widen a named read", @kernel, "from(x in subquery(inner))", "inner"},
      {"an offset is lost", @kernel, "q = if opts[:offset], do: offset(q, ^opts[:offset]), else: q", "q = q"},
      {"only: shows a hidden column", @kernel, "case C.visible(q, c, f) do\n              {q, true}",
       "case {elem(C.visible(q, c, f), 0), true} do\n              {q, true}"},
      {"only: :count leaves the limit out", @kernel, "repo.aggregate(query, :count, roost: true)",
       "repo.aggregate(exclude(query, :limit), :count, roost: true)"},
      {"an insert cannot find the row it met", @compiler,
       "base = from(x in fragment(\"(SELECT 1 AS one)\"), as: ^sub_as)",
       "base = from(x in c.schema, as: ^sub_as) |> where([x], x.id == parent_as(^c.as).id)", :postgres},
      {"a page under an ability of its own answers to :read", @domain,
       "Roost.page(domain.repo(), scope, op.schema, opts, op.ability)",
       "Roost.page(domain.repo(), scope, op.schema, opts)"},
      {"a list under an ability of its own answers to :read", @domain,
       "Roost.all(domain.repo(), scope, op.schema, opts, op.ability)",
       "Roost.all(domain.repo(), scope, op.schema, opts)"},
      {"what such a read loads answers to its ability", @kernel, "Roost.Query.to_opts(nested), :read, nil",
       "Roost.Query.to_opts(nested), :edit, nil"},
      {"a column the scope hides is returned by a write", @kernel, "{:cont, [name | masked]}",
       "(_ = name; {:cont, masked})"},
      {"a create that needs its ensure: runs without a transaction", @kernel, "op.ensure == nil and op.where",
       "op.where"},
      {"where: of a create is ignored", @kernel, "q |> C.where_(d) |> Ecto.Query.update",
       "(_ = d; q) |> Ecto.Query.update"},
      {"new. reads the row that is there", @compiler, "do: {q, {:dyn, incoming(c.schema, field), type}}",
       "do: {q, {:dyn, own(c, field), type}}"},
      {"a create replaces a row its caller may not write", @kernel,
       "q = C.restrict(q, schema, @root, scope, ability, dml: true)\n        {q, d} = C.pred(q, trusted, Expr.conjoin(opts[:where]))\n        q |>",
       "_ = ability\n        {q, d} = C.pred(q, trusted, Expr.conjoin(opts[:where]))\n        q |>"},
      {"a create keeps a row its caller may not write", @kernel,
       "Enum.reduce(unique, restricted(scope, schema, ability, dml: true)",
       "_ = {scope, ability}\n    Enum.reduce(unique, from(x in schema, as: ^@root)"},
      {"a write is reported as kept", @domain, "{:outcome, [_]} -> {:written, row}", "{:outcome, [_]} -> {:kept, row}"},
      {"a kept row is reported as written", @domain, "{:outcome, []} -> {:kept, row}",
       "{:outcome, []} -> {:written, row}"},
      {"a kept row is announced", @domain, "if written != [], do: announce(domain, op, scope, written, result, owner)",
       "if op.kind == :create or written != [], do: announce(domain, op, scope, written, result, owner)"},
      {"a replaced row keeps its updated_at", @kernel, "Enum.map(renewed, &{&1, {:new, &1}}) ++ replace do",
       "(_ = renewed; replace) do"},
      {"the two detailed errors are swapped", @kernel, "do: :conflict, else: :forbidden",
       "do: :forbidden, else: :conflict"},
      {"what validate: makes of the arguments is thrown away", @changeset, "arguments(op, params, op.validate)",
       "arguments(op, params, nil)"},
      {"a form ignores the arguments beside fields", @changeset, "inputs(op, scope, params)\n    form(fields, args)",
       "inputs(op, scope, params)\n    fields || args"},
      {"clearing a field through a changeset is ignored", @changeset, "do: unread(op.schema, scope),",
       "do: (_ = &unread/2; new(op.schema, scope)),"},
      {"an update leaves updated_at", @kernel, "renewed(schema, set) ++ set do", "(_ = &renewed/2; set) do"},
      {"an update renews updated_at over the value it was given", @kernel,
       "Enum.reject(fields, &Keyword.has_key?(set, &1))", "fields"},
      {"expression arguments skip portable bounds", "lib/roost/args.ex", "Enum.reduce(names, cs, fn name, cs ->",
       "Enum.reduce(Enum.take(names, 0), cs, fn name, cs ->"},
      {"a blank in an update writes the default", @changeset, "if partial?, do: clear_blanks(cs, schema), else: cs",
       "if partial?, do: (_ = &clear_blanks/2; cs), else: cs"},
      {"a blank in an update makes an empty string nil", @changeset,
       "not empty?(cs, field, Map.fetch!(defaults, field))", "(_ = &empty?/3; Map.has_key?(defaults, field))"},
      {"sum of only missing values is nil", @compiler, "if fun in [:count, :count_distinct, :sum], do:",
       "if fun in [:count, :count_distinct], do:"},
      {"a write that matched no row sends an event", @domain,
       "if written != [], do: announce(domain, op, scope, written, result, owner)",
       "if op.kind != :create or written != [], do: announce(domain, op, scope, written, result, owner)"},
      {"an event is sent after a rollback", @transaction, "if match?({:ok, _}, result) do", "if is_tuple(result) do"},
      {"an event is sent before the commit", @transaction, "Process.put(key, {foreign?, [entry | entries]})",
       "(_ = {foreign?, entries}; deliver(key, entry))"},
      {"a callback is run before the commit", @transaction, "do: schedule(repo, fun, nil)",
       "do: deliver(instance_key(repo), fun)"},
      {"events arrive in the wrong order", @transaction, "Enum.each(Enum.reverse(entries), &deliver(key, &1))",
       "Enum.each(entries, &deliver(key, &1))"},
      {"a transaction that raised is still open to the next", @transaction, "else: Process.delete(key)", "else: key"},
      {"a transaction that returns invalid input keeps what it wrote", @transaction,
       "repo.transact(fun_or_multi, opts)",
       "case repo.transact(fn -> case fun_or_multi.() do {:error, %Ecto.Changeset{}} = e -> {:ok, {:kept, e}}; other -> other end end, opts) do {:ok, {:kept, e}} -> e; other -> other end"},
      {"a nested transaction that raised spares the one around it", @transaction, "repo.transact(fun_or_multi, opts)",
       "case repo.transact(fn -> try do fun_or_multi.() rescue e in RuntimeError -> {:ok, {:raised, e}} end end, opts) do {:ok, {:raised, e}} -> raise e; other -> other end"},
      {"invalid input undoes the transaction around it", @domain,
       "        run(domain, op, scope, target, params, body)\n",
       "        case run(domain, op, scope, target, params, body) do {:error, %Ecto.Changeset{}} = e when op.kind == :create -> Roost.Transaction.transact(domain.repo(), fn -> e end); result -> result end\n"},
      {"membership always expands to comparisons", @compiler, "t == a.type and not finer?(t, v)",
       "t == a.type and not finer?(t, v) and false", :same_answers}
    ]
  end

  def main(words) do
    chosen = for b <- all(), words == [] or Enum.any?(words, &String.contains?(elem(b, 0), &1)), do: b
    if chosen == [], do: halt("no break's name holds #{Enum.join(words, " or ")}")

    root = Path.expand("..", __DIR__)

    {_, 0} =
      System.cmd("mix", ["do", "deps.get", "+", "compile"],
        cd: root,
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    temp = Path.join(System.tmp_dir!(), "roost_breaks_#{System.pid()}")

    # Without a break the same run must pass, or a failure below would mean nothing.
    control = {"(nothing broken)", nil, nil, nil, :same_answers}

    results =
      try do
        [control | chosen]
        |> Enum.with_index()
        |> Task.async_stream(fn {b, i} -> report(b, attempt(b, root, Path.join(temp, "#{i}"))) end,
          max_concurrency: min(6, System.schedulers_online()),
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, good?} -> good? end)
      after
        File.rm_rf!(temp)
      end

    case Enum.count(results, &(not &1)) do
      0 -> IO.puts("\nall as expected")
      bad -> halt("\n#{bad} not as expected")
    end
  end

  defp attempt(break, root, dir) do
    File.mkdir_p!(Path.join(dir, "_build/test/lib"))
    for f <- ~w(lib test mix.exs mix.lock), do: File.cp_r!(Path.join(root, f), Path.join(dir, f))
    File.ln_s!(Path.join(root, "deps"), Path.join(dir, "deps"))

    # Everything built but Roost itself: a copy can carry the time of the old build, and Mix would
    # then not compile the broken file.
    built = Path.join(root, "_build/test/lib")
    for d <- File.ls!(built), d != "roost", do: File.cp_r!(Path.join(built, d), Path.join([dir, "_build/test/lib", d]))

    # A run that must pass is made once.
    seeds = if expected(break) == :passed, do: Enum.take(@seeds, 1), else: @seeds

    with :ok <- apply_break(break, dir) do
      Enum.reduce_while(seeds, :passed, fn seed, _ ->
        result = run(dir, seed)
        if result == :passed, do: {:cont, result}, else: {:halt, result}
      end)
    end
  end

  defp run(dir, seed) do
    # Perl's alarm ends a break that never returns, and the heap limit one that eats memory.
    args = ["-e", "alarm shift; exec @ARGV or die", "#{@seconds}"]
    args = args ++ ["mix", "test", "test/property_test.exs", "--seed", seed]
    env = [{"MIX_ENV", "test"}, {"ERL_FLAGS", "+hmax 250000000 +hmaxk true +hmaxel false"}]
    {output, status} = System.cmd("perl", args, cd: dir, env: env, stderr_to_stdout: true)

    cond do
      status == 0 -> :passed
      output =~ ~r/^Result: |tests?, .*failures?|^Failed: /m -> {:caught, failed(output)}
      status > 128 -> {:caught, ["did not finish"]}
      true -> {:error, output |> String.split("\n", trim: true) |> Enum.take(-8) |> Enum.join("\n")}
    end
  end

  defp apply_break(break, _dir) when elem(break, 1) == nil, do: :ok

  defp apply_break(break, dir) do
    path = Path.join(dir, elem(break, 1))
    source = File.read!(path)

    case length(String.split(source, elem(break, 2))) - 1 do
      1 -> File.write!(path, String.replace(source, elem(break, 2), elem(break, 3)))
      n -> {:error, "its text occurs #{n} times in #{elem(break, 1)}: the code has moved on, so rewrite this break"}
    end
  end

  defp failed(output) do
    ~r/^ +\d+\) (?:property|test) (.*) \(Roost\.PropertyTest\.(\w+)\)/m
    |> Regex.scan(output, capture: :all_but_first)
    |> Enum.map(fn [property, _repo] -> property end)
    |> Enum.uniq()
  end

  defp expected({_, _, _, _, :same_answers}), do: :passed
  defp expected({_, _, _, _, :postgres}), do: if(System.get_env("ROOST_PG"), do: :caught, else: :passed)
  defp expected(_), do: :caught

  defp report(break, result) do
    name = String.pad_trailing(elem(break, 0), 58)

    {good?, line} =
      case {expected(break), result} do
        {:caught, {:caught, []}} -> {true, "caught"}
        {:caught, {:caught, by}} -> {true, "caught by #{length(by)}: #{hd(by)}"}
        {:caught, :passed} -> {false, "NOT NOTICED"}
        {:passed, :passed} when elem(break, 4) == :postgres -> {true, "passes on SQLite, needs PostgreSQL to catch"}
        {:passed, :passed} -> {true, "passes, as it should"}
        {:passed, {:caught, by}} -> {false, "FAILS, and should not: #{Enum.join(by, "; ")}"}
        {_, {:error, why}} -> {false, "COULD NOT RUN: #{why}"}
      end

    IO.puts("#{name} #{line}")
    good?
  end

  defp halt(message) do
    IO.puts(:stderr, message)
    System.halt(1)
  end
end

Breaks.main(System.argv())
