# Roost

Declare your domain on Ecto, and derive the rest: functions, forms, SQL, an API, tools for agents, access rules
and migrations. The idea comes from [Ash](https://ash-hq.org). Roost keeps it and leaves Ecto in charge.

[Start the interactive tutorial](https://hexdocs.pm/roost/0.4.1/guides/tutorial.html) · [Compare Roost with Ash and Ecto](https://hexdocs.pm/roost/0.4.1/guides/comparison.html)

You say what your data is and what can be done with it:

```elixir
defmodule Helpdesk.Support.Ticket do
  use Roost.Schema, tenant: :tenant_id

  schema "tickets" do
    field :subject, :string, required: true, min_length: 3
    field :status, Ecto.Enum, values: [:open, :closed], default: :open
    field :sla_hours, :integer, default: 24
    field :closed_at, :utc_datetime
    belongs_to :representative, Helpdesk.Support.Representative
    timestamps()

    derive :overdue?, :boolean, status == :open and inserted_at < ago(sla_hours, :hour)
  end

  permit [:read, :open_ticket], representative.team == actor.team
  permit :close_ticket, representative_id == actor.id
end

defmodule Helpdesk.Support do
  use Roost.Domain, repo: Helpdesk.Repo
  alias Helpdesk.Support.Ticket

  read :list_tickets, Ticket

  read :search_tickets, Ticket,
    args: [text: [type: :string, required: true, max_length: 80]],
    where: contains(lower(subject), lower(arg.text))

  create :open_ticket, Ticket, accept: [:subject, :representative_id]
  transition :close_ticket, Ticket, :status, from: :open, to: :closed, set: [closed_at: now()]
end
```

And you get:

| | |
|---|---|
| **Functions** | `Support.list_tickets(scope, where: expr(overdue?), load: [:representative])`, `Support.close_ticket(scope, id)`. The scope says who is asking. They return your Ecto structs |
| **Forms** | `to_form(Support.changeset(:open_ticket, scope))`, with the fields' own constraints as validations |
| **SQL** | One `UPDATE` for closing a ticket, with the state it must be in, the rule and the tenant in its `WHERE` |
| **An HTTP API** | `patch :close_ticket, fields: [:id, :status]` serves JSON:API with an OpenAPI document |
| **Agent tools** | `tool :close_ticket, fields: [:id, :status]` offers the operation in the app or over MCP, as the person the agent works for |
| **Migrations** | `mix roost.gen.migration add_tickets` writes what the schemas say and the database lacks |

Try [one search end to end](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/test/helpdesk/events_api_test.exs).
`Support.changeset(:search_tickets, scope, params)` validates the form. The published route takes
`filter[text]=printer`. The agent tool takes `{"text":"printer"}`. All three use the same declaration.
For a write that takes both fields and arguments, [one Phoenix form](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/test/helpdesk/permissions_forms_test.exs)
shows both sets of errors.

The schema is an Ecto schema. The input is an Ecto changeset. Row conditions run in SQL.
You can finish a scoped query with `from` and run a transaction on your own Repo.

## Install

Use Elixir 1.18 or later and your Ecto database adapter. Add Roost to `mix.exs` and run `mix deps.get`.

```elixir
{:roost, "~> 0.4.0"}
```

Add either adapter if your application needs it. Each has its own release series.

```elixir
{:roost_json_api, "~> 0.1.0"},
{:roost_mcp, "~> 0.1.0"}
```

To use UUID v7 keys in every schema, set `config :roost, id: :uuid_v7`.

You can adopt it one schema at a time. Change `use Ecto.Schema` to `use Roost.Schema`, add the rules, and move
one read to a domain. Plain `Repo` calls keep working and check nothing.

## What belongs in a declaration?

Start with a function in your Phoenix context. Give Roost the decisions you would have to repeat.

| When you need to… | Write… |
|---|---|
| Show the same overdue flag you filter by | A `derive` on the [schema](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/lib/helpdesk/support/ticket.ex) |
| Search from a form, an HTTP client and an assistant | One `read` with `args:`. Each client gets the fields and operations you choose, including all fields in its page cursors |
| Return the same card after opening a ticket and when visiting it later | One list of fields, shared by `create` and `read` as [`load: @card`](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/lib/helpdesk/support.ex) |
| Group the search results | [Ordinary Ecto](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/lib/helpdesk/reports.ex) over the read with `only: :query` |
| Assign a ticket, record the reason and enqueue a job together | A function or `Ecto.Multi` in `transact`. Use `defoperation` when the workflow needs its own gate, inputs, result or event |
| Offer a few operations to a model running in your app | A [short list of tools](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/lib/helpdesk/finder.ex). Pass the caller's scope yourself |

Server code that already has everything it needs can stay a function. A report that needs
its own route or tool can be a `defoperation` with `returns:` and `transaction: false`.
That choice leaves any commits to the body.

## Learn it

| Read | For |
|---|---|
| [Tutorial](https://hexdocs.pm/roost/0.4.1/guides/tutorial.html) | The language, one idea at a time. Try the interactive examples or save the page for offline use |
| [Next to Ash and Ecto](https://hexdocs.pm/roost/0.4.1/guides/comparison.html) | The same tasks written each way, and how to move from Ash |
| [Usage rules](usage-rules.md) | Every form and the common mistakes in one short file. Coding agents should start here |
| [Expressions](docs/expressions.md) | Which types may meet, and what may decide a rule or a page |
| [Helpdesk](https://hexdocs.pm/roost/0.4.1/guides/tutorial.html#start) | A complete application on SQLite or PostgreSQL, with Oban, PubSub, JSON:API and agent tools |
| [JSON:API package](https://hexdocs.pm/roost_json_api/0.1.0/) | An HTTP surface over a domain, with an OpenAPI document |
| [MCP package](https://hexdocs.pm/roost_mcp/0.1.0/) | A domain's operations as tools for agents |

## How do I...

| Question | Answer |
|---|---|
| Let one permission cover several writes? | Give them the same `ability: :raise_priority` and name it in one permit. `mix roost.rules --check` fails on a rule name no operation has. |
| Find out why Bob cannot close a ticket? | `Roost.explain(Support, bob, :close_ticket, id)` lists each permit and forbid and whether it matched. It reveals rows Bob cannot read, so use it in tests and development only. |
| What does a single-row update return? | The row, read back as the caller may see it. If they can no longer read it, `{:ok, %Roost.NotVisible{id: id}}`: the write happened, so do not retry. Match `{:ok, %Ticket{} = ticket}`. |
| Write to several tables? | `defoperation escalate_ticket(scope, tickets, args), on: Ticket, ...`. In the body `Roost.update(tickets, ...)` applies the rule, and the rest is ordinary code in the same transaction. |
| Is this ticket eligible for a close button? | `load: [can: [:close_ticket]]` on the read, or `Support.can?(scope, :close_ticket, ticket)`. The write checks again. |
| Count rows, or get one column? | List reads take `only: :count` or `only: :any?`. Both list and keyed reads take `only: :id` or `only: [:id, :subject]`. |
| Group a search result in Ecto? | `{:ok, query} = Support.search_tickets(scope, params, only: :query)`. Use it in `from` as [Helpdesk does](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/lib/helpdesk/reports.ex). |
| Search by a piece of text? | `Support.search_tickets(scope, text: "printer")` gives `{:ok, tickets}` or `{:error, changeset}`. The same `args:` give a form, an OpenAPI parameter and a tool input. |
| Fill in the owner of a new row? | `set: [author_id: actor.id]` on the `create`, rather than accepting it. |
| Insert or update? | `conflict: [:user_id, :name], replace: [:value]` on the `create`. |
| Return a ticket ready to display? | Share `load: @card` across `read`, `create` and `defoperation`, as in [Helpdesk](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/lib/helpdesk/support.ex). The write loads the fields before commit. HTTP and MCP reuse that result. |
| Was the import a retry? | `conflict: [:id], returns: :outcome` gives `{:written, row}` or `{:kept, row}` inside `{:ok, …}`. A conditional replacement also counts as a write. The tag can reveal an existing row even when hidden. |
| Read a row and then write it safely? | `Support.get_ticket(scope, id, lock: true)` in a transaction, on PostgreSQL. |
| Let others see a row for one purpose? | `read :assignable, Ticket, ability: :reassign`, with a permit of its own. `:read` stays with its owners. |
| Ask a costly question about the caller? | `fact active?(scope), do: ...` in the scope. It runs when a rule first reads `scope.active?`, once in a call. |
| Total something across related rows? | `derive :open_hours, :integer, sum(tickets.sla_hours, status == :open)`. Also `count`, `count_distinct`, `min`, `max` and `avg`. A value hidden from the caller makes the result `nil`, not a partial total. |
| Refuse a value that is taken? | `unique :slug` below the schema. It is unique within the tenant, a taken one is an error on the field, and the migration has the index. |
| Say what an operation is for? | `description:` on the operation, an argument or a field. It becomes documentation, OpenAPI text and what an agent reads. |
| Load only some related rows? | With `require Roost.Query, as: Q`, pass `load: [tickets: Q.where(Ticket, status == :open)]`. |
| Catch a read that skips the rules? | `use Roost.Strict, enabled: Mix.env() == :test` in the Repo. A raw read of a protected schema raises unless it says `trusted: true`. |
| Send events? | `notify:` on the domain. Events go out after the outermost `Support.transact/1` commits and are dropped on rollback. It takes an `Ecto.Multi` too. |
| Already using `Repo.transact`? | Add `use Roost.Transaction` to the Repo to deliver events and `Repo.after_commit/1` callbacks together, as in [Helpdesk](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/test/helpdesk/events_api_test.exs). |

## Limits

- PostgreSQL and SQLite only. MySQL is not supported: it has no `RETURNING`.
- The Repo is trusted. A direct `Repo` call, an event handler and a custom operation's own `Repo` writes check
  no rule. Strict mode sees queries, not inserts or struct updates, and is a development aid, not a security
  boundary.
- `can?` is a snapshot. The write checks again when it runs.
- Generated migrations only add, and cannot see a rename. Read them before running them.
- The MCP package serves tools only and does not sign anybody in.
- Events live in memory. If losing one matters, insert an Oban job in the same transaction.
- Association changes are refused in a managed write. Use a child operation for each related row.
- Aggregates need an index on the child's foreign key, together with the tenant. See the
  [benchmarks](docs/aggregate-performance.md).

## Contribute

[ARCHITECTURE.md](ARCHITECTURE.md) explains how it works, [the decisions](docs/DECISIONS.md) why, and
[open work](docs/open-work.md) what is left. To run the checks in a source checkout, start with the following commands.

```bash
mix deps.get
```

```bash
mix test
```

That runs on SQLite in memory. `ROOST_PG=1 mix test` adds a local PostgreSQL, over the `/tmp` socket as the
current user, in a database it creates and drops (`ROOST_PG_SOCKET_DIR` and `ROOST_PG_USER` override those).
Random rules, rows and callers are compared with an independent model of the language on both databases.
