# Roost usage rules

Tests compile the examples except those marked `wrong`. Fragments compile inside a domain.

## 1. What Roost is

- A schema is an Ecto schema: `use Roost.Schema` adds field constraints, derived fields and rules.
- A scoped read is an Ecto query: `Roost.query(scope, Ticket)` composes with `from`, `join` and `Repo`.
- The rule lives on the schema (`permit`, `forbid`, `hide`) and applies to every scoped read and write.
- A domain defines scope-first functions and supplies forms, JSON:API routes (`roost_json_api`) and tools (`roost_mcp`).
- A plain `Repo` call is trusted: it does exactly what Ecto does and checks no rule.

## 2. The declared forms

Required scope facts must be non-nil. For `now()` or `ago/2`, include `:now` (nil gives the current UTC second). A `fact` is found out when a
rule first reads `scope.senior?`, once in a call: use it for what costs a query. In Elixir call `MyApp.Scope.senior?(scope)`; it is no field.

```elixir
defmodule MyApp.Scope do
  use Roost.Scope, required: [:tenant, actor: [:id, :role]]
  defstruct [:actor, :tenant, :now, :on_shift?]
  fact senior?(scope), do: scope.actor.role in [:admin, :lead]
end
```

A schema: constraints on `field`, `predicate` (a named fact that grants nothing), `derive` (a value the database
computes), then the rules after the `schema` block. Rules are order-independent: a row passes when some `permit` for
the ability matches and no `forbid` does. Keys are integers: for UUID tables write `use Roost.Schema, id: :uuid` (or
`:uuid_v7`; it sets the foreign keys too) in every schema, or `config :roost, id: :uuid` once. A rule may ask a
related row's predicate, e.g. `permit :read, ticket.mine?`. In `exists(members, parent(seq) <= last_seq)` and in aggregates
`parent(...)` is the row itself. Search text with `contains(lower(name), lower(arg.text))`. Use `:id` for a plain integer foreign key without `belongs_to`.

```elixir
defmodule MyApp.Support.Rep do
  use Roost.Schema, tenant: :tenant_id
  schema "reps" do
    field :name, :string, required: true
    field :team, :string
    has_many :tickets, MyApp.Support.Ticket
    derive :subjects, :integer, count_distinct(tickets.subject, status == :open)
    derive :open_tickets, :integer, count(tickets, status == :open)
    derive :percent_open, :float, coalesce(open_tickets / count(tickets) * 100, 0)
  end
  permit :read, true
end

defmodule MyApp.Support.Ticket do
  use Roost.Schema, tenant: :tenant_id

  schema "tickets" do
    field :subject, :string, required: true, min_length: 3
    field :status, Ecto.Enum, values: [:open, :closed], default: :open
    field :priority, Ecto.Enum, values: [:low, :normal, :high, :urgent]
    field :sla_hours, :integer, default: 24, min: 1
    field :internal_notes, :string
    field :closed_at, :utc_datetime
    field :deleted_at, :utc_datetime
    belongs_to :rep, MyApp.Support.Rep
    timestamps()

    predicate :mine?, rep_id == actor.id
    derive :overdue?, :boolean, status == :open and inserted_at < ago(sla_hours, :hour)
    derive :rep_label, :string, coalesce(rep.name, "Unassigned")
  end

  permit :all, actor.role == :admin
  permit :read, rep.team == actor.team
  permit [:close_ticket, :raise_priority, :reassign], mine?
  forbid :all, not is_nil(deleted_at)
  hide :internal_notes, unless: actor.role == :admin
  unique :subject, where: "status = 'open'"
end
```

`unique` and `index` put the tenant first; a taken value is a changeset error. `mix roost.gen.migration NAME` writes
what the schemas declare and the migrated database lacks. It only adds: write renames and drops by hand.

A domain declares operations. Roost checks their bare `where:`, `set:`, `to:` and `ensure:` at compile time.

- **Ability.** A write needs a permit for its name, a read for `:read`, unless `ability:` names another. Writes cannot use `:read` or `:all`. Give a read one for rows with
  a second audience: `read :assignable, Ticket, ability: :reassign`. A `defoperation` needs `allow:`, true or a condition on the caller.
- **Input.** Put fields in `accept:` and other inputs in `args:`. `Domain.changeset(name, scope, params)` reports both sets of errors.
  A blank takes the default in a create or argument and clears a field on update. Give typed defaults (`default: 10` for an integer).
  Use child operations for associations and a `defoperation` to update embeds. Name an arguments-only form with `to_form(cs, as: :search)`.
- **A create** also takes `set: [author_id: actor.id, state: :new]`, from constants, the caller, `arg.` and `now()`. Stamp an owner so; do not accept it.
- A create with `conflict: [:user_id, :name]` (a `unique` or primary key) keeps an existing row. With `replace: [:value, n: n + new.n]` it updates it when `where:` holds. The rule must allow both versions.
  If it can keep a row, add `returns: :outcome` for `{:ok, {:written | :kept, row}}` only if the caller may know it existed. `new.` is the proposed row. A cap goes in `ensure:`.
- Put derived fields for routes and tools in `load:`, including on a `defoperation` returning a row or a list of rows. A filter still returns a count.
- A read takes its `args:` after the key, before options. Only its declared `where:` sees them. Expect `{:ok, result}` or `{:error, reason}`.
- **A read's call** takes `where:`, `order_by:`, `limit:`, `page:` and `load:` for derives, relationships and `can:`. A child `Roost.Query` in `load:` filters and sorts, without pages.
  Cursors contain the sort values and primary key. Include them in a list tool's `fields:`. JSON:API always sends the key.
  Ask `only: :count`, `:any?`, `:id` or `[:id, :overdue?]` before writing Ecto for a number or a column. `lock: true` locks the rows until the transaction ends (PostgreSQL).
- **Types of `args:`.** Reuse an enum with `Ticket.__schema__(:type, :priority)`. A list takes `items: [max_length: 400]` per item. Use `blank: true` to keep `""`.
  A `defoperation` also takes `{:one_of, [:private, :public]}` for an atom, `{:map, [name: [type: :string]]}` for an object and `null: true` to keep an explicit nil as a key.
  `description:` on an operation, argument or field is its documentation and what an agent reads.

```elixir
defmodule MyApp.Support do
  use Roost.Domain, repo: MyApp.Repo
  import Ecto.Query, only: [from: 2]
  alias MyApp.Repo
  alias MyApp.Support.{Rep, Ticket}

  read :list_tickets, Ticket
  read :get_ticket, Ticket, by: :id
  read :search, Ticket, args: [text: [type: :string, required: true]], where: contains(lower(subject), lower(arg.text))
  @card [:overdue?, :rep_label]
  read :ticket_card, Ticket, by: :id, load: @card

  create :open_ticket, Ticket, accept: [:subject, :priority], load: @card
  update :bump_ticket, Ticket, ability: :raise_priority, where: priority != :urgent, set: [priority: :urgent]
  transition :close_ticket, Ticket, :status, from: :open, to: :closed, set: [closed_at: now()], target: :any
  delete :remove_ticket, Ticket, set: [deleted_at: now()]

  # Without on:, the body owns row access. This one query can be published as a tool.
  defoperation overdue_count(scope, _args), allow: actor.role == :admin, transaction: false, returns: :integer do
    {:ok, list_tickets(scope, where: expr(overdue?), only: :count)}
  end

  # With on:, a custom write: Roost.update/2 on the target applies tenant, rule and where:.
  defoperation reassign(scope, tickets, args),
    on: Ticket,
    allow: actor.role == :rep,
    where: status == :open,
    args: [rep_id: [type: :integer, required: true]],
    returns: Ticket do
    case Repo.one(from(r in Roost.query(scope, Rep), where: r.id == ^args.rep_id)) do
      %Rep{} = rep -> Roost.update(tickets, set: [rep_id: rep.id])
      nil -> {:error, :not_found}
    end
  end
end
```

Use `expr(...)` in ordinary code. Compose Ecto around a list read with `only: :query` or `Roost.query/3`.
Both seal the rows and masks inside a subquery. Order the result in Ecto. To lock rows on PostgreSQL,
pass `lock: "FOR UPDATE"` to `Roost.query/3`. `Roost.update(target, set: [])` locks a target.

<!-- fragment -->
```elixir
def open_by_team(scope) do
  from(t in Support.list_tickets(scope, only: :query, where: expr(status == :open)),
    join: r in subquery(Roost.query(scope, Rep)),
    on: r.id == t.rep_id,
    group_by: r.team,
    select: {r.team, count(t.id)}
  )
  |> Repo.all()
end
```

`Roost.Query` builds a binding-free pipeline for a domain read. With Ecto imports, qualify the verbs as shown below.

<!-- fragment -->
```elixir
def urgent_first(scope) do
  import Roost.Query, only: [where: 2, order_by: 2, load: 2, limit: 2]

  Ticket
  |> where(priority == :urgent and overdue?)
  |> order_by(desc: :inserted_at)
  |> load([:rep_label, can: [:close_ticket]])
  |> limit(50)
  |> then(&Support.list_tickets(scope, &1))
end
```

## 3. What the syntax does not show

1. **Scoped reads** apply tenant, rules and masks. Rules see the tenant unmasked. Repo calls and events are trusted.
   Aggregate local argument-free SQL derives only over unmasked inputs. One hidden column value makes a
   value aggregate nil even for duplicates. `count_distinct` accepts integers, IDs, UUIDs and strings.
2. **Sealing.** `Roost.query/3` is a subquery: `or_where: true` around it widens nothing. Whatever you join to it is
   your trusted choice: join other scoped queries, not raw schemas.
3. **Two-valued logic in rules and filters.** A comparison with a missing side is false, `!=` included, and `not` is
   exact: `forbid :x, team != actor.team` skips a missing team, `forbid :x, not (team == actor.team)` does not. `x == nil`
   raises. Use `is_nil`. `in` takes a list or a list fact. A missing fact or a nonboolean condition raises.
   `/` returns a float or nil for missing inputs or zero. Keep float and decimal sums and averages out of rules, writes and page keys or filters.
4. **What a write returns.** `update`, `transition` and `delete` take one row (`target: :one`) unless they declare
   `target: :many` (a list, all or nothing, or a filter, returning a count) or `target: :any`. The row is read back
   through its read rule and masks. `{:ok, %Roost.NotVisible{id: id}}` means it was written and is now hidden.
   Never retry it. A hard delete returns `{:ok, {:deleted, id}}`.
5. **Three error modes**, per operation with `errors:`. `:readable` (default): `:not_found` when the caller cannot
   read the row, `:not_allowed` when they can. `:opaque`: always `:not_found`. `:detailed`: as `:readable`, but
   `:forbidden` (the rule) or `:conflict` (the precondition) for a readable row. In every mode a denied gate or create
   is `:not_allowed`, a failed `ensure:` `:ensure_failed`, a list miss `:not_found`, and invalid input
   `{:error, %Ecto.Changeset{}}`.
6. **Who owns the commit.** `Support.transact/2` takes a function or an `Ecto.Multi` and Repo options. A body error rolls back writes unless `transaction: false`.
   `use Roost.Transaction` in the Repo includes its transactions and `Repo.after_commit/1` callbacks. Handlers and callbacks start with fresh facts after commit.
   In an unobserved transaction Roost warns and drops events. Explicit callbacks raise. Put durable jobs in the transaction.

## 4. Trusted code

These bypass every rule: a `Repo` call on a schema, event handlers and `Roost.explain/5`. Use them only for work that must see everything (a capacity count, a job, a fixture), and mark each read with
`trusted: true`:

<!-- fragment -->
```elixir
# Trusted: counts every open ticket of the rep, including ones this actor cannot see.
def rep_load(rep) do
  open = from(t in Ticket, where: t.rep_id == ^rep.id and t.status == :open)
  Repo.aggregate(open, :count, trusted: true)
end
```

Strict mode is one line in the Repo. With it, a query that reads a protected schema (a tenant, a rule or a mask) in
its `from` or a join raises unless Roost issued it, it is composed around `Roost.query/3`, or it passes
`trusted: true`. It is a development aid, not a security boundary.

```elixir
defmodule MyApp.Repo do
  use Ecto.Repo, otp_app: :my_app, adapter: Ecto.Adapters.Postgres
  use Roost.Transaction
  use Roost.Strict, enabled: Mix.env() == :test
end
```

Only queries are checked, not struct writes, nor a schema inside a CTE, a union or a subquery in `where` or `select`.
`Repo.get`, `Repo.preload` and `Repo.reload` issue queries, so they need `trusted: true`.

## 5. Mistakes to avoid

A raw `Repo` read of a protected schema ignores the tenant, the rules and the masks.

<!-- wrong -->
```elixir
ticket = Repo.get!(Ticket, id)
```
<!-- fragment -->
```elixir
def show(scope, id), do: Support.get_ticket(scope, id)
```

Importing `Ecto.Query` and `Roost.Query` together: `where`, `order_by`, `limit` and `offset` clash, and `update/3` clashes with a domain's `update`.

<!-- wrong -->
```elixir
import Ecto.Query
import Roost.Query
```
<!-- fragment -->
```elixir
require Roost.Query, as: Q
def open_tickets(scope), do: Support.list_tickets(scope, Q.where(Ticket, status == :open))
```

`allow:` reads only facts of the scope: `actor.role == :admin`, `scope.internal?`. A condition on the row goes in a
`permit` or the operation's `where:`, any other in the body.

<!-- wrong -->
```elixir
defoperation escalate(scope, tickets, args), on: Ticket, allow: rep_id == actor.id do
```
<!-- fragment -->
```elixir
defoperation escalate(_scope, tickets, _args), on: Ticket, ability: :raise_priority, allow: actor.role == :rep, where: priority != :urgent do
  Roost.update(tickets, set: [priority: :urgent])
end
```

Build the scope from the session only: merging params into it lets the client choose its tenant or role.

<!-- wrong -->
```elixir
scope = %{scope | tenant: params["tenant_id"]}
```
<!-- fragment -->
```elixir
def open_from_params(scope, params), do: Support.open_ticket(scope, Map.take(params, ["subject", "priority"]))
```

Matching a bare `{:ok, row}` after a write also matches `%Roost.NotVisible{}`. Match the struct.

<!-- wrong -->
```elixir
{:ok, ticket} = Support.close_ticket(scope, id)
```
<!-- fragment -->
```elixir
def close(scope, id) do
  case Support.close_ticket(scope, id) do
    {:ok, %Ticket{} = ticket} -> {:closed, ticket}
    {:ok, %Roost.NotVisible{}} -> :closed_out_of_sight
    {:error, reason} -> {:error, reason}
  end
end
```

## 6. Check your work

- `mix roost.rules MyApp.Support MyApp.Support.Ticket` shows abilities, `accept:`, `set:`, rules and masks.
- `mix roost.rules --check` fails when a `permit` or `forbid` names an ability no operation has (a typo) or an operation's
  ability has no permit. Run it in CI, with `mix roost.gen.migration --check` after migrating.
- `Roost.explain(MyApp.Support, scope, :close_ticket, id)` is `{:ok, %Roost.Explanation{}}`: each permit and forbid
  with `matched?`, the `where:` with `held?`, the gate and `allowed?`. It reads rows the scope cannot, so use it in
  tests and development only; never return it to a caller.
- Test every permit with an owner, a teammate and another tenant. Check a keyed read with
  `only: :id`, and a write on an existing row with `can?/3`, or by running it when its `where:` reads arguments.
- Run tests with strict mode on; add `trusted: true` only where reading everything is the point.
