defmodule Roost.Test.CompileError do
  @moduledoc """
  Compiles a module that must be refused and returns the message.

  `@after_verify` runs in the compiler's checker, which takes the compiling process down, so the
  module is compiled in a process of its own.
  """
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  def domain(body), do: message("use Roost.Domain, repo: Roost.Test.SqliteRepo\n" <> body)

  def message(body) do
    source = "defmodule Roost.Test.Refused#{System.unique_integer([:positive])} do\n#{body}\nend"
    caller = self()

    with_log(fn ->
      capture_io(:stderr, fn ->
        {pid, ref} = spawn_monitor(fn -> Code.compile_string(source) end)

        receive do
          {:DOWN, ^ref, :process, ^pid, {%{__exception__: true} = e, _}} -> send(caller, {ref, Exception.message(e)})
          {:DOWN, ^ref, :process, ^pid, _} -> send(caller, {ref, "compiled"})
        end

        send(caller, {:ref, ref})
      end)
    end)

    receive do
      {:ref, ref} ->
        receive do
          {^ref, message} -> message
        end
    end
  end
end
