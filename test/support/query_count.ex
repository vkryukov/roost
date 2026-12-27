defmodule Roost.Test.QueryCount do
  @moduledoc """
  Counts the SQL statements the calling process issues inside a function.

  Statements run by processes the caller started, such as parallel preloads,
  count too. Other processes' statements do not.
  """

  @doc "Runs `fun` and returns `{count, result}`."
  def count(repo, fun) when is_atom(repo) and is_function(fun, 0) do
    caller = self()
    counter = :counters.new(1, [])
    handler = {__MODULE__, make_ref()}
    event = repo.config()[:telemetry_prefix] ++ [:query]

    :ok =
      :telemetry.attach(handler, event, &__MODULE__.handle_event/4, %{caller: caller, counter: counter})

    try do
      result = fun.()
      {:counters.get(counter, 1), result}
    after
      :telemetry.detach(handler)
    end
  end

  @doc false
  def handle_event(_event, _measurements, _metadata, %{caller: caller, counter: counter}) do
    if self() == caller or caller in Process.get(:"$callers", []), do: :counters.add(counter, 1, 1)
  end
end
