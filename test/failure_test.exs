# What is left when a write is cut short: a commit that fails, a connection or a process that goes away, a
# deadlock, a timeout. No row and no event of it may survive, and the next call must find nothing of it.
# Runs on PostgreSQL, with ROOST_PG=1.
defmodule Roost.FailureTest.Handler do
  @moduledoc "Tells the test of each event, and does what the test asked for."
  def handle_event(event) do
    send(self(), {:event, event.operation})
    if fun = Process.get(:on_event), do: fun.(event)
  end
end

defmodule Roost.FailureTest.Item do
  use Roost.Schema

  schema "model_items" do
    field(:tenant_id, :integer)
    field(:n, :integer)
    field(:note, :string)
    field(:code, :integer)
  end

  permit :all, true
end

defmodule Roost.FailureTest.Domain do
  use Roost.Domain, repo: Roost.Test.PgRepo, notify: [Roost.FailureTest.Handler, Roost.Test.Desk.Events]
  alias Roost.FailureTest.Item

  read :items, Item, order_by: [:n]
  read :item, Item, by: :id
  create :add, Item, accept: [:n, :note, :code]
  update :bump, Item, set: [n: n + 1], target: :any
  update :mark, Item, accept: [:note], target: :any
  delete :drop, Item

  defoperation both(scope, args), allow: true, args: [a: :integer, b: :integer], returns: :ok do
    with {:ok, _} <- bump(scope, args.a), {:ok, _} <- bump(scope, args.b), do: {:ok, :ok}
  end

  defoperation in_steps(scope, args), allow: true, transaction: false, args: [a: :integer], returns: :ok do
    with {:ok, _} <- bump(scope, args.a), do: {:error, :second_step}
  end
end

defmodule Roost.FailureTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Roost.FailureTest.{Domain, Item}
  alias Roost.Test.PgRepo

  @moduletag postgres: true
  @scope %{actor: nil, tenant: nil}

  setup do
    PgRepo.delete_all(Item, trusted: true)
    [a, b] = for n <- [10, 20], do: PgRepo.insert!(%Item{n: n}, returning: true).id
    %{a: a, b: b}
  end

  defp n(id), do: PgRepo.get!(Item, id, trusted: true).n

  defp events do
    receive do
      {:event, name} -> [name | events()]
      {:roost_event, _} -> events()
    after
      0 -> []
    end
  end

  # Nothing is left open or queued: the next write commits, and its own event is the only one.
  defp clean!(id) do
    assert Process.get({Roost.Transaction, PgRepo}) == nil
    refute PgRepo.in_transaction?()
    before = n(id)
    assert {:ok, %Item{}} = Domain.bump(@scope, id)
    assert n(id) == before + 1
    assert events() == [:bump]
  end

  # The driver tells of it as the loss it saw, or as the error the database sent before.
  defp lost!(fun) do
    fun.()
    flunk("it answered")
  rescue
    e in [DBConnection.ConnectionError, Postgrex.Error] -> e
  end

  # Refuses the row at the end of the transaction, when every statement has succeeded.
  defp refuse_at_commit(note) do
    PgRepo.query!("""
    create or replace function refuse_late() returns trigger language plpgsql as
    $$ begin if new.note = '#{note}' then raise exception 'late' using errcode = 'check_violation'; end if; return null; end $$
    """)

    PgRepo.query!("""
    create constraint trigger refuse_late after insert or update on model_items
    deferrable initially deferred for each row execute function refuse_late()
    """)

    on_exit(fn -> PgRepo.query!("drop trigger refuse_late on model_items") end)
  end

  test "a commit that fails announces nothing", c do
    refuse_at_commit("late")

    for write <- [
          fn -> Domain.mark(@scope, c.a, %{note: "late"}) end,
          fn -> Domain.add(@scope, %{n: 1, note: "late"}) end,
          fn ->
            Domain.transact(fn ->
              with {:ok, _} <- Domain.bump(@scope, c.a), do: Domain.mark(@scope, c.a, %{note: "late"})
            end)
          end
        ] do
      assert_raise Postgrex.Error, ~r/late/, write
      assert events() == []
      assert n(c.a) == 10
      assert PgRepo.aggregate(Item, :count, trusted: true) == 2
    end

    clean!(c.a)
  end

  test "a connection lost before the commit leaves nothing", c do
    capture_log(fn ->
      lost!(fn ->
        Domain.transact(fn ->
          {:ok, _} = Domain.bump(@scope, c.a)
          %{rows: [[pid]]} = PgRepo.query!("select pg_backend_pid()")
          Task.await(Task.async(fn -> PgRepo.query!("select pg_terminate_backend($1)", [pid]) end))
          Process.sleep(50)
          Domain.bump(@scope, c.b)
        end)
      end)
    end)

    assert events() == []
    assert {n(c.a), n(c.b)} == {10, 20}
    clean!(c.a)
  end

  test "a connection lost at the commit itself is an error, not a success", c do
    capture_log(fn ->
      result =
        try do
          Domain.transact(fn ->
            {:ok, _} = Domain.bump(@scope, c.a)
            %{rows: [[pid]]} = PgRepo.query!("select pg_backend_pid()")
            Task.await(Task.async(fn -> PgRepo.query!("select pg_terminate_backend($1)", [pid]) end))
            Process.sleep(50)
            {:ok, :done}
          end)
        rescue
          e -> {:raised, e.__struct__}
        end

      refute match?({:ok, _}, result)
    end)

    assert events() == []
    assert n(c.a) == 10
    clean!(c.a)
  end

  test "a process killed in a transaction leaves its rows as they were", c do
    parent = self()

    pid =
      spawn(fn ->
        Domain.transact(fn ->
          {:ok, _} = Domain.bump(@scope, c.a)
          send(parent, :written)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :written, 2_000

    capture_log(fn ->
      Process.exit(pid, :kill)
      # The row is free again, and unchanged.
      assert {:ok, %Item{n: 11}} = Domain.bump(@scope, c.a)
    end)

    assert events() == [:bump]
  end

  test "of two transactions that wait for each other one is undone, and only the other is announced", c do
    parent = self()

    run = fn first, second ->
      Task.async(fn ->
        result =
          try do
            Domain.transact(fn ->
              {:ok, _} = Domain.bump(@scope, first)
              send(parent, {:holds, self()})
              receive(do: (:go -> :ok))
              Domain.bump(@scope, second)
            end)
          rescue
            e in Postgrex.Error -> e.postgres.code
          end

        assert Process.get({Roost.Transaction, PgRepo}) == nil
        {result, events()}
      end)
    end

    tasks = [run.(c.a, c.b), run.(c.b, c.a)]
    for t <- tasks, do: assert_receive({:holds, pid} when pid == t.pid, 2_000)
    for t <- tasks, do: send(t.pid, :go)
    results = Task.await_many(tasks, 15_000)

    assert [{:deadlock_detected, []}] = Enum.filter(results, &is_atom(elem(&1, 0)))
    assert [{{:ok, %Item{}}, [:bump, :bump]}] = Enum.reject(results, &is_atom(elem(&1, 0)))
    assert {n(c.a), n(c.b)} == {11, 21}
  end

  # PostgreSQL may find two of them waiting for each other and undo one, as it does for plain Ecto. Finding
  # out takes it a second each time.
  test "writes of the same rows at once are each done or undone as a whole", c do
    ids = [c.a, c.b]

    results =
      1..40
      |> Task.async_stream(
        fn i ->
          order = if rem(i, 2) == 0, do: ids, else: Enum.reverse(ids)

          try do
            if rem(i, 4) < 2, do: Domain.bump(@scope, order), else: Domain.bump(@scope, where: {:lit, true})
          rescue
            e in Postgrex.Error -> {:error, e.postgres.code}
          end
        end,
        max_concurrency: 10,
        timeout: 60_000
      )
      |> Enum.map(&elem(&1, 1))

    done = Enum.count(results, &match?({:ok, _}, &1))
    assert {n(c.a), n(c.b)} == {10 + done, 20 + done}
  end

  test "a read with a lock holds its rows until the commit, and others wait or pass them over", c do
    parent = self()

    holder =
      Task.async(fn ->
        Domain.transact(fn ->
          {:ok, row} = Domain.item(@scope, c.a, lock: true)
          send(parent, :holds)
          receive(do: (:go -> :ok))
          Domain.bump(@scope, row)
        end)
      end)

    assert_receive :holds, 2_000
    ids = fn opts -> Domain.transact(fn -> {:ok, Domain.items(@scope, [only: :id] ++ opts)} end) end
    assert ids.([]) == {:ok, [c.a, c.b]}
    assert ids.(lock: :skip_locked) == {:ok, [c.b]}

    assert Domain.transact(fn -> {:ok, Domain.item(@scope, c.a, lock: :skip_locked)} end) == {:ok, {:error, :not_found}}

    waiting = Task.async(fn -> Domain.transact(fn -> Domain.item(@scope, c.a, lock: true, only: :n) end) end)
    assert Task.yield(waiting, 300) == nil
    send(holder.pid, :go)
    assert {:ok, %Item{n: 11}} = Task.await(holder)
    # It sees the row as it was committed.
    assert Task.await(waiting) == {:ok, 11}
  end

  test "a lock that would hold nothing is refused", c do
    assert_raise ArgumentError, ~r/none is open; read inside transact/, fn -> Domain.item(@scope, c.a, lock: true) end

    refused = fn message, opts ->
      assert_raise ArgumentError, message, fn -> Domain.transact(fn -> Domain.items(@scope, opts) end) end
    end

    refused.(~r/lock: takes true or :skip_locked/, lock: "FOR UPDATE")
    refused.(~r/gives no rows to lock/, lock: true, only: :count)
    refused.(~r/does not go with page:/, lock: true, page: [limit: 1])

    assert_raise ArgumentError, ~r/lock: needs PostgreSQL/, fn ->
      Roost.all(Roost.Test.SqliteRepo, @scope, Item, lock: true)
    end
  end

  test "a statement that runs out of time undoes the transaction around it", c do
    capture_log(fn ->
      lost!(fn ->
        Domain.transact(
          fn ->
            {:ok, _} = Domain.bump(@scope, c.a)
            PgRepo.query!("select pg_sleep(1)")
            {:ok, :done}
          end,
          timeout: 100
        )
      end)
    end)

    assert events() == []
    assert n(c.a) == 10
    clean!(c.a)
  end

  test "a throw or an exit out of transact/1 undoes it", c do
    for leave <- [fn -> throw(:out) end, fn -> exit(:out) end] do
      catch_any = fn fun ->
        try do
          fun.()
        catch
          kind, :out -> kind
        end
      end

      assert catch_any.(fn ->
               Domain.transact(fn ->
                 {:ok, _} = Domain.bump(@scope, c.a)
                 leave.()
               end)
             end) in [:throw, :exit]

      assert events() == []
      assert n(c.a) == 10
    end

    clean!(c.a)
  end

  test "a failure inside an operation undoes all of it, and one that commits in steps keeps the first", c do
    assert Domain.both(@scope, %{a: c.a, b: -1}) == {:error, :not_found}
    assert {n(c.a), events()} == {10, []}

    assert Domain.in_steps(@scope, %{a: c.a}) == {:error, :second_step}
    assert {n(c.a), events()} == {11, [:bump]}
  end

  test "a handler that raises, throws or exits does not take the write or the other handlers with it", c do
    for {leave, i} <-
          Enum.with_index([fn _ -> raise "handler" end, fn _ -> throw(:handler) end, fn _ -> exit(:handler) end]) do
      Process.put(:on_event, leave)

      log =
        capture_log(fn ->
          answer =
            try do
              Domain.bump(@scope, c.a)
            catch
              kind, reason -> {kind, reason}
            end

          assert {:ok, %Item{}} = answer
        end)

      assert log =~ "handle_event/1"
      assert n(c.a) == 11 + i
      # The second handler had it too.
      assert_received {:roost_event, %{operation: :bump}}
    end

    Process.delete(:on_event)
  end

  test "a handler may write, and what fails there is its own", c do
    Process.put(:on_event, fn
      %{operation: :bump} -> {:error, :not_found} = Domain.mark(@scope, -1, %{note: "x"})
      _ -> :ok
    end)

    assert {:ok, %Item{n: 11}} = Domain.bump(@scope, c.a)
    assert events() == [:bump]
    Process.delete(:on_event)
    clean!(c.a)
  end
end
