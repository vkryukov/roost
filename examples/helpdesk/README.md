# Helpdesk with Roost

The domain from [docs/tutorial.html](../../docs/tutorial.html), as a separate Mix project.
In the repository it uses the local packages. To run it with the published packages, unpack the example first.

```sh
mix hex.package fetch roost 0.4.1 --unpack --output roost-0.4.1
cd roost-0.4.1/examples/helpdesk
```

It runs on SQLite, so there is no server to set up. The same code runs on PostgreSQL. Oban's job table lives in the
same database on both.

## Run it

```bash
mix deps.get
```

```bash
mix test
```

`mix test` creates and migrates `helpdesk_test.db` first. The SQLite driver comes prebuilt for common systems; on
others it needs a C compiler.

To run the tests on PostgreSQL:

```bash
ROOST_PG=1 mix test
```

Connection settings come from `PGHOST` (a host name or a socket directory; default `localhost`), `PGUSER`
(default: the current user) and `PGPASSWORD`. [The configuration](config/config.exs) chooses the database, and each has a
build folder of its own.

The tests run in strict mode: [the Repo](lib/helpdesk/repo.ex) has
`use Roost.Strict, enabled: Mix.env() == :test`, so a raw read of a ticket, representative or
audit row raises unless it passes `trusted: true`, as the capacity count in `assign_ticket` and
[the Oban worker](lib/helpdesk/workers/notify_assignee.ex) do.

## Follow one search

[The domain](lib/helpdesk/support.ex) declares a required piece of the subject. Try
`Support.search_tickets(scope, text: "printer")` or pass form parameters and options as
`Support.search_tickets(scope, params, only: :count)`. The form starts with
`Support.changeset(:search_tickets, scope, params)`.

[The route](lib/helpdesk_web/api.ex) takes `GET /tickets/search?filter[text]=printer`.
[The local assistant](lib/helpdesk/finder.ex) can call just this search with
`%{"text" => "printer"}`. [The HTTP endpoint](lib/helpdesk_web/tools.ex) also offers writes. The
[integration test](test/helpdesk/events_api_test.exs) uses all four and shows what changes
when the agent runs on behalf of a different representative. [The status report](lib/helpdesk/reports.ex)
then takes the same search as a sealed Ecto query with `only: :query` and groups the matching tickets.

The team report uses Ecto to group rows, then declares its result once in `team_report`.
Try `GET /reports/teams` and the `team_report` tool. Both show just the teams with tickets
visible to the caller. The test compares the OpenAPI component and the MCP output schema.

## Trace a ticket card

Open [the tutorial](../../docs/tutorial.html) in a browser: its chapter on rules lets you switch between
these people. [A test](test/helpdesk/tutorial_test.exs) checks those answers and the code the tutorial quotes.

| Reader | Result for “Printer on fire” | Why |
|---|---|---|
| Admin in the ticket’s tenant | Notes show `"vip customer"` | The admin passes both the row and field checks. |
| Ann in Billing | Notes show `nil` | The team matches and the notes mask applies. |
| Dee in Billing | Notes show `nil`; closing it gives `{:error, :not_allowed}` | Dee may read a teammate's ticket but not close it. |
| Bob in Tech | `{:error, :not_found}` | His team cannot see the ticket. |

Follow [the domain](lib/helpdesk/support.ex) from `open_ticket` to
`ticket_card`, then inspect [the schema](lib/helpdesk/support/ticket.ex).
Opening, looking up and escalating a ticket all use `load: @card`. Opening a ticket validates the
subject and gives the caller the same assignee label and overdue flag as a
later lookup. The create sends one event. The `mine?` predicate governs a representative’s close permission
and the `:raise_priority` ability that bump and escalate share. A teammate can read a ticket without owning it.

Run the examples and print the declarations together.

```bash
mix test test/helpdesk/adoption_test.exs
mix roost.rules Helpdesk.Support Helpdesk.Support.Ticket
mix roost.rules --check
```

## Where each part of the tutorial lives

| Tutorial | Code | Tests |
|---|---|---|
| Opening example | [ticket.ex](lib/helpdesk/support/ticket.ex), [support.ex](lib/helpdesk/support.ex) | [tutorial_test.exs](test/helpdesk/tutorial_test.exs) |
| Four words: schema, rule, domain, scope | [scope.ex](lib/helpdesk/scope.ex), [support.ex](lib/helpdesk/support.ex) | [rules_test.exs](test/helpdesk/rules_test.exs) |
| 1 Named expressions: `predicate`, `derive`, counts and sums | [ticket.ex](lib/helpdesk/support/ticket.ex), [representative.ex](lib/helpdesk/support/representative.ex) | [schemas_test.exs](test/helpdesk/schemas_test.exs) |
| 2 Rules: `permit`, `forbid`, `hide`, the tenant, missing values | [ticket.ex](lib/helpdesk/support/ticket.ex) | [rules_test.exs](test/helpdesk/rules_test.exs) |
| 3 Reading: options, pages, reusable queries, Ecto around a scoped query, derived fields with an argument or in Elixir | [support.ex](lib/helpdesk/support.ex), [queries.ex](lib/helpdesk/support/queries.ex), [reports.ex](lib/helpdesk/reports.ex), [sla.ex](lib/helpdesk/support/sla.ex) | [reading_test.exs](test/helpdesk/reading_test.exs), [adoption_test.exs](test/helpdesk/adoption_test.exs) |
| 4 Writing: create, update, transition, delete, targets, errors | [support.ex](lib/helpdesk/support.ex), [priority.ex](lib/helpdesk/support/priority.ex) | [writing_test.exs](test/helpdesk/writing_test.exs), [reusable_test.exs](test/helpdesk/reusable_test.exs) |
| 5 Custom operations: escalate and run a report | [support.ex](lib/helpdesk/support.ex) | [reusable_test.exs](test/helpdesk/reusable_test.exs), [adoption_test.exs](test/helpdesk/adoption_test.exs) |
| 5 A longer one, with a limit, a job and a trusted read: `assign_ticket` | [support.ex](lib/helpdesk/support.ex), [notify_assignee.ex](lib/helpdesk/workers/notify_assignee.ex) | [multi_table_test.exs](test/helpdesk/multi_table_test.exs), [race_test.exs](test/helpdesk/race_test.exs) |
| 5 Events after the commit, including an Ecto.Multi | [broadcasts.ex](lib/helpdesk/broadcasts.ex), [repo.ex](lib/helpdesk/repo.ex) | [events_api_test.exs](test/helpdesk/events_api_test.exs) |
| 6 Asking why: `can`, `can?`, `Roost.explain/5`, `mix roost.rules`, strict mode | [support.ex](lib/helpdesk/support.ex), [repo.ex](lib/helpdesk/repo.ex) | [permissions_forms_test.exs](test/helpdesk/permissions_forms_test.exs), [explain_test.exs](test/helpdesk/explain_test.exs), [rules_test.exs](test/helpdesk/rules_test.exs) |
| 7 Forms, the JSON:API, agent tools, migrations | [api.ex](lib/helpdesk_web/api.ex), [tools.ex](lib/helpdesk_web/tools.ex) | [permissions_forms_test.exs](test/helpdesk/permissions_forms_test.exs), [events_api_test.exs](test/helpdesk/events_api_test.exs), [tutorial_test.exs](test/helpdesk/tutorial_test.exs) |
| 9 Reference: cases worth knowing | | [rules_test.exs](test/helpdesk/rules_test.exs) |
| [Moving from Ash](../../docs/comparison.html#from-ash): the call sites afterwards | | [migration_test.exs](test/helpdesk/migration_test.exs) |

## Where it differs from the tutorial's excerpts

- A few forms the help desk does not need are only in the tutorial, which says so where it shows them.
- [The comparison with Ash and Ecto](../../docs/comparison.html) shows `close_ticket` as a plain `update` and as a `transition`. A domain
  declares a name once, so this one uses the transition.
- Forms are tested with `Phoenix.HTML.FormData.to_form/2` (phoenix_html and phoenix_ecto), which
  is what `Phoenix.Component.to_form/1` calls, to avoid depending on LiveView.
- The API also serves `open_ticket` and `get_ticket`, to show a create and a masked read.
- The domain imports only `from/2` from `Ecto.Query`: its `update/3` would clash with the
  domain's `update`.
