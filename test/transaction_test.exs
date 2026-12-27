# The optional Repo integration, using a second Ecto.Repo pointed at the test connection pool.
for {existing, adapter, name, tags} <- [
      {Roost.Test.SqliteRepo, Ecto.Adapters.SQLite3, Sqlite, []},
      {Roost.Test.PgRepo, Ecto.Adapters.Postgres, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.TransactionTest.Repo, name) do
    use Ecto.Repo, otp_app: :roost, adapter: adapter
    defoverridable transact: 2

    def transact(fun, opts) do
      if opts[:observe], do: send(self(), :override)
      super(fun, Keyword.delete(opts, :observe))
    end

    use Roost.Transaction
  end

  defmodule Module.concat(Roost.TransactionTest.Domain, name) do
    use Roost.Domain, repo: Module.concat(Roost.TransactionTest.Repo, name), notify: [Roost.Test.Desk.Events]
    update :retitle_case, Roost.Test.Desk.Case, accept: [:subject]
  end

  defmodule Module.concat(Roost.TransactionTest, name) do
    use ExUnit.Case, async: false
    import ExUnit.CaptureLog
    alias Roost.Test.Desk.Case, as: Ticket

    @moduletag tags
    @plain existing
    @repo Module.concat(Roost.TransactionTest.Repo, name)
    @domain Module.concat(Roost.TransactionTest.Domain, name)

    setup do
      @repo.put_dynamic_repo(@plain)
      Roost.Test.DeskSeed.seed(@plain)
    end

    defp mark(label), do: @repo.after_commit(fn -> send(self(), {:mark, label, @repo.in_transaction?()}) end)

    defp delivered do
      receive do
        {:mark, label, false} -> [label | delivered()]
        {:mark, label, true} -> flunk("#{label} ran in a transaction")
        {:roost_event, event} -> [event.operation | delivered()]
      after
        0 -> []
      end
    end

    test "the Repo integration wraps an application override" do
      assert {:ok, :ok} = @repo.transact(fn -> {:ok, mark(:done)} end, observe: true)
      assert_received :override
      assert delivered() == [:done]
    end

    test "a Repo commit releases work in order, after the domain and ordinary nested calls", c do
      assert :ok = mark(:now)
      assert delivered() == [:now]

      assert {:ok, :done} =
               @repo.transact(fn repo ->
                 assert repo == @repo
                 mark(:first)
                 assert {:ok, _} = @domain.retitle_case(c.admin, c.c1.id, subject: "New name")
                 assert {:ok, :ok} = @repo.transaction(fn -> mark(:last) end)
                 assert delivered() == []
                 {:ok, :done}
               end)

      assert delivered() == [:first, :retitle_case, :last]
    end

    test "a deferred change cannot send the readback to a different Repo", c do
      cs =
        Ecto.Changeset.change(%Ticket{subject: "Moving"})
        |> Ecto.Changeset.prepare_changes(fn changeset ->
          @repo.put_dynamic_repo(:no_such_repo)
          changeset
        end)

      assert_raise ArgumentError, ~r/prepare_changes/, fn ->
        Roost.insert(@repo, c.admin, Ticket, :open_case, cs)
      end

      assert @repo.get_dynamic_repo() == @plain
      refute @plain.get_by(Ticket, [subject: "Moving"], trusted: true)
    end

    test "a Multi may belong to the Repo or the domain, including a failure after a write", c do
      multi =
        Ecto.Multi.new()
        |> Ecto.Multi.run(:edit, fn _, _ -> @domain.retitle_case(c.admin, c.c1.id, subject: "New name") end)
        |> Ecto.Multi.run(:wake, fn _, _ -> {:ok, mark(:wake)} end)

      for owner <- [@domain, @repo] do
        failed = Ecto.Multi.run(multi, :undo, fn _, _ -> {:error, :cancelled} end)
        assert {:error, :undo, :cancelled, %{edit: _, wake: :ok}} = owner.transact(failed)
        assert @plain.get!(Ticket, c.c1.id, trusted: true).subject == c.c1.subject
        assert delivered() == []
      end

      assert {:ok, %{edit: _, wake: :ok}} = @domain.transact(multi)
      assert delivered() == [:retitle_case, :wake]
    end

    test "discard work on rollback, throw and exit, even before another successful call" do
      assert {:error, :undo} =
               @repo.transaction(fn ->
                 mark(:discard)
                 @repo.rollback(:undo)
               end)

      assert catch_throw(
               @repo.transact(fn ->
                 mark(:discard)
                 throw(:bad)
               end)
             ) == :bad

      assert catch_exit(
               @repo.transact(fn ->
                 mark(:discard)
                 exit(:stop)
               end)
             ) == :stop

      assert {:ok, :ok} = @repo.transaction(fn -> mark(:later) end)
      assert delivered() == [:later]
    end

    test "a failed callback cannot turn a committed write into an error or strand later work" do
      log =
        capture_log(fn ->
          assert {:ok, :done} =
                   @domain.transact(fn ->
                     @repo.after_commit(fn -> exit(:gone) end)
                     @repo.after_commit(fn -> @repo.transact(fn -> {:ok, mark(:again)} end) end)
                     mark(:last)
                     {:ok, :done}
                   end)
        end)

      assert log =~ "after_commit failed"
      assert delivered() == [:again, :last]
    end

    test "a callback cannot promise delivery inside a transaction it cannot observe" do
      @plain.transaction(fn ->
        assert_raise ArgumentError, ~r/cannot observe/, fn -> mark(:too_soon) end

        @repo.transaction(fn ->
          assert_raise ArgumentError, ~r/cannot observe/, fn -> mark(:also_too_soon) end
        end)
      end)

      assert delivered() == []
    end
  end
end

defmodule Roost.TransactionTest.Dynamic do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Roost.TransactionTest.Repo.Sqlite, as: Repo

  setup do
    start_supervised!({Repo, database: ":memory:", pool_size: 1, log: false})
    :ok
  end

  defmodule Quiet do
    use Roost.Domain, repo: Repo

    defoperation move(_scope, _args), allow: true do
      repo().query!("INSERT INTO work VALUES (1)")
      repo().put_dynamic_repo(Roost.Test.SqliteRepo)
      {:ok, :changed}
    end
  end

  defmodule Redirect do
    def handle_event(_event), do: Repo.put_dynamic_repo(Roost.Test.SqliteRepo)
  end

  defmodule Observe do
    def handle_event(_event), do: send(self(), {:observed, Repo.get_dynamic_repo()})
  end

  defmodule Switch do
    use Roost.Domain,
      repo: Repo,
      notify: [Redirect, Observe, Roost.Test.Desk.Events]

    defoperation notify(_scope, _args), allow: true, do: {:ok, :done}

    defoperation change_repo(_scope, _args), allow: true do
      repo().put_dynamic_repo(Roost.Test.SqliteRepo)
      {:ok, :changed}
    end
  end

  test "changing the Repo inside a body cannot turn a queued event into immediate delivery" do
    assert_raise ArgumentError, ~r/no transaction for change_repo/, fn -> Switch.change_repo(%{}) end
    assert Repo.get_dynamic_repo() == Repo
    refute_received {:roost_event, _}
  end

  test "the same rule applies without an event" do
    Repo.query!("CREATE TABLE work (n INTEGER)")
    assert_raise ArgumentError, ~r/no transaction for move/, fn -> Quiet.move(%{}) end
    assert Repo.get_dynamic_repo() == Repo
    assert Repo.query!("SELECT n FROM work").rows == []
  end

  test "a Repo name and its pid refer to one transaction" do
    pid = Process.whereis(Repo)

    assert {:ok, :done} =
             Repo.transact(fn ->
               Repo.put_dynamic_repo(pid)
               Repo.after_commit(fn -> send(self(), {:committed, Repo.get_dynamic_repo()}) end)
               refute_received {:committed, _}
               {:ok, :done}
             end)

    assert_received {:committed, ^pid}
    assert Repo.get_dynamic_repo() == Repo
  end

  test "a callback cannot redirect the next callback, even if it fails" do
    pid = Process.whereis(Repo)

    log =
      capture_log(fn ->
        assert {:ok, :done} =
                 Repo.transact(fn ->
                   Repo.after_commit(fn ->
                     Repo.put_dynamic_repo(Roost.Test.SqliteRepo)
                     raise "oops"
                   end)

                   Repo.after_commit(fn -> send(self(), {:committed, Repo.get_dynamic_repo()}) end)
                   {:ok, :done}
                 end)
      end)

    assert log =~ "oops"
    assert_received {:committed, ^pid}
    assert Repo.get_dynamic_repo() == Repo
  end

  test "each event handler starts on the committing instance" do
    pid = Process.whereis(Repo)
    assert {:ok, :done} = Switch.notify(%{})
    assert_received {:observed, ^pid}
    assert Repo.get_dynamic_repo() == Repo
  end

  test "a name rebound during a callback cannot redirect its queries" do
    original = Process.whereis(Repo)

    Repo.after_commit(fn ->
      stop_supervised!(Repo)
      replacement = start_supervised!({Repo, database: ":memory:", pool_size: 1, log: false})
      send(self(), {:restarted, replacement, Repo.get_dynamic_repo()})
    end)

    assert_received {:restarted, replacement, ^original}
    assert Process.whereis(Repo) == replacement
    refute replacement == original
    assert Repo.get_dynamic_repo() == Repo
  end

  test "a queued event cannot follow a registered name to a replacement Repo" do
    original = Process.whereis(Repo)

    assert {:ok, :done} =
             Repo.transact(fn ->
               Repo.after_commit(fn ->
                 stop_supervised!(Repo)
                 start_supervised!({Repo, database: ":memory:", pool_size: 1, log: false})
               end)

               Switch.notify(%{})
             end)

    refute Process.whereis(Repo) == original
    assert_received {:observed, ^original}
    assert Repo.get_dynamic_repo() == Repo
  end

  test "an operation cannot put its event on another instance's open queue" do
    Repo.put_dynamic_repo(Roost.Test.SqliteRepo)

    assert {:ok, :outer} =
             Repo.transact(fn ->
               Repo.put_dynamic_repo(Repo)
               assert_raise ArgumentError, ~r/no transaction for change_repo/, fn -> Switch.change_repo(%{}) end
               {:ok, :outer}
             end)

    refute_received {:roost_event, _}
  end

  test "one Repo module can commit on a second database while the first rolls back" do
    assert {:error, :cancel} =
             Repo.transact(fn ->
               Repo.after_commit(fn -> send(self(), :first) end)
               previous = Repo.put_dynamic_repo(Roost.Test.SqliteRepo)

               try do
                 assert {:ok, :ok} =
                          Repo.transact(fn ->
                            {:ok, Repo.after_commit(fn -> send(self(), :second) end)}
                          end)

                 assert_received :second
               after
                 Repo.put_dynamic_repo(previous)
               end

               {:error, :cancel}
             end)

    refute_received :first
  end
end
