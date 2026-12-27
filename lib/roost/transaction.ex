defmodule Roost.Event do
  @moduledoc """
  One event per declared write that matched rows and per successful custom operation,
  even one that only read data. The outermost observed transaction delivers events on
  commit and drops them on rollback. A handler is trusted code: `rows` are the written rows as the statement returned them,
  unmasked. A PubSub topic is not a scope, so broadcast no ids or fields to it; let each
  subscriber re-read through its own scope.
  """
  defstruct [:domain, :operation, :kind, :schema, :tenant, :actor, ids: [], rows: [], result: nil]

  @type t :: %__MODULE__{}
end

defmodule Roost.Transaction do
  @moduledoc """
  Delivers events and callbacks after commit. A domain's `transact/2` already does this.
  It takes the same functions and `Ecto.Multi` values as `c:Ecto.Repo.transact/2`.

  If the application starts transactions directly on its Repo, opt in there too:

      defmodule MyApp.Repo do
        use Ecto.Repo, otp_app: :my_app, adapter: Ecto.Adapters.Postgres
        use Roost.Transaction
      end

      Repo.transact(fn ->
        with {:ok, ticket} <- Support.open_ticket(scope, input) do
          Repo.after_commit(fn -> send(watcher, :refresh) end)
          {:ok, ticket}
        end
      end)

  The integration wraps the Repo's `transact/2`, which also handles `transaction/2`.
  The outermost call releases the queue in order after commit and drops it on rollback.
  Each handler or callback runs on the committing Repo instance with fresh
  scope facts. Inside it, `Repo.get_dynamic_repo/0` returns that instance's pid.
  Roost restores the previous selection afterward. Keep work in the same
  process and on the same Repo instance. Put `use Roost.Transaction` after
  any application override of `transact/2` so it wraps that function too.

  When Ecto reports a transaction outside both entry points, Roost warns and
  drops events. Explicit callbacks raise. Hand-written transaction control such
  as `BEGIN` can bypass detection altogether.
  """
  require Logger

  @doc false
  defmacro __using__([]) do
    quote do
      # Both Ecto entry points and Ecto.Multi go through transact/2.
      defoverridable transact: 2

      def transact(fun_or_multi, opts) do
        Roost.Transaction.wrap(__MODULE__, fn -> super(fun_or_multi, opts) end)
      end

      @doc "Runs a callback once the outer transaction commits. See `Roost.Transaction.after_commit/2`."
      def after_commit(fun), do: Roost.Transaction.after_commit(__MODULE__, fun)
    end
  end

  @doc false
  def transact(repo, fun_or_multi, opts \\ []),
    do: wrap(repo, fn -> repo.transact(fun_or_multi, opts) end)

  @doc false
  # Capture the queue before application code can change the dynamic Repo.
  def operation(repo, name, fun) do
    owner = instance_key(repo)

    transact(repo, fn ->
      result = fun.(owner)
      check!(owner, name)
      result
    end)
  end

  @doc false
  # Ecto accepts either the registered name or the pid of a running Repo.
  def instance_key(repo), do: {__MODULE__, repo, GenServer.whereis(repo.get_dynamic_repo())}

  @doc false
  def check!({__MODULE__, repo, _} = owner, name) do
    if instance_key(repo) != owner, do: raise(ArgumentError, "no transaction for #{name} on the current Repo instance")
  end

  @doc false
  def wrap(repo, run) do
    instance = repo.get_dynamic_repo()
    key = instance_key(repo)
    outer = Process.get(key)
    {foreign?, previous} = outer || {repo.in_transaction?(), []}
    Process.put(key, {foreign?, []})

    # Restore the previous queue even on a throw or exit, and before a handler
    # can start its own transaction. A failed inner call contributes nothing.
    {result, {_, entries}} =
      try do
        {run.(), Process.get(key)}
      after
        if repo.get_dynamic_repo() != instance, do: repo.put_dynamic_repo(instance)
        if outer, do: Process.put(key, outer), else: Process.delete(key)
      end

    if match?({:ok, _}, result) do
      cond do
        outer -> Process.put(key, {foreign?, entries ++ previous})
        foreign? -> drop(Enum.reverse(entries))
        true -> Enum.each(Enum.reverse(entries), &deliver(key, &1))
      end
    end

    result
  end

  @doc """
  Runs `fun` after the outer commit, in order with events. Runs immediately
  outside a transaction. Raises inside a transaction whose commit Roost
  cannot observe. A failure is logged and cannot undo a committed write.
  Use a job inserted in the transaction for work that must survive a crash.
  """
  def after_commit(repo, fun) when is_function(fun, 0), do: schedule(repo, fun, nil)

  @doc false
  def announce(%Roost.Event{domain: domain} = event, owner), do: schedule(domain.repo(), event, owner)

  # Only an operation that opened no transaction can deliver immediately.
  defp schedule(repo, entry, owner) do
    key = owner || instance_key(repo)

    case Process.get(key) do
      {true, _} when is_function(entry) ->
        unowned!(repo)

      {foreign?, entries} ->
        Process.put(key, {foreign?, [entry | entries]})
        :ok

      nil when owner != nil ->
        raise ArgumentError, "no transaction for #{entry.operation} on the current Repo instance"

      nil ->
        cond do
          not repo.in_transaction?() -> deliver(key, entry)
          is_function(entry) -> unowned!(repo)
          true -> drop([entry])
        end
    end
  end

  defp unowned!(repo),
    do: raise(ArgumentError, "cannot observe the commit of the transaction already open on #{inspect(repo)}")

  defp drop([]), do: :ok

  defp drop(events) do
    Logger.warning(
      "Roost: #{length(events)} event(s) not delivered (#{Enum.map_join(events, ", ", & &1.operation)}): " <>
        "cannot observe the outer commit. Use Roost.Transaction in the Repo or start the transaction with the domain"
    )
  end

  # Each custom write owns a list, newest first, while its body runs. Even a
  # write with no listeners must set its caller's list aside.
  @writes {__MODULE__, :writes}

  @doc false
  def collect(domain, fun) do
    outer = Process.put(@writes, if(domain.__roost__(:notify) != [], do: []))

    try do
      result = fun.()
      {result, Process.get(@writes) || []}
    after
      if outer, do: Process.put(@writes, outer), else: Process.delete(@writes)
    end
  end

  @doc false
  def record(rows) do
    if collected = Process.get(@writes), do: Process.put(@writes, Enum.reverse(rows, collected))
    :ok
  end

  defp deliver(source, fun) when is_function(fun, 0), do: invoke(source, "after_commit", fun)

  defp deliver(source, event) do
    Enum.each(event.domain.__roost__(:notify), fn handler ->
      invoke(source, "#{inspect(handler)}.handle_event/1", fn -> handler.handle_event(event) end)
    end)
  end

  # The write is committed. A handler's failure, even an exit, cannot be its failure.
  defp invoke({__MODULE__, repo, pid}, label, fun) do
    # A registered name can change owners even while the callback runs.
    previous = repo.put_dynamic_repo(pid)

    try do
      Roost.Scope.outside(fun)
      :ok
    after
      repo.put_dynamic_repo(previous)
    end
  catch
    kind, reason -> Logger.error("Roost: #{label} failed: " <> Exception.format(kind, reason, __STACKTRACE__))
  end
end
