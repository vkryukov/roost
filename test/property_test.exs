# Roost against its reference model (test/support/model.ex): random rows, scopes and expressions,
# on SQLite and, when ROOST_PG=1, on PostgreSQL. A failure prints the smallest case found.
#
#     ROOST_PROPERTY_RUNS=5000 ROOST_PG=1 mix test test/property_test.exs
for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.PropertyTest, name) do
    use ExUnit.Case, async: true
    use ExUnitProperties
    import Ecto.Query, only: [from: 2]
    alias Roost.Test.Model
    alias Roost.Test.Model.{Call, Gen, Group, Item, Parent, Script}

    @moduletag tags
    @moduletag timeout: :infinity
    @repo repo
    @runs String.to_integer(System.get_env("ROOST_PROPERTY_RUNS", "100"))
    @ops Module.concat(Roost.Test.Model.Ops, name)

    # Rows are inserted with keys from 1, which PostgreSQL's sequence does not learn of.
    if name == Postgres do
      setup_all do
        for t <- ~w(model_items model_parents model_groups),
            do: @repo.query!("alter sequence #{t}_id_seq restart with 1000")

        :ok
      end
    end

    defp insert(world) do
      for schema <- [Item, Parent, Group] do
        @repo.delete_all(schema, trusted: true)
        fields = schema.__schema__(:fields)
        @repo.insert_all(schema, Enum.map(world[schema], &Map.take(&1, fields)))
      end
    end

    defp ids(rows), do: rows |> Enum.map(& &1.id) |> Enum.sort()

    # What a failure shows: the case as source, and both answers.
    defp same!(expected, actual, world, scope, sources) do
      if expected != actual do
        rows = for {schema, rows} <- world, r <- rows, do: {schema, Map.take(r, schema.__schema__(:fields))}
        shown = Enum.map_join(sources, "\n", fn {k, e} -> "#{k}: #{Roost.Expr.format(e)}" end)

        flunk("""
        #{shown}
        model: #{inspect(expected)}
        roost: #{inspect(actual)}
        scope: #{inspect(scope)}
        rows:  #{inspect(rows, pretty: true, limit: :infinity)}
        """)
      end
    end

    test "a folded double negative on a related predicate is a boolean, even for an absent parent" do
      import Roost.Expr, only: [expr: 1]
      scope = %{tenant: 1, actor: %{admin: false, level: 5, parent_id: nil}}

      world = %{
        Item => for(i <- 1..3, do: %Item{id: i, parent_id: i, tenant_id: 1, n: 1}),
        Parent => [
          %Parent{id: 1, tenant_id: 1, open: true},
          %Parent{id: 2, tenant_id: 1, open: false}
        ],
        Group => []
      }

      insert(world)
      guard = expr(is_nil(not if(true, do: not parent.closed?, else: false)))
      rows = Roost.all(@repo, scope, Item, load: [:folded?], order_by: [:id])
      assert Enum.map(rows, & &1.folded?) == [false, false, false]
      admin = put_in(scope.actor.admin, true)
      visible = Roost.all(@repo, admin, Item, load: [:folded?], order_by: [:id])
      assert Enum.map(visible, & &1.folded?) == [false, true, false]

      for e <- [
            expr(is_nil(parent.closed?)),
            guard,
            expr(not if(true, do: not parent.closed?, else: false) == false)
          ] do
        expected = world |> Model.read(scope, Item, e) |> ids()
        same!(expected, @repo |> Roost.all(scope, Item, where: e) |> ids(), world, scope, where: e)
      end

      # In a write, the parent can be absent even though the item is editable.
      assert Roost.can?(@repo, scope, Item, :edit, 3)
      refute Model.allowed?(world, scope, Item, :edit, List.last(world[Item]), guard)
      assert {:ok, 0} = Roost.update(@repo, scope, Item, :edit, [where: {:lit, true}], where: guard, set: [note: "bad"])
    end

    test "an empty update announces all matches and returns them in input order" do
      scope = %{tenant: 1, actor: %{admin: true, level: 5, parent_id: nil}}
      rows = for i <- 1..2, do: %Item{id: i, tenant_id: 1, n: i}
      insert(%{Item => rows, Parent => [], Group => []})
      assert {:ok, [%Item{id: 2}, %Item{id: 1}]} = @ops.edit_any(scope, [2, 1], %{})
      assert_received {:roost_event, %{operation: :edit_any, rows: written}}
      assert ids(written) == [1, 2]
    end

    test "empty membership still reads both facts when reached" do
      import Roost.Expr, only: [expr: 1]
      scope = %{tenant: 1, actor: %{admin: true, level: nil, parent_id: nil}}

      for e <- [expr(actor.unset in []), expr(actor.unset in scope.members), expr(actor.level in scope.unset)],
          members <- [[], nil, [nil]] do
        scope = Map.put(scope, :members, members)
        model = %Model{scope: scope}

        assert_raise KeyError, ~r/key :unset not found/, fn -> Model.eval(model, e) end

        assert_raise ArgumentError, ~r/reads :unset, which is missing/, fn ->
          Roost.query(scope, Item, where: e)
        end

        skipped = expr(true or ^e)
        assert Model.eval(model, skipped)
        assert %Ecto.Query{} = Roost.query(scope, Item, where: skipped)
      end

      for members <- [[], nil, [nil]], actor <- [nil, %{unset: nil}, %{unset: 2}] do
        model = %Model{scope: %{scope | actor: actor} |> Map.put(:members, members)}
        e = expr(actor.unset in scope.members)
        refute Model.eval(model, e)
        assert %{expr: {:lit, false}} = Roost.Check.run(Item, e, :read, "filter", scope: model.scope)
      end
    end

    test "empty untyped membership rejects storage-only operands and row-dependent atoms" do
      import Roost.Expr, only: [expr: 1]
      scope = %{tenant: 1, actor: %{admin: true, level: nil, parent_id: nil}}

      for e <- [expr(d in []), expr(true or d in [])] do
        assert_raise ArgumentError, ~r/cannot compare :decimal/, fn -> Roost.query(scope, Item, where: e) end
      end

      for members <- [[], nil, [nil]] do
        scope = Map.put(scope, :members, members)

        assert_raise ArgumentError, ~r/atom branches on a row need an enum/, fn ->
          Roost.query(scope, Item, where: expr(if(b, do: :open, else: :closed) in scope.members))
        end

        typed = expr(if(b, do: st, else: :new) in scope.members)
        assert %{expr: {:lit, false}} = Roost.Check.run(Item, typed, :read, "filter", scope: scope)
      end
    end

    for schema <- [Item, Parent, Group] do
      @schema schema
      property "a filter over #{inspect(schema)} returns the rows the model returns" do
        check all(world <- Gen.world(), scope <- Gen.scope(), e <- Gen.condition(@schema), max_runs: @runs) do
          insert(world)
          # Exercise every generated tree in both directions, including nullable
          # leaves, rather than waiting for the generator to wrap it in not.
          negated = {:op, :not, [e]}

          for filter <- [e, negated, {:op, :==, [negated, {:lit, false}]}] do
            expected = world |> Model.read(scope, @schema, filter) |> ids()
            actual = @repo |> Roost.all(scope, @schema, where: filter) |> ids()
            same!(expected, actual, world, scope, where: filter)
          end
        end
      end
    end

    property "keyed parent filters and aggregate abilities agree with the model" do
      check all(
              world <- Gen.world(),
              scope <- Gen.scope(),
              filter <- Gen.condition(Parent),
              child <- Gen.condition(Item),
              max_runs: @runs
            ) do
        insert(world)
        matches = world |> Model.read(scope, Parent, filter) |> ids()
        guard = {:op, :>, [{:agg, :count, :items, nil, child}, {:lit, 0}]}

        for row <- world[Parent] do
          key = {:op, :==, [{:ref, [], :id}, {:lit, row.id}]}
          actual = @repo |> Roost.all(scope, Parent, where: [key, filter]) |> ids()
          same!(Enum.filter(matches, &(&1 == row.id)), actual, world, scope, key: key, where: filter)

          allowed = Model.allowed?(world, scope, Parent, :rename_parent, row, guard)
          actual = Roost.can?(@repo, scope, Parent, :rename_parent, row.id, guard)
          same!(allowed, actual, world, scope, key: key, can?: guard)
        end
      end
    end

    property "ill-typed comparisons, branches and arithmetic fail before SQL" do
      check all(scope <- Gen.scope(), e <- Gen.invalid(), max_runs: @runs) do
        assert_raise ArgumentError, fn -> Roost.query(scope, Item, where: e) end
      end
    end

    property "a quotient cannot be written to an integer column" do
      check all(scope <- Gen.scope(), n <- integer(-5..5), cost <- integer(-2..2)) do
        for numerator <- [{:lit, n}, {:ref, [], :n}] do
          quotient = {:op, :/, [numerator, {:lit, cost}]}
          assert_raise ArgumentError, fn -> Roost.update_query(scope, Item, :edit, 1, set: [n: quotient]) end
        end
      end
    end

    property "an order-sensitive dependency cannot decide a write" do
      check all(scope <- Gen.scope(), fun <- member_of([:sum, :avg]), x <- integer(-2..2)) do
        comparison = {:op, :>=, [{:agg, fun, :items, :x, nil}, {:lit, x}]}
        filter = {:op, :or, [{:lit, true}, comparison]}

        assert_raise ArgumentError, fn ->
          Roost.update_query(scope, Parent, :rename_parent, [where: filter], set: [open: true])
        end
      end
    end

    property "two simple values compare as in the model" do
      check all(world <- Gen.world(), scope <- Gen.scope(), e <- Gen.comparison(Item), max_runs: 3 * @runs) do
        insert(world)
        expected = world |> Model.read(scope, Item, e) |> ids()
        same!(expected, @repo |> Roost.all(scope, Item, where: e) |> ids(), world, scope, where: e)

        # As `can`, where it is a value and not a filter, and has to come back as a boolean.
        rows = Roost.all(@repo, scope, Item, load: [can: [edit: e]])
        expected = for r <- world[Item], Model.allowed?(world, scope, Item, :edit, r, e), do: {r.id, true}
        actual = for r <- rows, r.can.edit != false, do: {r.id, r.can.edit}
        readable = world |> Model.read(scope, Item, {:lit, true}) |> ids()
        same!(Enum.filter(expected, &(elem(&1, 0) in readable)), Enum.sort(actual), world, scope, can: e)
      end
    end

    property "child filters and masked ordering leave parents and their counts alone" do
      check all(
              world <- Gen.world(),
              scope <- Gen.scope(),
              a <- Gen.condition(Item),
              b <- Gen.condition(Item),
              max_runs: @runs
            ) do
        insert(world)
        left = %Roost.Query{schema: Item, wheres: [a], order_by: [asc_nulls_last: :secret, asc: :id]}
        right = %Roost.Query{schema: Item, wheres: [b]}
        rows = Roost.all(@repo, scope, Parent, order_by: [:id], load: [:size, children: left, children: right])
        actual = for row <- rows, do: {row.id, row.size, Enum.map(row.children, & &1.id)}

        expected =
          for row <- Model.read(world, scope, Parent, {:lit, true}) do
            m = %Model{world: world, scope: scope, schema: Parent, row: row, mode: :scoped}
            {row.id, Model.eval(m, {:ref, [], :size}), Model.children(m, :children, [a, b], :secret)}
          end

        same!(Enum.sort(expected), actual, world, scope, left: a, right: b)
      end
    end

    property "only: answers what the rows of the same read would" do
      # Rounding of a mean is compared in the property on loaded fields.
      asked = fn schema ->
        derived = for d <- schema.__roost__(:derives), d.name not in [:mean, :mean_d], do: d.name
        schema.__schema__(:fields) ++ derived
      end

      check all(
              world <- Gen.world(),
              scope <- Gen.scope(),
              schema <- member_of([Item, Parent, Group]),
              e <- Gen.condition(schema),
              fields <- list_of(member_of(asked.(schema)), min_length: 1, max_length: 5),
              limit <- member_of([nil, nil, 0, 1, 2]),
              offset <- member_of([nil, 0, 1, 3]),
              max_runs: 2 * @runs
            ) do
        insert(world)
        order = [desc: :id]
        rows = world |> Model.read(scope, schema, e) |> Enum.sort_by(& &1.id, :desc)
        rows = Enum.drop(rows, offset || 0)
        rows = if limit, do: Enum.take(rows, limit), else: rows
        read = fn opts -> Roost.all(@repo, scope, schema, [where: e, limit: limit, offset: offset] ++ opts) end

        same!(length(rows), read.(only: :count), world, scope, count: e)
        same!(rows != [], read.(only: :any?), world, scope, any?: e)
        same!(Enum.map(rows, & &1.id), read.(only: :id, order_by: order), world, scope, id: e)

        answers = read.(only: fields, order_by: order)
        assert length(answers) == length(rows)

        for {row, answer} <- Enum.zip(rows, answers), name <- fields do
          assert Enum.sort(Map.keys(answer)) == fields |> Enum.uniq() |> Enum.sort()
          m = %Model{world: world, scope: scope, schema: schema, row: row, mode: :scoped}
          {expected, actual} = {Model.eval(m, {:ref, [], name}), Map.fetch!(answer, name)}
          type = schema.__schema__(:type, name) || schema.__schema__(:virtual_type, name)

          unless Model.same?(expected, actual, type),
            do: same!(expected, actual, world, scope, [{name, {:ref, [], name}}])
        end
      end
    end

    property "parent() names the row one step out, at any depth, in reads, rules and writes" do
      import Roost.Expr, only: [expr: 1]

      nested = [
        expr(exists(parents, exists(items, parent(score) == n and parent(parent(level)) >= n))),
        expr(exists(parents, not exists(items, parent(parent(name)) == s or parent(open)))),
        expr(count(parents, count(items, n > parent(score)) >= parent(level)) >= 1),
        expr(exists(parents, parent(exists(parents, parent(level) == score)) and score != parent(level))),
        expr(exists(parents, not parent(exists(parents, open)) or not parent(quiet?))),
        expr(exists(parents, not exists(items, not parent(exists(items, parent(score) == n)) and b))),
        expr(max(parents.score, name == parent(name) or parent(count(parents)) > size) > level),
        expr(exists(parents, sum(items.weight, parent(group.level) <= n and parent(parent(open))) > 0))
      ]

      check all(world <- Gen.world(), scope <- Gen.scope(), e <- member_of(nested), other <- Gen.condition(Group)) do
        insert(world)

        for e <- [e, {:op, :not, [e]}, {:op, :or, [e, other]}] do
          expected = world |> Model.read(scope, Group, e) |> ids()
          same!(expected, @repo |> Roost.all(scope, Group, where: e) |> ids(), world, scope, where: e)
          assert length(Roost.all(@repo, scope, Group, where: e, limit: 100)) == length(expected)

          # The same as the guard of a write, which reads it as a rule does.
          allowed = for r <- world[Group], Model.allowed?(world, scope, Group, :change_group, r, e), do: r.id
          id = hd(world[Group]).id
          same!(id in allowed, Roost.can?(@repo, scope, Group, :change_group, id, e), world, scope, can?: e)
          {result, _} = {Roost.update(@repo, scope, Group, :change_group, id, where: e, set: [name: "w"]), nil}
          same!(id in allowed, match?({:ok, _}, result), world, scope, update: e)
          insert(world)
        end
      end
    end

    property "a loaded field has the value the model computes" do
      check all(world <- Gen.world(), scope <- Gen.scope(), max_runs: @runs) do
        insert(world)

        # Run the same Parent projections grouped and correlated.
        for schema <- [Item, Parent, Group],
            limit <- if(schema == Parent, do: [nil, length(world[Parent])], else: [nil]) do
          fields = schema.__schema__(:fields) -- [:id]
          derived = Enum.map(schema.__roost__(:derives), & &1.name)
          readable = Model.read(world, scope, schema, {:lit, true})
          loaded = @repo |> Roost.all(scope, schema, load: derived, limit: limit) |> Map.new(&{&1.id, &1})

          for row <- readable, name <- fields ++ derived do
            m = %Model{world: world, scope: scope, schema: schema, row: row, mode: :scoped}
            expected = Model.eval(m, {:ref, [], name})
            actual = loaded |> Map.fetch!(row.id) |> Map.fetch!(name)
            type = schema.__schema__(:type, name) || schema.__schema__(:virtual_type, name)

            if name in [:mean, :mean_d] and is_float(expected) and is_float(actual) do
              # The inputs are bounded halves. Native averages can round a
              # recurring fraction differently. Still check exact halves exactly.
              if trunc(expected * 2) == expected * 2,
                do: assert(expected == actual),
                else: assert_in_delta(expected, actual, 1.0e-14)
            else
              unless Model.same?(expected, actual, type),
                do: same!(expected, actual, world, scope, [{name, {:ref, [], name}}])
            end
          end
        end
      end
    end

    property "can, can? and a guarded write agree with the model" do
      check all(
              world <- Gen.world(),
              scope <- Gen.scope(),
              guard <- Gen.condition(Item),
              target <- Gen.condition(Item),
              max_runs: @runs
            ) do
        insert(world)
        allowed = for r <- world[Item], Model.allowed?(world, scope, Item, :edit, r, guard), do: r.id
        readable = world |> Model.read(scope, Item, {:lit, true}) |> ids()

        rows = Roost.all(@repo, scope, Item, load: [can: [edit: guard]])
        assert Enum.all?(rows, &is_boolean(&1.can.edit))
        loaded = for r <- rows, r.can.edit, do: r.id
        same!(Enum.filter(allowed, &(&1 in readable)), Enum.sort(loaded), world, scope, can: guard)

        id = hd(world[Item]).id
        same!(id in allowed, Roost.can?(@repo, scope, Item, :edit, id, guard), world, scope, can?: guard)

        # The filter is the caller's, so it sees readable rows with their masks; the guard is a rule.
        chosen = world |> Model.read(scope, Item, target) |> ids()
        {:ok, count} = Roost.update(@repo, scope, Item, :edit, [where: target], where: guard, set: [note: "written"])
        written = from(i in Item, where: i.note == "written", select: i.id) |> @repo.all(trusted: true) |> Enum.sort()
        same!(Enum.filter(allowed, &(&1 in chosen)), written, world, scope, guard: guard, target: target)
        assert count == length(written)
      end
    end

    # Declared writes, one at a time, against Roost.Test.Model.Call.
    property "a call does to the rows, returns and announces what the model says" do
      check all(world <- Gen.world(), scope <- Gen.scope(), call <- Gen.call(@ops, world, scope), max_runs: 5 * @runs) do
        insert(world)
        flush()
        preview!(call, scope, world)
        answer = answer(call, scope)
        rows = Map.new(world, fn {schema, _} -> {schema, @repo.all(schema, trusted: true)} end)
        new = Enum.map(rows[call.op.schema], & &1.id) -- Enum.map(world[call.op.schema], & &1.id)
        assert length(new) <= 1

        case Call.run(world, call.op, scope, call.rows, call.given, List.first(new)) do
          :raises ->
            told!(call, scope, world, :raises, answer, answer == :raises)
            told!(call, scope, world, world, rows, same_rows?(world, rows))
            assert flush() == []

          {result, after_, events} ->
            told!(call, scope, world, result, answer, same_result?(result, answer, call.op.schema))
            told!(call, scope, world, after_, rows, same_rows?(after_, rows))
            sent = flush()

            told!(
              call,
              scope,
              world,
              events,
              sent,
              length(events) == length(sent) and Enum.all?(Enum.zip(events, sent), &same_event?/1)
            )

            whole_seconds!(call, scope, world, after_)
        end
      end
    end

    # Several calls, with transact/1 among them, against Roost.Test.Model.Script.
    property "calls in a row and in transactions do what the model says" do
      check all(world <- Gen.world(), steps <- Gen.script(@ops, world), max_runs: 2 * @runs) do
        insert(world)
        flush()
        Process.put(:log, [])
        steps = Gen.callbacks(steps)
        Enum.each(steps, &outermost/1)
        log = Enum.reverse(Process.get(:log))
        sent = flush()
        rows = Map.new(world, fn {schema, _} -> {schema, @repo.all(schema, trusted: true)} end)

        {expected, after_, events} = Script.run(world, steps, log)
        scripted!(steps, world, expected, log, same_log?(expected, log))
        scripted!(steps, world, after_, rows, same_rows?(after_, rows))
        same? = length(events) == length(sent) and Enum.all?(Enum.zip(events, sent), &same_event?/1)
        scripted!(steps, world, events, sent, same?)
      end
    end

    defp outermost(step) do
      perform(step)
    rescue
      RuntimeError -> :ok
    end

    defp perform({:call, scope, call}), do: record(answer(call, scope))

    defp perform({:after_commit, _} = marker) do
      record(Roost.Transaction.after_commit(@repo, fn -> send(self(), {:roost_event, marker}) end))
    end

    defp perform({:transact, steps, :rescued}) do
      record(
        try do
          transact(steps, :raise)
        rescue
          RuntimeError -> {:error, :rescued}
        end
      )
    end

    defp perform({:transact, steps, ending}), do: record(transact(steps, ending))

    defp transact(steps, ending) do
      @ops.transact(fn ->
        failed = Enum.find_value(steps, fn step -> if stops?(step, answer = perform(step), ending), do: answer end)

        case ending do
          :ok -> {:ok, :done}
          :with -> failed || {:ok, :done}
          :mine -> {:error, :mine}
          :raise -> raise "the function given to transact/1"
        end
      end)
    end

    # After a failure nothing more may be asked of the database. Invalid input is found before it is.
    defp stops?({:call, _, _}, {:error, %Ecto.Changeset{}}, ending), do: ending == :with
    defp stops?(_step, answer, _ending), do: match?({:error, _}, answer)

    defp record(answer) do
      {:message_queue_len, arrived} = Process.info(self(), :message_queue_len)
      Process.put(:log, [{answer, arrived} | Process.get(:log)])
      answer
    end

    defp same_log?(expected, log) do
      length(expected) == length(log) and
        Enum.all?(Enum.zip(expected, log), fn {{answer, arrived}, {actual, actually}} ->
          arrived == actually and
            case answer do
              {result, schema} when is_tuple(result) -> same_result?(result, actual, schema)
              {:error, {:invalid, _}} -> same_result?(answer, actual, nil)
              answer -> answer == actual
            end
        end)
    end

    defp scripted!(steps, world, expected, actual, same?) do
      unless same? do
        rows = for {schema, rows} <- world, r <- rows, do: {schema, Map.take(r, schema.__schema__(:fields))}

        flunk("""
        #{Enum.map_join(steps, "\n", &told/1)}
        model: #{inspect(expected, limit: :infinity)}
        roost: #{inspect(actual, limit: :infinity)}
        rows:  #{inspect(rows, pretty: true, limit: :infinity)}
        """)
      end
    end

    defp told({:call, scope, call}),
      do: "#{call.op.name} #{inspect(call.rows)} #{inspect(call.given)} by #{inspect(scope.actor)} of #{scope.tenant}"

    defp told({:after_commit, tag}), do: "after_commit #{inspect(tag)}"
    defp told({:transact, steps, ending}), do: "transact, then #{ending} [#{Enum.map_join(steps, "; ", &told/1)}]"

    # The form sees every input and every error, even when the call itself
    # would fail for a different reason, such as the shape of its target.
    defp preview!(call, scope, world) do
      form = @ops.changeset(call.op.name, scope, call.input)

      case Call.input(call.op, call.given) do
        {:ok, args, _} ->
          same =
            Enum.all?(args, fn {key, value} ->
              if is_struct(form.data),
                do: Map.has_key?(form.types, key) and Map.has_key?(form.params, Atom.to_string(key)),
                else: Ecto.Changeset.get_field(form, key) == value
            end)

          told!(call, scope, world, {:valid, args}, form, form.valid? and same)

        {:invalid, keys} ->
          expected = {:error, {:invalid, Enum.sort(Enum.uniq(keys))}}
          told!(call, scope, world, expected, form, same_result?(expected, {:error, form}, nil))
      end
    end

    defp answer(call, scope) do
      args = if call.op.kind == :create, do: [scope, call.input], else: [scope, call.target, call.input]

      try do
        apply(@ops, call.op.name, args)
      rescue
        ArgumentError -> :raises
      end
    end

    defp flush do
      receive do
        {:roost_event, event} -> [event | flush()]
      after
        0 -> []
      end
    end

    defp told!(call, scope, world, expected, actual, same?) do
      unless same? do
        rows = for {schema, rows} <- world, r <- rows, do: {schema, Map.take(r, schema.__schema__(:fields))}

        flunk("""
        #{call.op.kind} #{call.op.name}, target #{inspect(call.target)}, input #{inspect(call.input)}
        read as #{inspect(call.rows)}, #{inspect(call.given)}
        model: #{inspect(expected, limit: :infinity)}
        roost: #{inspect(actual, limit: :infinity)}
        scope: #{inspect(scope)}
        rows:  #{inspect(rows, pretty: true, limit: :infinity)}
        """)
      end
    end

    defp same_result?({:ok, expected}, {:ok, actual}, schema), do: same_answer?(expected, actual, schema)

    defp same_result?({:error, {:invalid, fields}}, {:error, %Ecto.Changeset{valid?: false} = cs}, _),
      do: cs.errors |> Keyword.keys() |> Enum.uniq() |> Enum.sort() == fields

    defp same_result?(expected, actual, _schema), do: expected == actual

    defp same_answer?(list, actual, schema) when is_list(list),
      do:
        is_list(actual) and length(list) == length(actual) and
          Enum.all?(Enum.zip(list, actual), fn {e, a} -> same_answer?(e, a, schema) end)

    defp same_answer?({tag, row}, actual, schema) when tag in [:written, :kept],
      do: match?({^tag, _}, actual) and same_answer?(row, elem(actual, 1), schema)

    defp same_answer?({:row, row}, actual, schema) do
      is_struct(actual, schema) and same_row?(row, actual, schema) and
        Enum.all?(schema.__roost__(:derives), fn %{name: name, type: type} ->
          case Map.fetch(row, name) do
            {:ok, expected} -> Model.same?(expected, Map.fetch!(actual, name), type)
            :error -> is_struct(Map.fetch!(actual, name), Roost.NotLoaded)
          end
        end)
    end

    defp same_answer?({:not_visible, id}, actual, _), do: actual == %Roost.NotVisible{id: id}
    defp same_answer?({:deleted, id}, actual, _), do: actual == {:deleted, id}
    defp same_answer?({:count, n}, actual, _), do: actual == n

    defp same_row?(expected, actual, schema),
      do:
        Enum.all?(
          schema.__schema__(:fields),
          &Model.same?(Map.fetch!(expected, &1), Map.fetch!(actual, &1), schema.__schema__(:type, &1))
        )

    defp same_rows?(expected, actual) do
      Enum.all?(expected, fn {schema, rows} ->
        by_id = Map.new(actual[schema], &{&1.id, &1})
        ids(rows) == ids(actual[schema]) and Enum.all?(rows, &same_row?(&1, by_id[&1.id], schema))
      end)
    end

    defp same_event?({{:after_commit, _} = expected, sent}), do: expected == sent
    defp same_event?({_, {:after_commit, _}}), do: false

    defp same_event?({e, sent}) do
      {e.operation, e.kind, e.schema, e.tenant, e.actor} ==
        {sent.operation, sent.kind, sent.schema, sent.tenant, sent.actor} and
        Enum.sort(sent.ids) == e.rows |> Map.keys() |> Enum.sort() and length(sent.rows) == map_size(e.rows) and
        Enum.all?(sent.rows, &same_row?(e.rows[&1.id], &1, e.schema)) and same_answer?(e.result, sent.result, e.schema)
    end

    # Ecto cuts a fraction when it loads a row, so one that was stored is only seen by asking for it.
    defp whole_seconds!(call, scope, world, after_) do
      for row <- after_[Item], {field, v} <- [at: row.at, naive: row.naive], v != nil do
        found = @repo.exists?(from(i in Item, where: i.id == ^row.id and field(i, ^field) == ^v), trusted: true)
        told!(call, scope, world, {field, v}, :stored_otherwise, found)
      end
    end

    property "explain, can? and a read by key agree with the model on a declared operation" do
      domain = Module.concat(Roost.Test.Model.Reads, unquote(name))

      check all(world <- Gen.world(), scope <- Gen.scope(), max_runs: @runs) do
        insert(world)
        guard = domain.__roost__(:operation, :edit).where
        row = hd(world[Item])
        allowed = Model.allowed?(world, scope, Item, :edit, row, guard)
        {:ok, edit} = Roost.explain(domain, scope, :edit, row.id)
        same!({allowed, allowed}, {edit.allowed?, domain.can?(scope, :edit, row.id)}, world, scope, edit: guard)

        filter = domain.__roost__(:operation, :get).where
        readable = row.id in (world |> Model.read(scope, Item, filter) |> ids())
        {:ok, get} = Roost.explain(domain, scope, :get, row.id)
        found = match?({:ok, _}, domain.get(scope, row.id))
        same!({readable, readable}, {get.allowed?, found}, world, scope, get: filter)

        # The same filter, under the rule of a write.
        editable = row.id in (world |> Model.read(scope, Item, filter, %{}, :edit) |> ids())
        {:ok, get} = Roost.explain(domain, scope, :get_editable, row.id)

        found =
          {match?({:ok, _}, domain.get_editable(scope, row.id)),
           domain.get_editable(scope, row.id, only: :id) == {:ok, row.id}}

        same!({editable, {editable, editable}}, {get.allowed?, found}, world, scope, get_editable: filter)
      end
    end

    property "read inputs bind only the declared filter, for rows, pages, projections and lookups" do
      import Roost.Expr, only: [expr: 1]
      domain = Module.concat(Roost.Test.Model.Reads, unquote(name))
      filter = expr(n >= arg.floor and not (secret == arg.omit) and (is_nil(arg.ids) or id in arg.ids))

      check all(
              world <- Gen.world(),
              scope <- Gen.scope(),
              {params, args} <- Gen.read_inputs(),
              max_runs: @runs
            ) do
        insert(world)
        expected = world |> Model.read(scope, Item, filter, args, :edit) |> ids()
        {:ok, rows} = domain.matching(scope, params, only: :id)
        same!(expected, rows, world, scope, matching: filter)

        # A report may compose Ecto around the same source. Even dropping
        # every outer restriction leaves the scoped filter and masks in force.
        {:ok, query} = domain.matching(scope, params, only: :query)
        report = from(i in query, or_where: true, order_by: i.id, select: {i.id, i.secret})
        visible = Model.read(world, scope, Item, filter, args, :edit)
        m = %Model{world: world, scope: scope, schema: Item, mode: :scoped}
        projected = for row <- visible, do: {row.id, Model.eval(%{m | row: row}, {:ref, [], :secret})}
        same!(Enum.sort(projected), @repo.all(report), world, scope, report: filter)

        # A second, caller-supplied filter is conjoined. A missing secret, including a
        # masked one, is never evidence for equality.
        {:ok, page} = domain.matching(scope, params, where: expr(id > 1), page: [limit: 2])
        first = expected |> Enum.filter(&(&1 > 1)) |> Enum.take(2)
        same!(first, ids(page.entries), world, scope, matching: filter)

        key = hd(world[Item]).id
        {:ok, why} = Roost.explain(domain, scope, :match, key, params)
        found = domain.match(scope, key, params, only: :id)
        want = if key in expected, do: {:ok, key}, else: {:error, :not_found}
        same!({key in expected, want}, {why.allowed?, found}, world, scope, match: filter)
      end
    end

    property "a read under an ability of its own returns the rows and values the model does" do
      domain = Module.concat(Roost.Test.Model.Reads, unquote(name))
      load = [:weight, :family, :calm?, :seen]

      check all(world <- Gen.world(), scope <- Gen.scope(), e <- Gen.condition(Item), max_runs: @runs) do
        insert(world)
        expected = Model.read(world, scope, Item, e, %{}, :edit)
        rows = domain.editable(scope, where: e, load: [:parent | load])
        same!(ids(expected), ids(rows), world, scope, editable: e)

        rows = Map.new(rows, &{&1.id, &1})
        parents = world |> Model.read(scope, Parent, {:lit, true}) |> ids()

        for row <- expected, name <- [:secret, :mood | load] do
          m = %Model{world: world, scope: scope, schema: Item, row: row, mode: :scoped}
          type = Item.__schema__(:type, name) || Item.__schema__(:virtual_type, name)
          {expected, actual} = {Model.eval(m, {:ref, [], name}), Map.fetch!(rows[row.id], name)}

          unless Model.same?(expected, actual, type),
            do: same!(expected, actual, world, scope, [{name, {:ref, [], name}}])

          # What a load follows is read under its own :read.
          assert is_nil(rows[row.id].parent) == row.parent_id not in parents
        end

        first = domain.editable(scope, page: [limit: 2])
        rest = if first.after, do: domain.editable(scope, page: [limit: 100, after: first.after]).entries, else: []
        all = world |> Model.read(scope, Item, {:lit, true}, %{}, :edit) |> ids()
        same!(all, Enum.map(first.entries ++ rest, & &1.id), world, scope, pages: {:lit, true})
      end
    end

    if name == Postgres do
      # Calls by callers who do not wait for each other. PostgreSQL runs each statement on what was committed when
      # it began, and looks again at a row it had to wait for. For calls that each write one named row that has
      # to be as good as one after another: the answers, the rows and the events are those of some order.
      #
      # Two things are not promised, and left out. A write over a filter can miss a row that comes to match
      # while it runs, and a condition on a related row sees that row as it was when the statement began.
      property "calls at the same time do what the model says of them in some order" do
        id = "pause #{inspect(__MODULE__)}"
        :telemetry.attach(id, [:roost, :test, :pg_repo, :query], &__MODULE__.pause/4, nil)
        on_exit(fn -> :telemetry.detach(id) end)

        check all(
                world <- Gen.world(),
                world = Map.update!(world, Item, &Enum.take(&1, 2)),
                steps <- Gen.at_once(@ops, world),
                max_runs: 5 * @runs
              ) do
          insert(world)
          ran = steps |> Enum.map(&Task.async(fn -> alone(&1) end)) |> Task.await_many(20_000)
          rows = Map.new(world, fn {schema, _} -> {schema, @repo.all(schema, trusted: true)} end)
          answers = for {_, log, sent} <- ran, do: {Enum.map(log, &elem(&1, 0)), sent}
          scripted!(steps, world, :no_order, {answers, rows}, explained?(world, ran, rows))
        end
      end

      # Between two statements of a call another one gets its turn.
      def pause(_, _, _, _), do: if(Process.get(:pause), do: Process.sleep(Enum.random([0, 0, 1, 2, 4])))

      defp alone(step) do
        Process.put(:pause, true)
        Process.put(:log, [])
        outermost(step)
        {step, Enum.reverse(Process.get(:log)), flush()}
      end

      defp explained?(world, [], rows), do: same_rows?(world, rows)

      defp explained?(world, ran, rows) do
        Enum.any?(ran, fn {step, log, sent} = this ->
          {expected, after_, events} = Script.run(world, [step], log)

          (same_log?(expected, log) or both_refused?(expected, log)) and length(events) == length(sent) and
            Enum.all?(Enum.zip(events, sent), &same_event?/1) and explained?(after_, List.delete(ran, this), rows)
        end)
      end

      # Why a write was refused is asked after it, so the reason may be of a later moment.
      @refusals [:not_found, :not_allowed, :forbidden, :conflict]
      defp both_refused?([{{{:error, a}, _}, _}], [{{:error, b}, _}]), do: a in @refusals and b in @refusals
      defp both_refused?(_, _), do: false

      property "a locking query returns the rows the plain one does" do
        check all(world <- Gen.world(), scope <- Gen.scope(), e <- Gen.condition(Item), max_runs: @runs) do
          insert(world)
          expected = world |> Model.read(scope, Item, e) |> ids()

          {:ok, actual} =
            @repo.transaction(fn ->
              @repo.all(from(i in Roost.query(scope, Item, where: e, lock: "FOR UPDATE"), select: i.id))
            end)

          same!(expected, Enum.sort(actual), world, scope, where: e)

          # A read that locks: the same rows, values and order, and one of them by its key.
          fields = Item.__schema__(:fields)
          plain = Roost.all(@repo, scope, Item, where: e, order_by: [:n, :id], limit: 3, only: fields)
          options = [where: e, order_by: [:n, :id], limit: 3, lock: true]
          id = hd(world[Item]).id

          {:ok, {rows, answers, one}} =
            @repo.transaction(fn ->
              {Roost.all(@repo, scope, Item, options), Roost.all(@repo, scope, Item, [only: fields] ++ options),
               Roost.get_by(@repo, scope, Item, :id, id, where: e, lock: :skip_locked)}
            end)

          same!(plain, answers, world, scope, locked: e)
          same!(plain, Enum.map(rows, &Map.take(&1, fields)), world, scope, locked: e)
          same!(id in expected, match?({:ok, _}, one), world, scope, by_key: e)
        end
      end
    end

    # One hidden column may change what a caller sees, and stays as it is here: `pin`, which the read
    # rule itself asks about.
    property "a hidden value changes nothing a caller can see" do
      check all(
              world <- Gen.world(),
              scope <- Gen.scope(),
              e <- Gen.condition(Item),
              p <- Gen.condition(Parent),
              max_runs: @runs
            ) do
        scope = put_in(scope.actor.admin, false)

        other =
          world
          |> Map.update!(Item, fn rows ->
            Enum.map(rows, fn
              %{b: true} = row -> %{row | note: "other"}
              row -> %{row | note: "other", secret: 99, mood: :gone}
            end)
          end)
          |> Map.update!(Parent, fn rows -> Enum.map(rows, &if(&1.name == "a", do: &1, else: %{&1 | score: 99})) end)

        see = fn world ->
          insert(world)
          load = [:weight, :family, parent: [:size, :top, :secrets, :best], can: [:edit]]

          {Roost.all(@repo, scope, Item, where: e, load: load, order_by: [:secret, :id]),
           Roost.all(@repo, scope, Parent, where: p, load: [:items, :busy?, :secrets, :best], order_by: [:score, :id])}
        end

        {items, _} = seen = see.(world)
        # A mask must not cost a column its type: an enum would come back as text.
        assert Enum.all?(items, &(&1.mood in [nil, :new, :live, :gone]))
        same!(seen, see.(other), world, scope, items: e, parents: p)
      end
    end

    property "pages, joined, are the sorted list" do
      columns =
        [
          :n,
          :x,
          :rate,
          :s,
          :b,
          :st,
          :mood,
          :at,
          :at_us,
          :naive,
          :naive_us,
          :day,
          :t,
          :secret,
          :weight,
          :family,
          :plain,
          :late?,
          :due,
          :seen,
          :since,
          :local,
          :total
        ]

      directions = [:asc, :desc, :asc_nulls_first, :asc_nulls_last, :desc_nulls_first, :desc_nulls_last]

      check all(
              world <- Gen.world(),
              scope <- Gen.scope(),
              order <- uniq_list_of({member_of(directions), member_of(columns)}, uniq_fun: &elem(&1, 1), max_length: 3),
              size <- integer(1..3),
              max_runs: @runs
            ) do
        insert(world)
        sorted = Roost.all(@repo, scope, Item, order_by: order ++ [asc: :id]) |> Enum.map(& &1.id)

        paged =
          Stream.unfold(:first, fn
            nil ->
              nil

            cursor ->
              page = if cursor == :first, do: [limit: size], else: [limit: size, after: cursor]
              page = Roost.page(@repo, scope, Item, order_by: order, page: page)
              {Enum.map(page.entries, & &1.id), page.after}
          end)
          |> Enum.take(20)
          |> Enum.concat()

        same!(sorted, paged, world, scope, order: {:lit, {order, size}})
      end
    end
  end
end

defmodule Roost.PropertyTest.Masks do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Roost.Test.Model
  alias Roost.Test.Model.{Gen, Group, Item, Parent}

  # A law of the model itself, with no database: there is one meaning of an expression, and a mode
  # only chooses the world it is read in.
  property "a caller's filter means what a rule means over the world the caller sees" do
    check all(
            world <- Gen.world(),
            scope <- Gen.scope(),
            schema <- member_of([Item, Parent, Group]),
            e <- filter(Gen.condition(schema), &(not hidden_aggregate?(&1)), 100),
            max_runs: 500
          ) do
      seen = Model.seen(world, scope)

      over = fn row ->
        Model.holds?(%Model{world: seen, scope: scope, schema: schema, row: row, mode: :trusted}, e)
      end

      expected = for row <- seen[schema], over.(row), do: row.id
      actual = world |> Model.read(scope, schema, e) |> Enum.map(& &1.id)
      assert {Roost.Expr.format(e), actual} == {Roost.Expr.format(e), expected}
    end
  end

  defp hidden_aggregate?({:agg, _fun, :items, field, _}) when field in [:secret, :pin], do: true
  defp hidden_aggregate?({:ref, _, name}) when name in [:secrets, :best], do: true
  defp hidden_aggregate?(e) when is_tuple(e), do: e |> Tuple.to_list() |> Enum.any?(&hidden_aggregate?/1)
  defp hidden_aggregate?(list) when is_list(list), do: Enum.any?(list, &hidden_aggregate?/1)
  defp hidden_aggregate?(_), do: false
end

defmodule Roost.PropertyTest.Coverage do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Roost.Test.Model.{Call, Gen, Script}

  @ops Roost.Test.Model.Ops.Sqlite

  # What a write may answer. A generator that drifts away from one of these tests less than before
  # and stays green, so count them.
  @outcomes [:raises, :invalid, :not_found, :not_allowed, :forbidden, :conflict, :ensure_failed] ++
              [:row, :not_visible, :deleted, :count, :no_rows, :list, :list_with_not_visible] ++
              [:written, :inserted, :reported_kept, :kept, :left_by_where, :replaced, :met_and_refused]

  test "generated calls reach every outcome" do
    {:ok, tally} = Agent.start_link(fn -> %{} end)

    check all(
            world <- Gen.world(),
            scope <- Gen.scope(),
            call <- Gen.call(@ops, world, scope),
            max_runs: 2000,
            initial_seed: 1
          ) do
      answer = Call.run(world, call.op, scope, call.rows, call.given, :new)
      met = if call.op.kind == :create and call.op.conflict != [], do: met(answer, world, call), else: []

      for outcome <- [outcome(answer) | met],
          do: Agent.update(tally, &Map.update(&1, outcome, 1, fn n -> n + 1 end))
    end

    seen = Agent.get(tally, & &1)
    rare = for o <- @outcomes, Map.get(seen, o, 0) < 4, do: {o, Map.get(seen, o, 0)}
    assert rare == [], "of 2000 generated calls too few end in #{inspect(rare)}; all: #{inspect(seen)}"
  end

  # What can become of a transaction, and what may stand in one.
  @transactions [:commits_several_writes, :commits_after_invalid_input, :commits_a_nested_one, :fails_and_goes_on] ++
                  [:returns_an_error, :returns_invalid_input_after_a_write, :undoes_writes, :fails_in_a_nested_one] ++
                  [:raises, :raises_after_a_write, :rescues_a_nested_one] ++
                  [:is_followed_by_a_write, :sees_another_tenant]

  test "generated scripts reach every end of a transaction" do
    {:ok, tally} = Agent.start_link(fn -> %{} end)

    check all(world <- Gen.world(), steps <- Gen.script(@ops, world), max_runs: 750, initial_seed: 1) do
      for {{:transact, inner, ending} = step, i} <- Enum.with_index(steps) do
        {log, after_, events} = Script.run(world, [step], [])
        {answer, _} = List.last(log, {:raised, 0})
        before = Enum.drop(log, -1)
        wrote? = Enum.any?(log, &match?({{{:ok, r}, _}, _} when r not in [[], {:count, 0}], &1))
        nested? = Enum.any?(inner, &match?({:transact, _, _}, &1))
        invalid? = Enum.any?(log, &match?({{{:error, {:invalid, _}}, _}, _}, &1))
        later = steps |> Enum.drop(i + 1) |> Enum.any?(&match?({_, _, [_ | _]}, Script.run(after_, [&1], [])))
        raised? = ending == :raise and answer not in [{:ok, :done}] and not match?({:error, _}, answer)

        kinds = [
          commits_several_writes: answer == {:ok, :done} and length(events) > 1,
          commits_after_invalid_input: answer == {:ok, :done} and invalid? and events != [],
          commits_a_nested_one: answer == {:ok, :done} and nested? and events != [],
          fails_and_goes_on: answer == {:error, :rollback},
          returns_an_error: match?({:error, reason} when is_atom(reason), answer) and ending == :with,
          returns_invalid_input_after_a_write: match?({:error, {:invalid, _}}, answer) and wrote?,
          undoes_writes: match?({:error, _}, answer) and wrote?,
          fails_in_a_nested_one: Enum.any?(before, &match?({{:error, reason}, _} when is_atom(reason), &1)),
          raises: raised?,
          raises_after_a_write: raised? and wrote?,
          rescues_a_nested_one: Enum.any?(before, &match?({{:error, :rescued}, _}, &1)),
          is_followed_by_a_write: answer != {:ok, :done} and later,
          sees_another_tenant: Enum.any?(inner, &match?({:call, %{tenant: 2}, _}, &1))
        ]

        for {kind, true} <- kinds, do: Agent.update(tally, &Map.update(&1, kind, 1, fn n -> n + 1 end))
      end
    end

    seen = Agent.get(tally, & &1)
    rare = for k <- @transactions, Map.get(seen, k, 0) < 5, do: {k, Map.get(seen, k, 0)}
    assert rare == [], "of 750 generated scripts too few have #{inspect(rare)}; all: #{inspect(seen)}"
  end

  # What became of the row a create with conflict: found.
  defp met({{:ok, _}, _, []}, _world, call), do: if(call.op.replace == [], do: [:kept], else: [:left_by_where])

  defp met({{:ok, _}, _, [%{rows: rows}]}, _world, _call),
    do: if(is_map_key(rows, :new), do: [:inserted], else: [:replaced])

  defp met({{:error, reason}, _, _}, world, call) when is_atom(reason) do
    there = for %{tenant_id: 1, code: code} <- world[call.op.schema], code != nil, do: {:ok, code}
    if call.given[:code] in there, do: [:met_and_refused], else: []
  end

  defp met(_, _, _), do: []

  defp outcome(:raises), do: :raises
  defp outcome({{:error, {:invalid, _}}, _, _}), do: :invalid
  defp outcome({{:error, reason}, _, _}), do: reason
  defp outcome({{:ok, {:count, n}}, _, _}), do: if(n == 0, do: :no_rows, else: :count)
  defp outcome({{:ok, {:kept, _}}, _, _}), do: :reported_kept
  defp outcome({{:ok, {kind, _}}, _, _}), do: kind
  defp outcome({{:ok, []}, _, _}), do: :no_rows

  defp outcome({{:ok, list}, _, _}),
    do: if(List.keymember?(list, :not_visible, 0), do: :list_with_not_visible, else: :list)

  test "a transition is the where: and set: its declaration says" do
    import Roost.Expr, only: [expr: 1]
    advance = @ops.__roost__(:operation, :advance)
    assert {advance.where, advance.set} == {expr(n in [0, 1]), [n: expr(arg.k)]}
    finish = @ops.__roost__(:operation, :finish)
    assert {finish.where, finish.set} == {expr(st in [:new, :live]), [st: :gone]}
    revive = @ops.__roost__(:operation, :revive)
    assert {revive.where, revive.set} == {expr(st in [:gone] and n > 0), [st: :live, at: expr(ago(n, :hour))]}
  end

  # What Roost.Options says may stand together, against what the operations above declare. Only the
  # validate: of a hard delete never stands without args:, because it has no other input to look at, and
  # where: and replace: in a create need what they are about. A description: is text that no call reads.
  test "every two options that may stand together do, and each stands without the other" do
    ops = @ops.__roost__(:operations)

    for form <- [:create, :update, :soft_delete, :delete] do
      options = Roost.Options.of(form) -- if(form == :create, do: [:description], else: [:set, :description])
      declared = for op <- ops, form(op) == form, do: Enum.filter(options, &has?(op, &1))

      missing =
        for a <- options, b <- options, a != b, Roost.Options.together?(form, a, b) do
          [
            if(not Enum.any?(declared, &(a in &1 and b in &1)), do: {a, :with, b}),
            if(
              {form, a, b} not in [
                {:delete, :validate, :args},
                {:create, :returns, :conflict},
                {:create, :replace, :conflict},
                {:create, :where, :conflict},
                {:create, :where, :replace}
              ] and
                not Enum.any?(declared, &(a in &1 and b not in &1)),
              do: {a, :without, b}
            )
          ]
        end

      assert {form, missing |> List.flatten() |> Enum.reject(&is_nil/1) |> Enum.uniq()} == {form, []}
    end

    for {option, values} <- [target: [:one, :many, :any], errors: [:readable, :opaque, :detailed]],
        kind <- [:update, :delete] do
      used = for op <- ops, op.kind == kind, uniq: true, do: Map.fetch!(op, option)
      assert {kind, option, values -- used} == {kind, option, []}
    end
  end

  defp form(%{soft?: true}), do: :soft_delete
  defp form(op), do: op.kind

  # Whether an operation was given an option, as far as its declaration still shows.
  defp has?(op, :returns), do: op.returns != :any
  defp has?(op, :target), do: op.target != :one
  defp has?(op, :errors), do: op.errors != :readable
  defp has?(op, :ability), do: op.ability != op.name
  defp has?(op, option), do: Map.fetch!(op, option) not in [nil, []]
end

defmodule Roost.PropertyTest.Source do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Roost.Test.Model.{Gen, Item, Parent}

  property "an expression prints as the source that builds it" do
    check all(schema <- member_of([Item, Parent]), e <- map(Gen.condition(schema), &written/1), max_runs: 500) do
      source = Roost.Expr.format(e)
      {built, _} = Code.eval_string("require Roost.Expr; Roost.Expr.expr(#{source})")
      assert {source, built} == {source, e}
    end
  end

  # A Decimal and a DateTime have no literal in the syntax: they are spliced in.
  # Nor can nil be written in a comparison or a list.
  defp written({:lit, nil}), do: {:lit, 1}
  defp written({:lit, v}) when is_list(v), do: {:lit, Enum.map(v, &elem(written({:lit, &1}), 1))}
  defp written({:lit, v}) when is_struct(v), do: {:lit, 0.5}
  defp written({:op, op, args}), do: {:op, op, Enum.map(args, &written/1)}
  defp written({:exists, rel, e}), do: {:exists, rel, written(e)}
  defp written({:parent, e}), do: {:parent, written(e)}
  defp written({:agg, fun, rel, field, e}), do: {:agg, fun, rel, field, e && written(e)}
  defp written(e), do: e
end
