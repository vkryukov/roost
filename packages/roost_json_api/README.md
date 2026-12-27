# Roost JSON:API

A [JSON:API](https://jsonapi.org) surface over a [Roost](https://hexdocs.pm/roost/0.4.1/) domain, as a Plug, with an
OpenAPI 3.1 document. It lives outside the domain: changing what an API serves does not touch a schema.

```elixir
defmodule HelpdeskWeb.Api do
  use Roost.JsonApi, domain: Helpdesk.Support, scope: fn conn -> conn.assigns.current_scope end

  index :list_tickets,
    fields: [:id, :subject, :status],
    filter: [:status],
    sort: [:subject],
    max_page_size: 100

  index :search_tickets, route: "/search", fields: [:id, :subject, :status], filter: [:status]
  post :open_ticket, fields: [:id, :subject, :status, :assignee_label]
  patch :close_ticket, route: "/:id/close", fields: [:id, :status, :closed_at]

  route :get, "/reports/teams", :team_report
end
```

In `GET /tickets/search?filter[text]=printer&filter[status]=open`, `text` is a search argument
and `status` filters the resulting rows. Both `index` and `get` use the read's own `args:`
for named filters and their OpenAPI schemas. Use `filter[ids][]=1` for array inputs. An argument
may also come from a named path segment. A field filter and an argument need distinct names.

Outputs, filters and sorts are allowlists: nothing is served by default. The rules, the masks and the
tenant are the domain's, applied to the scope that `scope:` builds from the conn. Routes and options are in
the documentation of `Roost.JsonApi`; [the Helpdesk example](https://hex.pm/packages/roost/0.4.1/files/examples/helpdesk/lib/helpdesk_web/api.ex) defines and tests one.

`index`, `get`, `post`, `patch` and `delete` serve rows as JSON:API has them. `route` serves a custom
operation with a declared JSON-compatible result. Return typed maps for a report like `team_report`.
Send arguments under `data` in a request body or as query parameters on a GET. Its request and success bodies
use `application/json`. Resource documents and errors use `application/vnd.api+json`.
The words, routes, filters and pages are those
of AshJsonApi, so a client of an Ash application has little to change. `base "/billing", domain: Shop.Billing do ... end`
adds the operations of another domain. There are no relationships yet, and
`include` is refused.

A resource needs one primary key for its JSON:API ID, including on reads by another field.
A cursor carries that ID and the sort values. Include every sort field, even those
named in the read's `order_by:`, in the index's `fields:`.

To include a derived field like `assignee_label` in a write response, include it in the
operation’s `load:`. The route checks this at compile time, including for a `defoperation`.
Roost loads the field under the caller’s scope before commit. The adapter uses that result
without another read. A custom body must return only data the caller may see. With
`transaction: false`, a failed load cannot undo work the body already committed.

A create with `returns: :outcome` puts `"written"` or `"kept"` in the document's
`meta.outcome`. It answers 201 when the write proves insertion, 200 when it kept
the row. With a conditional `replace:`, either result gets 200 because a write
can be an insert or a replacement. A create with `conflict:` and no tag always
gets 200 on success. A hidden row has `data.meta.visible` set to false in place
of attributes. Offer the tag only when the caller may learn of an existing row.

The package reads `Roost.Manifest.operation!/2`, calls the domain's public functions, and takes JSON schemas, values
and error texts from `Roost.Json`. Another surface can be built from the same three.

## Installation

Add these dependencies to `mix.exs` and run `mix deps.get`. The [Roost tutorial](https://hexdocs.pm/roost/0.4.1/guides/tutorial.html#surfaces) walks through the Helpdesk example.

```elixir
{:roost, "~> 0.4.0"},
{:roost_json_api, "~> 0.1.0"}
```

## Tests

They use the schemas, domains and repos in Roost's own `test/support`.

```bash
mix test
ROOST_PG=1 mix test   # on PostgreSQL too
uv run scripts/validate.py
```

The optional last command uses OpenAPI 3.1 and JSON Schema 2020-12 validators
on the test APIs, their inputs and real SQLite responses. It includes a masked
string, empty aggregates and a write whose result the caller cannot see.
Response attributes can be null. An input marked required is still required.
The validators run outside the application.
