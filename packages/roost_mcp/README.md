# Roost MCP

Offer operations of a [Roost](https://hexdocs.pm/roost/0.4.1/) domain to a local assistant or serve
them over the [Model Context Protocol](https://modelcontextprotocol.io). You choose which operations
and fields. Their names, descriptions, input and output schemas and hints come from the domain.

## In your application

```elixir
defmodule Helpdesk.Finder do
  use Roost.Mcp, domain: Helpdesk.Support
  tool :search_tickets, fields: [:id, :subject, :status], max_page_size: 5
end

Helpdesk.Finder.tools(scope)
Helpdesk.Finder.call_tool("search_tickets", %{"text" => "printer"}, scope)
```

The host supplies the scope on both calls. Pass the model's tool name and decoded arguments
directly, with string keys. A name outside this list answers `:unknown`. No Plug or server is
needed. [Helpdesk](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/lib/helpdesk/finder.ex)
also shows how to translate the schemas into function descriptions for a model client.

## Over HTTP

Include Plug in the application and provide a `scope:` function of the connection.

```elixir
defmodule HelpdeskWeb.Tools do
  use Roost.Mcp, domain: Helpdesk.Support, scope: fn conn -> conn.assigns.current_scope end, name: "Helpdesk"

  tool :list_tickets, fields: [:id, :subject, :status, :overdue?], filter: [:status], sort: [:subject]
  tool :search_tickets, fields: [:id, :subject, :status]
  tool :close_ticket, fields: [:id, :status, :closed_at], idempotent: true
  tool :escalate_ticket, fields: [:id, :priority, :assignee_label], open_world: false
end
```

Mount it behind whatever authenticates the caller:

```elixir
forward "/mcp", HelpdeskWeb.Tools
```

Each call runs with the caller's own scope, so an agent can read and change what its person can, and hidden fields stay
hidden. Nothing is a tool until it is listed. `HelpdeskWeb.Tools.tools(scope)` and `call_tool(name, arguments, scope)`
do the same without HTTP. Options and answers are in the documentation of `Roost.Mcp`.

A read with `args:` gives the tool its input schema. For example,
`HelpdeskWeb.Tools.call_tool("search_tickets", %{"text" => "printer"}, scope)` calls the same
search as a form in Helpdesk. Arguments, field filters, the lookup key and paging options must
have distinct names. A list tool includes its primary key and every possible sort field
in `fields:` because their values appear in the cursor.

The `escalate_ticket` tool can offer `assignee_label` because its `defoperation` includes
that derived field in `load:`. Roost checks this at compile time for writes and loads the
field under the caller’s scope before commit. The tool uses that result without another
read. A custom body must return only data the caller may see. With `transaction: false`,
a failed load cannot undo work the body already committed.

A create with `returns: :outcome` answers with `"outcome"` (`"written"` or `"kept"`) and
the usual row under `"result"`. Both an insert and a conditional replacement write
a row. Use the tag only when the agent may learn of an existing row, even if the
caller cannot read it.

Choose `fields:` for one row or a flat list of rows. The output schema describes
the row and the acknowledgement separately. An unreadable write can still
return `{"id": 4, "visible": false}`. A declared hard delete such as
`tool :purge_ticket` takes no fields. It returns `{"id": 4, "deleted": true}`.
If a row has a boolean `visible` field, choose more than just `[:id, :visible]`
for a write. Otherwise the caller could mistake a real row for the acknowledgement.
The same applies to `deleted` on a custom delete that returns its target.
Use an explicit map result in a custom operation for nested data.

Only mark a write `idempotent: true` when repeating it has no additional effect.
Here closing requires an open ticket. A retry cannot close it a second time. An upsert
that adds to a counter would charge twice. All writes default to `false` for this hint.

It serves tools only: no resources, prompts, sessions or streams. It answers protocol revisions 2025-03-26 to
2025-11-25 and 2026-07-28. It does not authenticate, so an OAuth server for remote clients is yours to provide.

## Installation

Add these dependencies to `mix.exs` and run `mix deps.get`. The [Roost tutorial](https://hexdocs.pm/roost/0.4.1/guides/tutorial.html#surfaces) walks through the Helpdesk example.

```elixir
{:roost, "~> 0.4.0"},
{:roost_mcp, "~> 0.1.0"}
```

## Tests

They use the schemas, domains and repos in Roost's own `test/support`.

```bash
mix test
```
