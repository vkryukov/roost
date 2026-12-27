defmodule Roost.UsageRulesTest do
  # Compiles the elixir blocks of usage-rules.md, so a renamed or removed form fails here.
  use ExUnit.Case, async: false

  @path Path.expand("../usage-rules.md", __DIR__)
  @external_resource @path

  # Each declared form the file teaches, and a pattern that finds it in a compiled block.
  defp forms do
    [
      scope: ~r/use Roost\.Scope/,
      schema: ~r/use Roost\.Schema/,
      field_constraint: ~r/^\s*field :\w+, .*(required|min|min_length): /m,
      derive: ~r/^\s*derive :/m,
      predicate: ~r/^\s*predicate :/m,
      permit: ~r/^\s*permit /m,
      forbid: ~r/^\s*forbid /m,
      hide: ~r/^\s*hide :/m,
      domain: ~r/use Roost\.Domain/,
      read: ~r/^\s*read :/m,
      search: ~r/^\s*read :.*args: .*arg\./m,
      create: ~r/^\s*create :/m,
      update: ~r/^\s*update :/m,
      delete: ~r/^\s*delete :/m,
      transition: ~r/^\s*transition :/m,
      defoperation: ~r/^\s*defoperation \w+\(\w+, \w+\),/m,
      defoperation_on: ~r/^\s*defoperation \w+\(\w+, \w+, \w+\),\s*on: /m,
      roost_query: ~r/Roost\.query\(/,
      roost_query_pipeline: ~r/import Roost\.Query/,
      strict: ~r/use Roost\.Strict/
    ]
  end

  @fixture_head """
  use Roost.Domain, repo: MyApp.Repo
  import Ecto.Query, only: [from: 2]
  alias MyApp.{Repo, Support}
  alias MyApp.Support.{Rep, Ticket}
  """

  # The fixture's head is lines 2 to 5 of a fragment file; a fragment need not use all of it.
  @fixture_lines 2..5

  test "usage-rules.md stays short" do
    assert @path |> File.read!() |> String.trim_trailing() |> String.split("\n") |> length() <= 300
  end

  test "every unmarked and fragment block compiles, and every declared form has one" do
    blocks = blocks(File.read!(@path))
    compiled = Enum.reject(blocks, &(&1.mark == :wrong))

    for {form, pattern} <- forms() do
      assert Enum.any?(compiled, &Regex.match?(pattern, &1.code)), "no compiled block shows #{form}"
    end

    dir = Path.join(System.tmp_dir!(), "roost_usage_rules_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    files =
      for {block, i} <- Enum.with_index(compiled) do
        file = Path.join(dir, "#{block.mark}_#{i}_line_#{block.line}.ex")
        File.write!(file, source(block, i))
        file
      end

    {result, output} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Kernel.ParallelCompiler.compile(files, return_diagnostics: true)
      end)

    case result do
      {:ok, _modules, %{compile_warnings: compile, runtime_warnings: runtime}} ->
        warnings = Enum.reject(compile ++ runtime, &fixture_noise?/1)
        assert warnings == [], "usage-rules.md blocks warn:\n" <> Enum.map_join(warnings, "\n", &describe/1)

      {:error, errors, _warnings} ->
        flunk("usage-rules.md blocks do not compile:\n" <> Enum.map_join(errors, "\n", &describe/1) <> "\n" <> output)
    end
  end

  defp source(%{mark: :fragment, code: code}, i) do
    "defmodule MyApp.UsageRulesFragment#{i} do\n" <> @fixture_head <> code <> "\nend\n"
  end

  defp source(%{code: code}, _i), do: code

  defp fixture_noise?(%{file: file, position: position}) do
    line = if is_tuple(position), do: elem(position, 0), else: position
    String.starts_with?(Path.basename(to_string(file)), "fragment_") and line in @fixture_lines
  end

  defp describe(%{file: file, position: position, message: message}),
    do: "#{Path.basename(to_string(file))}:#{inspect(position)}: #{message}"

  # Every fenced elixir block, with the marker on the line before its fence and its line number.
  defp blocks(text) do
    lines = text |> String.split("\n") |> Enum.with_index(1)

    {blocks, _} =
      Enum.reduce(lines, {[], nil}, fn
        {"```elixir", n}, {acc, nil} -> {acc, %{line: n, code: [], mark: mark(lines, n)}}
        {"```", _}, {acc, %{} = b} -> {[%{b | code: Enum.join(Enum.reverse(b.code), "\n")} | acc], nil}
        {line, _}, {acc, %{} = b} -> {acc, %{b | code: [line | b.code]}}
        _, state -> state
      end)

    Enum.reverse(blocks)
  end

  defp mark(lines, n) do
    case Enum.at(lines, n - 2) do
      {"<!-- fragment -->", _} -> :fragment
      {"<!-- wrong -->", _} -> :wrong
      _ -> :module
    end
  end
end
