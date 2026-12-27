defmodule Roost.Test.Model.Script do
  @moduledoc """
  The meaning of several calls in a row, some of them inside the domain's `transact/1`: what each
  answers, the rows afterwards, the events, and how many of them had arrived at each moment. One call
  means what `Roost.Test.Model.Call` says.

  A step is `{:call, scope, call}`, `{:after_commit, tag}` or `{:transact, steps, ending}`.
  A callback arrives in registration order with events, only on commit. Transactions may be nested.
  The ending is what the function given to `transact/1` does after its steps:

    * `:ok` returns `{:ok, :done}`, also when a call in it failed and the function went on;
    * `:with` stops at the first error, invalid input included, and returns it, as `with` does;
    * `:mine` returns an error of its own;
    * `:raise` raises, through every transaction around it;
    * `:rescued` raises too, and whoever called `transact/1` rescues it and goes on.

  After a call fails in a transaction nothing more can be asked of the database there, so the steps
  that follow it are left out, here as in the test. Transactions opened by anything but `transact/1`
  are not modelled, nor are handlers that raise or write.
  """
  alias Roost.Test.Model.Call

  @doc """
  `{log, world, events}`. `answered` is what the library logged for the same script; it is read only
  for the keys the database gave to created rows. An entry of the log is `{answer, arrived}`.
  """
  def run(world, steps, answered) do
    ids = for {answer, _} <- answered, do: assigned_id(answer)
    st = %{world: world, log: [], queued: [], arrived: [], ids: ids, failed: nil, invalid: nil, raised: false}
    st = Enum.reduce(steps, st, &top/2)
    {Enum.reverse(st.log), st.world, st.arrived}
  end

  defp assigned_id({:ok, {:written, %{id: id}}}), do: id
  defp assigned_id({:ok, %{id: id}}), do: id
  defp assigned_id(_), do: nil

  # Outside a transaction every step stands alone. Its events arrive when it has committed, and
  # before its caller has the answer.
  defp top(step, st) do
    st = step(step, st)
    arrived = st.arrived ++ st.queued

    log =
      if st.raised do
        st.log
      else
        [{answer, _} | earlier] = st.log
        [{answer, length(arrived)} | earlier]
      end

    %{st | log: log, arrived: arrived, queued: [], failed: nil, invalid: nil, raised: false}
  end

  defp step({:after_commit, _} = callback, st), do: log(%{st | queued: st.queued ++ [callback]}, :ok)

  defp step({:call, scope, call}, st) do
    # The same call has the same place in both logs.
    new_id = Enum.at(st.ids, length(st.log))

    case Call.run(st.world, call.op, scope, call.rows, call.given, new_id) do
      :raises ->
        log(st, :raises)

      {{:ok, _} = answer, world, events} ->
        log(%{st | world: world, queued: st.queued ++ events}, {answer, call.op.schema})

      # Found before anything was asked of the database, so a transaction around it goes on.
      {{:error, {:invalid, _}} = answer, _, _} ->
        log(%{st | invalid: answer}, {answer, call.op.schema})

      {{:error, _} = answer, _, _} ->
        log(%{st | failed: answer}, {answer, call.op.schema})
    end
  end

  defp step({:transact, steps, ending}, before) do
    st =
      Enum.reduce_while(steps, %{before | invalid: nil}, fn step, st ->
        st = step(step, st)
        if st.failed || st.raised || (ending == :with and st.invalid), do: {:halt, st}, else: {:cont, st}
      end)

    answer =
      case {ending, st.failed} do
        # An exception has undone the transaction, and with it every one around it.
        {:rescued, _} -> {:error, :rescued}
        _ when st.raised -> :raised
        {:raise, _} -> :raised
        {:mine, _} -> {:error, :mine}
        {:with, {:error, _} = error} -> error
        {:with, nil} when st.invalid != nil -> st.invalid
        # The function went on after a failure, but the failure had undone its transaction.
        {:ok, {:error, _}} -> {:error, :rollback}
        {_, nil} -> {:ok, :done}
      end

    st = %{st | invalid: before.invalid}
    undone = %{st | world: before.world, queued: before.queued, raised: false}

    case answer do
      {:ok, _} -> log(st, answer)
      :raised -> %{undone | raised: true}
      {:error, _} -> log(%{undone | failed: answer}, answer)
    end
  end

  # Inside a transaction, only the events of the outermost steps before it have arrived.
  defp log(st, answer), do: %{st | log: [{answer, length(st.arrived)} | st.log]}
end
