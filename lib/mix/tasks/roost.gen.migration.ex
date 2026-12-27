defmodule Mix.Tasks.Roost.Gen.Migration do
  @shortdoc "Writes a migration for what the schemas declare and the database lacks"
  @moduledoc """
  Compares the Roost schemas of the application with its database and writes the difference as an Ecto
  migration. See `Roost.Migration` for what it covers.

      $ mix ecto.migrate
      $ mix roost.gen.migration add_priority

  Read the file before running it: it is a starting point, and yours to edit.

  ## Options

    * `--check` - write nothing, and exit with an error when something is missing. For CI, after migrating
    * `-r`, `--repo` - the repo, when the application has more than one
  """
  use Mix.Task
  alias Roost.Migration

  @impl true
  def run(argv) do
    {opts, args} = OptionParser.parse!(argv, strict: [check: :boolean, repo: :string], aliases: [r: :repo])
    name = name!(args, opts[:check])
    Mix.Task.run("app.config")
    app = Mix.Project.config()[:app]
    repo = repo!(opts[:repo], app)
    Application.load(app)
    schemas = for m <- Application.spec(app, :modules) || [], Roost.Schema.schema?(m), do: m

    {:ok, plan, _} = Ecto.Migrator.with_repo(repo, &plan(&1, schemas))
    for note <- plan.notes, do: Mix.shell().info("note: " <> note)

    cond do
      plan.changes == [] -> Mix.shell().info("#{inspect(repo)} has everything #{length(schemas)} schemas declare")
      opts[:check] -> Mix.raise("the schemas declare what the database lacks:\n\n" <> source(plan, repo, "missing"))
      true -> write(plan, repo, name)
    end
  end

  defp name!([name], nil) do
    if name =~ ~r/\A[a-z][a-z0-9_]*\z/, do: name, else: Mix.raise("#{name} is not a name like add_priority")
  end

  defp name!([], true), do: nil
  defp name!(_, _), do: Mix.raise("usage: mix roost.gen.migration NAME, or mix roost.gen.migration --check")

  defp repo!(nil, app) do
    case Application.get_env(app, :ecto_repos, []) do
      [repo] -> repo
      repos -> Mix.raise("name a repo with -r; the application has #{inspect(repos)}")
    end
  end

  defp repo!(name, _app), do: Module.concat([name])

  defp plan(repo, schemas) do
    pending = for {:down, version, name} <- Ecto.Migrator.migrations(repo), do: "#{version} #{name}"
    if pending != [], do: Mix.raise("run mix ecto.migrate first; not run yet: #{Enum.join(pending, ", ")}")
    Migration.plan(repo, schemas)
  end

  defp source(plan, repo, name) do
    module = Module.concat([repo, Migrations, Macro.camelize(name)])
    plan.changes |> Migration.source(module) |> IO.iodata_to_binary()
  end

  defp write(plan, repo, name) do
    folder = Path.join(Mix.EctoSQL.source_repo_priv(repo), "migrations")
    File.mkdir_p!(folder)
    if Path.wildcard(Path.join(folder, "*_#{name}.exs")) != [], do: Mix.raise("there is a migration named #{name}")
    path = Path.join(folder, "#{Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")}_#{name}.exs")
    File.write!(path, source(plan, repo, name))
    Mix.shell().info("wrote #{Path.relative_to_cwd(path)}")
  end
end
