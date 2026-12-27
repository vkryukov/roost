# Every test runs against SQLite, and against PostgreSQL too when ROOST_PG=1.
# Tests do not share state: the Helpdesk is rebuilt before each one.

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, SQLite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(RoostTest, name) do
    use ExUnit.Case, async: false

    import Roost.Expr
    import Roost.Test.Seed, only: [ids: 1, scope: 2, ticket: 4]
    require Ecto.Query

    alias Roost.Test.Helpdesk.{Rep, Ticket}
    alias Roost.Test.QueryCount

    @moduletag tags
    @repo repo

    setup do
      Roost.Test.Seed.seed(@repo)
    end

    defp all(scope, opts \\ []), do: Roost.all(@repo, scope, Ticket, opts)

    defp close(scope, target) do
      Roost.update(@repo, scope, Ticket, :close, target,
        where: expr(status == :open),
        set: [status: :closed, closed_at: expr(now()), version: expr(version + 1)]
      )
    end

    describe "reading under rules" do
      test "an admin reads the whole tenant and nothing else", c do
        assert ids(all(c.admin)) == ids([c.t1, c.t2, c.t3, c.t4, c.t6])
      end

      test "a rep reads their team's tickets", c do
        assert ids(all(c.rep)) == ids([c.t1, c.t2, c.t6])
      end

      test "nil never equals nil: a rep without a team reads nothing" do
        assert all(scope(%{id: 99, role: :rep, team: nil}, 1)) == []
      end

      test "forbid overrides permit: a suspended admin reads nothing" do
        assert all(scope(%{id: 0, role: :admin, suspended: true}, 1)) == []
      end

      test "a scope without a tenant reads nothing" do
        assert all(scope(%{id: 0, role: :admin}, nil)) == []
      end

      test "a rule's join never crosses tenants", c do
        smuggled = ticket(@repo, 1, "smuggled", c.zed)
        refute smuggled.id in ids(all(c.rep))
      end

      test "a read cannot borrow a write's rule", c do
        assert_raise ArgumentError, fn -> all(c.rep, ability: :close) end
      end
    end

    describe "the scope is trusted, declared input" do
      test "a rule that reads a missing actor fact raises" do
        missing = %{actor: %{id: 0, role: :admin, team: nil, expires_at: nil}, tenant: 1, now: Roost.Test.Seed.now()}
        assert_raise ArgumentError, fn -> all(missing) end
      end

      test "constants are compared by type, not structurally: an expired actor reads nothing" do
        assert all(scope(%{id: 0, role: :admin, expires_at: ~U[2026-01-31 00:00:00Z]}, 1)) == []
      end
    end

    describe "expressions" do
      test "filter on a derived field", c do
        assert ids(all(c.admin, where: expr(overdue?))) == [c.t1.id]
      end

      test "!= needs both sides, and not == does not: an unassigned ticket is not 'another team'", c do
        assert ids(all(c.admin, where: expr(rep.team != "billing"))) == [c.t3.id]
        assert ids(all(c.admin, where: expr("billing" != rep.team))) == [c.t3.id]
        assert ids(all(c.admin, where: expr(not (rep.team == "billing")))) == ids([c.t3, c.t4])
      end

      test "not(!=) is true of every row != is not", c do
        other = ids(all(c.admin, where: expr(rep.team != "billing")))
        rest = ids(all(c.admin, where: expr(not (rep.team != "billing"))))
        assert c.t4.id in rest
        assert Enum.sort(other ++ rest) == ids(all(c.admin))
      end

      test "a nil fact is a missing side of !=", c do
        nobody = %{c.admin | actor: %{c.admin.actor | id: nil}}
        assert all(nobody, where: expr(id != actor.id)) == []
        assert ids(all(nobody, where: expr(not (id == actor.id)))) == ids(all(c.admin))
      end

      test "comparing with nil raises, and names is_nil", c do
        missing = nil

        for build <- [
              fn -> expr(rep_id == ^missing) end,
              fn -> expr(^missing != rep_id) end,
              fn -> expr(rep_id < ^missing) end,
              fn -> expr(id in ^[c.t1.id, missing]) end,
              fn -> expr(id not in [1, ^missing]) end,
              fn -> expr(id in [missing]) end,
              fn -> expr(id not in [1, missing]) end
            ] do
          assert_raise ArgumentError, ~r/nil.*is_nil/, build
        end
      end

      test "a literal nil is refused when the expression is expanded" do
        for op <- ~w(== != < <= > >=), source <- ["rep_id #{op} nil", "nil #{op} rep_id"] do
          assert_raise ArgumentError, ~r/compares with nil.*is_nil/, fn ->
            Roost.Expr.build(Code.string_to_quoted!(source))
          end
        end

        assert_raise ArgumentError, ~r/nil in its list/, fn ->
          Roost.Expr.build(Code.string_to_quoted!("id not in [1, nil]"))
        end
      end

      test "in takes a list held in a fact, and its nil is never a member", c do
        with_teams = &%{c.admin | actor: Map.put(c.admin.actor, :teams, &1)}
        everything = ids(all(c.admin))

        for {teams, members} <- [
              {["tech"], [c.t3]},
              {["tech", nil], [c.t3]},
              {["billing", nil, "tech"], [c.t1, c.t2, c.t3, c.t6]},
              {[nil], []},
              {[], []},
              {nil, []}
            ] do
          scope = with_teams.(teams)
          assert ids(all(scope, where: expr(rep.team in actor.teams))) == ids(members)
          assert ids(all(scope, where: expr(rep.team not in actor.teams))) == everything -- ids(members)
          assert ids(all(scope, where: expr(rep.team not in ^expr(actor.teams)))) == everything -- ids(members)
        end

        # A column of the row takes the list as one parameter, and a scope fact works like an actor's.
        scope = Map.put(c.admin, :subjects, ["refund", nil, "crash"])
        assert ids(all(scope, where: expr(subject in scope.subjects))) == ids([c.t1, c.t3])
        assert ids(all(scope, where: expr(subject not in scope.subjects))) == ids([c.t2, c.t4, c.t6])
      end

      test "in between known values means a chain of ==", c do
        with_facts = fn x, list -> %{c.admin | actor: Map.merge(c.admin.actor, %{x: x, list: list})} end
        at = ~U[2026-01-01 00:00:00Z]
        later = ~U[2026-01-01 00:00:00.500000Z]

        for {x, list, member?} <- [
              {1, [1.0], true},
              {1, [2.0, nil], false},
              {at, [%{at | microsecond: {0, 6}}], true},
              {at, [later], false},
              {later, [at, later], true},
              {nil, [1.5], false}
            ] do
          scope = with_facts.(x, list)
          {yes, no} = if member?, do: {ids(all(c.admin)), []}, else: {[], ids(all(c.admin))}
          assert ids(all(scope, where: expr(actor.x in actor.list))) == yes
          assert ids(all(scope, where: expr(actor.x not in actor.list))) == no

          chain = list |> Enum.reject(&is_nil/1) |> Enum.map(&expr(actor.x == ^&1)) |> Enum.reduce(&expr(^&1 or ^&2))
          assert ids(all(scope, where: chain)) == yes
        end

        # Balanced: a chain this long would pass SQLite's limit on the depth of an expression.
        long = with_facts.(~D[2025-01-01], Enum.map(2..2000, &Date.add(~D[2025-01-01], &1)))
        assert all(long, where: expr(actor.x in actor.list)) == []
      end

      test "in between an atom and a string raises like ==, wherever the member stands", c do
        for {x, list} <- [{"banned", [:banned]}, {:banned, ["banned"]}, {"a", ["a", :b]}, {true, ["true"]}] do
          scope = %{c.admin | actor: Map.merge(c.admin.actor, %{x: x, list: list})}

          for e <- [expr(actor.x in actor.list), expr(actor.x not in actor.list)],
              do: assert_raise(ArgumentError, ~r/cannot compare/, fn -> all(scope, where: e) end)
        end
      end

      test "a fact after in that holds no list raises, without its value", c do
        for teams <- ["tech", MapSet.new(["tech"]), %{}] do
          scope = %{c.admin | actor: Map.put(c.admin.actor, :teams, teams)}

          error = assert_raise ArgumentError, fn -> all(scope, where: expr(rep.team in actor.teams)) end
          assert error.message =~ "actor.teams does not hold a list"
          refute error.message =~ "tech"
        end
      end

      test "the right side of in must be a list or a fact" do
        for source <- ["id in rep_id", "id not in rep.id", "id in 1", "id in count(x)", "id in coalesce(actor.a, 1)"] do
          assert_raise ArgumentError, ~r/right side of in must be a list/, fn ->
            Roost.Expr.build(Code.string_to_quoted!(source))
          end
        end

        for build <- [
              fn -> expr(subject in ^MapSet.new(["a"])) end,
              fn -> expr(subject not in ^"a") end,
              fn -> expr(id in ^expr(rep_id)) end
            ] do
          assert_raise ArgumentError, ~r/right side of in must be a list/, build
        end
      end

      test "an in built by hand over a column raises instead of recursing", c do
        e = {:op, :in, [{:ref, [], :id}, {:ref, [], :rep_id}]}
        assert_raise ArgumentError, ~r/in takes a list/, fn -> all(c.admin, where: e) end
      end

      test "!= between two known values folds like ==", c do
        assert all(c.admin, where: expr(actor.role != :admin)) == []
        assert ids(all(c.admin, where: expr(actor.role != :rep))) == ids(all(c.admin))
        assert ids(all(c.admin, where: expr(not (actor.role != :admin)))) == ids(all(c.admin))
      end

      test "not(...) of a compound expression", c do
        found = all(c.admin, where: expr(not (status == :open and rep.team == "billing")))
        assert ids(found) == ids([c.t3, c.t4, c.t6])
      end

      test "splice a value, test for nil, sort by a related field", c do
        sorted =
          all(c.admin,
            where: expr(status == ^:open and not is_nil(rep_id)),
            order_by: [desc: expr(rep.name), asc: :id]
          )

        assert Enum.map(sorted, & &1.id) == [c.t3.id, c.t1.id, c.t2.id]
      end

      test "an empty list matches nothing, and its negation everything", c do
        assert all(c.admin, where: expr(id in ^[])) == []
        assert ids(all(c.admin, where: expr(id not in ^[]))) == ids(all(c.admin))
      end
    end

    describe "derived fields and related data" do
      test "derived fields and a nested, authorized preload", c do
        assert {0, :ok} = QueryCount.count(@repo, fn -> :ok end)

        assert {2, [t]} =
                 QueryCount.count(@repo, fn ->
                   all(c.admin,
                     where: expr(subject == "refund"),
                     load: [:overdue?, :label, rep: [:open_tickets, :total_tickets, :busy?]]
                   )
                 end)

        assert {t.overdue?, t.label} == {true, "Ann: refund"}
        assert {t.rep.open_tickets, t.rep.total_tickets, t.rep.busy?} == {2, 3, true}
      end

      test "aggregates count only rows the actor may read", c do
        reps = Roost.all(@repo, c.rep, Rep, load: [:open_tickets], order_by: [asc: :name])
        assert Enum.map(reps, &{&1.name, &1.open_tickets}) == [{"Ann", 2}, {"Bob", 0}, {"Cy", 0}]
      end

      test "a derived field built from other derived fields", c do
        reps = Roost.all(@repo, c.admin, Rep, load: [:percent_open], order_by: [asc: :name])
        assert Enum.map(reps, &Float.round(&1.percent_open, 1)) == [66.7, 100.0, 0.0]
      end

      test "filter on an aggregate", c do
        assert [%{name: "Ann"}] = Roost.all(@repo, c.admin, Rep, where: expr(busy?))
      end

      test "exists over a to-many relationship", c do
        assert [%{name: "Ann"}] = Roost.all(@repo, c.admin, Rep, where: expr(exists(tickets, status == :closed)))
      end
    end

    describe "hidden fields" do
      test "read as nil for a rep, and cannot be used to filter", c do
        assert Enum.all?(all(c.rep), &is_nil(&1.internal_notes))
        assert all(c.rep, where: expr(internal_notes == "secret")) == []
      end

      test "an admin sees and filters them", c do
        assert length(all(c.admin, where: expr(internal_notes == "secret"))) == 5
      end

      test "a scoped query masks them on its own", c do
        assert Enum.all?(@repo.all(Roost.query(c.rep, Ticket)), &is_nil(&1.internal_notes))
      end
    end

    describe "permissions as data" do
      test "can is loaded per row from the write's rule", c do
        can = fn scope -> all(scope, load: [can: [:close]]) |> Map.new(&{&1.id, &1.can}) end
        assert can.(c.rep)[c.t1.id] == %{close: true}
        assert can.(c.writer)[c.t1.id] == %{close: false}
      end
    end

    describe "composing with Ecto" do
      test "query filters are scoped and sealed before further composition", c do
        id = c.t1.id
        query = Roost.query(c.rep, Ticket, where: expr(id == ^id))
        assert [%{id: ^id, internal_notes: nil}] = @repo.all(Ecto.Query.from(t in query, or_where: true))
        assert [] = @repo.all(Roost.query(c.rep, Ticket, where: expr(internal_notes == "secret")))
      end

      test "a misspelled filter cannot silently return all visible rows", c do
        assert_raise ArgumentError, ~r/wher/, fn -> Roost.query(c.rep, Ticket, wher: expr(false)) end
      end

      test "a scoped query joins, groups and aggregates with plain from", c do
        per_team =
          Ecto.Query.from(t in Roost.query(c.rep, Ticket),
            join: r in subquery(Roost.query(c.rep, Rep)),
            on: r.id == t.rep_id,
            group_by: r.team,
            select: {r.team, count(t.id), avg(t.sla_hours)}
          )

        assert [{"billing", 3, _}] = @repo.all(per_team)
      end

      test "ordinary Ecto cannot widen a scoped query", c do
        widened = Ecto.Query.from(t in Roost.query(c.rep, Ticket), or_where: true)
        assert ids(@repo.all(widened)) == ids([c.t1, c.t2, c.t6])
      end

      test "derived fields are columns to plain Ecto", c do
        query =
          Ecto.Query.from(t in Roost.query(c.admin, Ticket, load: [:overdue?, :label]),
            where: t.overdue? and t.sla_hours > 1,
            order_by: [desc: t.label],
            select: {t.subject, t.label}
          )

        assert @repo.all(query) == [{"refund", "Ann: refund"}]
      end

      test "and so are authorized aggregates", c do
        query =
          Ecto.Query.from(r in Roost.query(c.rep, Rep, load: [:open_tickets]),
            where: r.open_tickets >= 2,
            select: {r.name, r.open_tickets}
          )

        assert @repo.all(query) == [{"Ann", 2}]
      end

      test "Ecto accepts a scalar subquery in a comparison, also inside dynamic" do
        avg_version = Ecto.Query.from(t in Ticket, select: avg(t.version))
        direct = Ecto.Query.from(t in Ticket, where: t.version >= subquery(avg_version), select: t.id)
        dynamic = Ecto.Query.dynamic([t], t.version >= subquery(avg_version))

        assert length(@repo.all(direct, trusted: true)) == 6
        assert length(@repo.all(Ecto.Query.from(t in Ticket, where: ^dynamic), trusted: true)) == 6
      end
    end

    describe "guarded writes" do
      test "a rep closes their own ticket in one statement, and gets back what they may read", c do
        assert {:ok, closed} = close(c.rep, c.t1.id)
        assert {closed.status, closed.version, closed.closed_at} == {:closed, 2, Roost.Test.Seed.now()}
        assert is_nil(closed.internal_notes)
      end

      test "the state guard makes a second close a miss", c do
        assert {:ok, _} = close(c.rep, c.t1.id)
        assert close(c.rep, c.t1.id) == {:error, :not_found}
      end

      test "mixed ids roll back as one opaque miss", c do
        assert close(c.rep, [c.t2.id, c.t3.id]) == {:error, :not_found}
        assert @repo.get!(Ticket, c.t2.id, trusted: true).status == :open
      end

      test "another tenant's row is a miss, even for an admin", c do
        assert close(c.admin, c.t5.id) == {:error, :not_found}
      end

      test "a filter target updates what qualifies and returns the count", c do
        assert close(c.admin, where: expr(rep.team == "tech")) == {:ok, 1}
      end

      test "a filter target keeps 'no related row' semantics", c do
        assert close(c.admin, where: expr(rep.team != "billing")) == {:ok, 1}
        assert close(c.admin, where: expr(not (rep.team == "billing"))) == {:ok, 1}
        assert @repo.get!(Ticket, c.t4.id, trusted: true).status == :closed
      end

      test "a filter target cannot probe rows the actor cannot read", c do
        assert close(c.writer, where: expr(subject == "crash")) == {:ok, 0}
      end

      test "an id target stays write-only, and is acknowledged, not returned", c do
        assert close(c.writer, c.t3.id) == {:ok, %Roost.NotVisible{id: c.t3.id}}
      end

      test "a row the write moves out of the read rule is a marker, in input order", c do
        # Handing a ticket to Bob (tech) moves it out of Ann's (billing) read rule.
        bob = c.bob.id
        hand_off = fn target, set -> Roost.update(@repo, c.rep, Ticket, :close, target, set: set) end

        t1 = c.t1.id
        assert {:ok, %Roost.NotVisible{id: ^t1} = marker} = hand_off.(t1, rep_id: bob)
        assert Map.from_struct(marker) == %{id: t1}
        assert @repo.get!(Ticket, t1, trusted: true).rep_id == bob

        t6 = c.t6.id
        some = [rep_id: expr(if subject == "done", do: ^bob, else: rep_id)]
        assert {:ok, [%Roost.NotVisible{id: ^t6}, %Ticket{} = t2]} = hand_off.([t6, c.t2.id], some)
        assert t2.id == c.t2.id
      end

      test "the tenant cannot be set through a write", c do
        assert_raise ArgumentError, fn ->
          Roost.update(@repo, c.admin, Ticket, :close, c.t4.id, set: [tenant_id: 2])
        end
      end

      test "set: may only read the row's own columns, and says so", c do
        assert_raise ArgumentError, ~r/own columns/, fn ->
          Roost.update(@repo, c.admin, Ticket, :close, c.t4.id, set: [subject: expr(rep.name)])
        end
      end
    end

    # These need two sessions and real commits, so they run on PostgreSQL only.
    if repo == Roost.Test.PgRepo do
      describe "concurrent writes" do
        test "a second close waits, re-checks its guard, and misses", c do
          parent = self()

          first =
            Task.async(fn ->
              @repo.transaction(fn ->
                {:ok, _} = close(c.rep, c.t2.id)
                send(parent, :holding_the_row)
                receive(do: (:commit -> :ok))
              end)
            end)

          assert_receive :holding_the_row, 2_000
          second = Task.async(fn -> close(c.rep, c.t2.id) end)
          assert Task.yield(second, 300) == nil
          send(first.pid, :commit)
          Task.await(first)

          assert Task.await(second) == {:error, :not_found}
          assert @repo.get!(Ticket, c.t2.id, trusted: true).version == 2
        end

        test "a relationship rule is evaluated against the committed row", c do
          # Ann's team may note t6 until it is reassigned to Bob's team.
          parent = self()

          reassign =
            Task.async(fn ->
              @repo.transaction(fn ->
                @repo.update_all(Ecto.Query.from(t in Ticket, where: t.id == ^c.t6.id), [set: [rep_id: c.bob.id]],
                  trusted: true
                )

                send(parent, :reassigned)
                receive(do: (:commit -> :ok))
              end)
            end)

          assert_receive :reassigned, 2_000
          racing = Task.async(fn -> Roost.update(@repo, c.rep, Ticket, :note, c.t6.id, set: [subject: "noted"]) end)
          assert Task.yield(racing, 300) == nil
          send(reassign.pid, :commit)
          Task.await(reassign)

          assert Task.await(racing) == {:error, :not_found}
        end
      end
    end
  end
end
