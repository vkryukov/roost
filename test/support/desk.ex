defmodule Roost.Test.Desk.Scope do
  use Roost.Scope, actor: :user, tenant: :org, required: [:org, user: [:role]]
  defstruct [:user, :org, :now]
end

defmodule Roost.Test.Desk.Agent do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_agents" do
    field(:name, :string, required: true)
    field(:team, :string)
    field(:active?, :boolean, default: true, source: :active)
    has_many(:cases, Roost.Test.Desk.Case)

    derive :open_cases, :integer, count(cases, status == :open)

    derive :overloaded?, :boolean, open_cases >= arg.max_open, args: [max_open: [type: :integer, default: 2]]
    derive :capacity, :string, from: [:overloaded?], with: &__MODULE__.capacity/2
    derive :badge, :string, from: [:name, :capacity], with: &__MODULE__.badge/2
  end

  permit :read, actor.role in [:admin, :agent]
  permit :rename_agent, actor.role == :admin

  def capacity(agent, _scope), do: if(agent.overloaded?, do: "full", else: "free")
  def badge(agent, _scope), do: "#{agent.name} (#{agent.capacity})"
end

defmodule Roost.Test.Desk.Sla do
  def hours_left(c, scope), do: c.sla_hours - DateTime.diff(scope.now, c.inserted_at, :hour)
  def doubled(c, _scope), do: c.hours_left * 2
end

defmodule Roost.Test.Desk.Case do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:subject, :string, required: true, min_length: 3, max_length: 40)
    field(:status, Ecto.Enum, values: [:open, :closed], default: :open)
    field(:priority, Ecto.Enum, values: [:low, :normal, :high, :urgent], default: :normal)
    field(:code, :string, format: ~r/^[A-Z]{2}-\d+$/)
    field(:sla_hours, :integer, default: 24, min: 1, max: 720)
    field(:version, :integer, default: 1)
    field(:notes, :string)
    field(:deleted_at, :utc_datetime)
    field(:closed_at, :utc_datetime)
    field(:due_on, :date)
    belongs_to(:agent, Roost.Test.Desk.Agent)
    timestamps()

    derive :label, :string, coalesce(agent.name, "Unassigned") <> " [" <> priority <> "]"

    derive :next_priority,
           :string,
           expr(
             cond do
               priority == :low -> "normal"
               priority == :normal -> "high"
               true -> "urgent"
             end
           )

    derive :hours_left, :integer, from: [:sla_hours, :inserted_at], with: &Roost.Test.Desk.Sla.hours_left/2
    derive :double_left, :integer, from: [:hours_left], with: &Roost.Test.Desk.Sla.doubled/2
  end

  @all [
    :read,
    :open_case,
    :open_case_upper,
    :open_case_custom,
    :close_case,
    :bump_case,
    :retitle_case,
    :remove_case,
    :purge_case,
    :purge_cases,
    :assign_case,
    :escalate_case
  ]
  permit @all, actor.role == :admin
  permit :read, actor.role == :agent and agent.team == actor.team
  permit [:close_case, :bump_case, :retitle_case, :escalate_case], actor.role == :agent and agent_id == actor.id
  permit :open_case, actor.role == :agent
  forbid :all, not is_nil(deleted_at)
  hide :notes, unless: actor.role == :admin
end

defmodule Roost.Test.Desk.Note do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_notes" do
    field(:case_id, :integer)
    field(:actor_id, :integer)
    field(:body, :string)
  end

  permit :read, actor.role == :admin
end

defmodule Roost.Test.Desk.Tag do
  use Roost.Schema, id: :uuid_v7, tenant: :tenant_id, tenant_type: :integer

  schema "desk_tags" do
    field(:name, :string, required: true)
  end

  permit [:read, :add_tag], actor.role == :admin
end

defmodule Roost.Test.Desk.Priority do
  import Roost.Expr

  def one_step_up do
    expr(
      cond do
        priority == :low -> :normal
        priority == :normal -> :high
        true -> :urgent
      end
    )
  end
end

defmodule Roost.Test.Desk.Ops do
  @moduledoc "Operation bodies kept in their own module: plain Elixir around Roost.update/2."
  import Roost.Expr
  alias Roost.Test.Desk.{Note, Priority}

  def escalate(cases, %{reason: reason}, scope) do
    repo = cases.repo

    with {:ok, c} <-
           Roost.update(cases,
             where: expr(priority != :urgent),
             set: [priority: Priority.one_step_up(), version: expr(version + 1)]
           ),
         {:ok, _note} <-
           repo.insert(%Note{
             tenant_id: c.tenant_id,
             case_id: c.id,
             actor_id: Roost.Scope.actor(scope).id,
             body: "escalated: " <> reason
           }) do
      {:ok, c}
    end
  end

  def assign(cases, %{agent_id: agent_id, expected_version: version}, scope) do
    with {:ok, agent} <- fetch_agent(cases.repo, scope, agent_id) do
      Roost.update(cases,
        where: expr(status == :open and version == ^version),
        set: [agent_id: agent.id, version: expr(version + 1)]
      )
    end
  end

  defp fetch_agent(repo, scope, id) do
    import Ecto.Query, only: [from: 2]

    case repo.one(from(a in Roost.query(scope, Roost.Test.Desk.Agent), where: a.id == ^id and a.active?)) do
      nil -> {:error, :not_found}
      agent -> {:ok, agent}
    end
  end

  def headcount(%{team: team}, scope), do: {:ok, "#{team} for #{scope.user.role}"}

  def fail(_args, _scope), do: {:error, :nope}

  def probe(%{amount: amount}, %{repo: repo}), do: {:ok, {amount, repo.in_transaction?()}}
end

defmodule Roost.Test.Desk.Events do
  @moduledoc "Sends every event to the process that ran the operation, so a test can see it."
  def handle_event(event), do: send(self(), {:roost_event, event})
end

# One domain per test repo: a domain is bound to its Repo.
for {repo, name} <- [{Roost.Test.SqliteRepo, Sqlite}, {Roost.Test.PgRepo, Postgres}] do
  defmodule Module.concat(Roost.Test.Search, name) do
    use Roost.Domain, repo: repo
    alias Roost.Test.Desk.Case

    @inputs [
      text: [type: :string, required: true, max_length: 40, description: "Part of a subject."],
      ids: {:array, :integer}
    ]
    @matches expr(contains(lower(subject), lower(arg.text)) and (is_nil(arg.ids) or id in arg.ids))
    read :search, Case, args: @inputs, where: @matches, order_by: [:id]
    read :lookup, Case, by: :id, args: @inputs, where: @matches
    update :bump_case, Case, args: @inputs, where: @matches, set: [version: version + 1]
    read :notes, Case, args: [text: :string], where: contains(notes, arg.text)
    read :find_agent, Roost.Test.Desk.Agent, by: :name, load: [overloaded?: [max_open: 3]]
    update :rename_agent, Roost.Test.Desk.Agent, accept: [:name], load: [:badge, overloaded?: [max_open: 3]]

    read :by_priority, Case,
      args: [levels: {:array, Case.__schema__(:type, :priority)}],
      where: priority in arg.levels
  end

  defmodule Module.concat(Roost.Test.QuietDesk, name) do
    use Roost.Domain, repo: repo

    defoperation headcount(scope, args), allow: true, args: [team: :string] do
      Roost.Test.Desk.Ops.headcount(args, scope)
    end

    update :retitle_case, Roost.Test.Desk.Case, accept: [:subject, :code, :priority]
  end

  defmodule Module.concat(Roost.Test.Desk, name) do
    use Roost.Domain, repo: repo, notify: [Roost.Test.Desk.Events]
    alias Roost.Test.Desk.{Agent, Case, Priority, Tag}

    read :list_cases, Case
    read :get_case, Case, by: :id
    read :open_cases, Case, where: status == :open, order_by: [asc: :id], load: [:label]
    read :list_agents, Agent

    create :open_case, Case, accept: [:subject, :priority, :code, :sla_hours]
    create :open_case_upper, Case, accept: [:subject], validate: &Roost.Test.Desk.Checks.upper/1
    create :open_case_custom, Case, changeset: &Roost.Test.Desk.Checks.custom/2
    create :add_tag, Tag, accept: [:name]

    transition :close_case, Case, :status,
      from: :open,
      to: :closed,
      set: [closed_at: now(), version: version + 1],
      target: :any

    update :bump_case, Case, where: priority != :urgent, set: [priority: Priority.one_step_up()]
    update :retitle_case, Case, accept: [:subject, :code], ensure: subject != "forbidden"

    # Bodies that live in Roost.Test.Desk.Ops: each is a one-line call.
    defoperation escalate_case(scope, cases, args),
      on: Case,
      allow: true,
      target: :one,
      errors: :detailed,
      args: [reason: [type: :string, required: true, min_length: 10]] do
      Roost.Test.Desk.Ops.escalate(cases, args, scope)
    end

    defoperation assign_case(scope, cases, args),
      on: Case,
      allow: true,
      target: :one,
      args: [agent_id: :integer, expected_version: :integer] do
      Roost.Test.Desk.Ops.assign(cases, args, scope)
    end

    delete :remove_case, Case, set: [deleted_at: now()]
    delete :purge_case, Case, errors: :opaque
    delete :purge_cases, Case, target: :many

    defoperation headcount(scope, args), allow: true, args: [team: :string] do
      Roost.Test.Desk.Ops.headcount(args, scope)
    end

    defoperation always_fails(scope, args), allow: true do
      Roost.Test.Desk.Ops.fail(args, scope)
    end

    defoperation probe(scope, args), allow: true, args: [amount: [type: :integer, min: 1]] do
      Roost.Test.Desk.Ops.probe(args, scope)
    end
  end
end

defmodule Roost.Test.Desk.Checks do
  import Ecto.Changeset

  def upper(cs) do
    validate_change(cs, :subject, fn :subject, s ->
      if s == String.upcase(s), do: [], else: [subject: "must be upper case"]
    end)
  end

  def custom(data, params), do: data |> cast(params, [:subject]) |> validate_required([:subject])
end
