defmodule Mix.Tasks.Roost.Rules do
  @shortdoc "Lists domain operations or schema rules and predicates, or checks ability names"
  @moduledoc """
  Prints operation boundaries, including `accept:` fields and `set:` assignments,
  and schema rules without executing application queries.

      $ mix roost.rules Helpdesk.Support Helpdesk.Support.Ticket

  With `--check`, checks that the abilities the rules name are the abilities the operations
  have (see `Roost.Rules.check/2`) and exits non-zero listing each finding. With no modules it
  checks every Roost domain in the current Mix application. `--extra ability` (repeatable)
  names an ability used only through direct kernel calls.

      $ mix roost.rules --check
      $ mix roost.rules --check Helpdesk.Support --extra export_ticket
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, names} = OptionParser.parse!(args, strict: [check: :boolean, extra: :keep])
    Mix.Task.run("compile")

    if opts[:check], do: check(names, Keyword.get_values(opts, :extra)), else: print(names)
  end

  defp check(names, extra) do
    domains = if names == [], do: app_domains(), else: Enum.map(names, &domain!/1)
    extra = Enum.map(extra, &String.to_atom/1)

    case Roost.Rules.check(domains, extra: extra) do
      [] ->
        Mix.shell().info("roost.rules --check: #{length(domains)} domain(s), no findings")

      findings ->
        Mix.raise("roost.rules --check found:\n" <> Enum.map_join(findings, "\n", &("  " <> Roost.Rules.describe(&1))))
    end
  end

  defp app_domains do
    app = Mix.Project.config()[:app]
    Application.load(app)
    for mod <- Application.spec(app, :modules) || [], Roost.Domain.domain?(mod), do: mod
  end

  defp domain!(name) do
    mod = Module.concat([name])
    if Roost.Domain.domain?(mod), do: mod, else: Mix.raise("#{name} is not a Roost domain")
  end

  defp print([]), do: Mix.raise("usage: mix roost.rules DomainOrSchema [...] | mix roost.rules --check [Domain ...]")

  defp print(names) do
    names
    |> Enum.map(fn name ->
      mod = Module.concat([name])

      cond do
        Roost.Schema.schema?(mod) ->
          "#{name}\n#{Roost.Rules.list(mod)}"

        Roost.Domain.domain?(mod) ->
          Enum.map_join(Roost.manifest(mod).operations, "\n", &"#{name}.#{&1.name}  #{describe(&1)}")

        true ->
          Mix.raise("#{name} is not a Roost domain or schema")
      end
    end)
    |> Enum.join("\n\n")
    |> Mix.shell().info()
  end

  defp describe(%{kind: :action} = op) do
    suffix = if op.custom.transaction, do: "", else: "  transaction: false"
    "allow #{Roost.Expr.format(op.allow)}  returns #{inspect(op.returns)}#{suffix}"
  end

  defp describe(%{custom: %{run: true}} = op) do
    where = if op.where, do: "  where #{Roost.Expr.format(op.where)}", else: ""

    "#{op.kind} #{inspect(op.schema)}  ability #{inspect(op.ability)}  allow #{Roost.Expr.format(op.allow)}" <>
      "#{where}  check callback"
  end

  # A read's ability is :read unless it says otherwise, and only then is it printed.
  defp describe(op) do
    opts =
      for key <- [:ability, :by, :load, :limit, :target, :where, :transition, :ensure],
          op[key] not in [nil, false],
          key != :ability or op.ability != :read,
          do: "  #{key} #{if key in [:where, :ensure], do: Roost.Expr.format(op[key]), else: inspect(op[key])}"

    accept = if op.accept != [], do: "  accept: #{inspect(Enum.map(op.accept, & &1.name))}", else: ""
    conflict = if op.conflict != [], do: "  conflict: #{inspect(op.conflict)}", else: ""
    returns = if op.returns == :outcome, do: "  returns: :outcome", else: ""

    "#{op.kind} #{inspect(op.schema)}#{Enum.join(opts)}#{accept}" <>
      assignments(:set, op.set) <> conflict <> assignments(:replace, op.replace) <> returns
  end

  defp assignments(_, []), do: ""

  defp assignments(key, fields) do
    values = Enum.map_join(fields, ", ", fn {field, e} -> "#{field}: #{Roost.Expr.format(e)}" end)
    "  #{key}: [#{values}]"
  end
end
