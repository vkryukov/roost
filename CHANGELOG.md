# Changelog

Roost is pre-release: the API changes between versions without notice. Each entry sums up a release on
Hex, and `docs/DECISIONS.md` has the reasons.

## 0.4.1 - 2026-12-27

Documentation only: the library is the same as 0.4.0. The source is now public at
[vkryukov/roost](https://github.com/vkryukov/roost). The decisions and the open work are easier to read on
their own, and this changelog covers 0.4.0.

## 0.4.0 - 2026-12-27

The first release meant to be tried. The API has changed throughout since 0.1.0, so start from the README
and the tutorial. JSON:API is now a package of its own, and tools for agents are a second one.

- Operations: `defoperation` is the only custom operation, in place of `action` and `run:`. A read takes
  `args:`, a create takes `set:`, `conflict:` and `replace:`, and writes take `load:`. Several writes can
  share one `ability:`, and `description:` says what an operation is for.
- Results: a write takes one row unless `target:` says otherwise. A row the caller can no longer read comes
  back as `Roost.NotVisible`, and `returns: :outcome` tells a written row from a kept one.
- Reads: `only:` answers with a count, a yes or no, chosen fields or an Ecto query. `lock:` locks the rows on
  PostgreSQL, and a load can be a nested query.
- Expressions: written bare in declarations, and checked for types before any SQL runs. New are `predicate`,
  `sum`, `min`, `max`, `avg`, `count_distinct`, `contains`, `lower` and `parent(...)`.
- Rules: roles are gone, and a `permit` takes the condition itself. `fact` declares something about the caller
  that is found out when a rule first reads it.
- Transactions: `use Roost.Transaction` in the Repo gives Ecto and the domain one commit, with
  `Repo.after_commit/1`.
- Tools: `mix roost.gen.migration` writes what the schemas say and the database lacks, `unique` and `index`
  included. `mix roost.rules --check` finds misspelled rule names, `Roost.explain/5` says why an operation is
  allowed or not, and strict mode is one line in the Repo.
- Packages: `roost_json_api` 0.1.0 serves JSON:API with an OpenAPI document. `roost_mcp` 0.1.0 offers
  operations as tools, in the application or over MCP.
- `usage-rules.md` is a short guide for coding agents, and the Helpdesk example runs on SQLite or PostgreSQL.

## 0.1.0

Published to reserve the name on Hex: everything the launch tutorial describes, except MySQL.

- Schemas: `use Roost.Schema` on an ordinary Ecto schema, with key, foreign key, timestamp and
  tenant defaults (`config :roost, id: :uuid_v7`), constraint options on `field`, and `derive`
  for derived fields computed by the database (with optional arguments) or in Elixir.
- Rules: order-independent `permit` and `forbid`, named roles (`Roost.Roles`), `hide`, and
  `mix roost.rules` to print them. Declared scopes (`Roost.Scope`) with required facts.
- Expressions: one two-valued language for filters, sorts, derived fields, `set:`, `ensure:` and
  rules, compiled to Ecto queries.
- Reads: scoped and sealed queries (`Roost.query/3`), related data under its own rules, `can`
  as data, the `Roost.Query` pipeline and keyset pages.
- Writes: one guarded statement per write for one id, a list or a filter; creates checked against
  the new row; transitions, soft and hard deletes, run functions and actions.
- Domains (`Roost.Domain`): named operations, built changesets, `transact/1`, and one event per
  write delivered after commit.
- Surfaces: `Roost.manifest/1`, a JSON:API surface (`Roost.JsonApi`) with an OpenAPI document,
  and an opt-in strict mode (`Roost.Strict`).

Tested on SQLite and PostgreSQL. Requires Elixir 1.18 or later.
