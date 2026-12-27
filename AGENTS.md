# Working on Roost

Roost is a smaller Ash on Ecto: declare a domain once and derive the rest. Judge a feature by what an
application stops writing after declaring its domain (D48). Access rules are one derived thing among
several, so do not lead with them.

Roost is pre-release and nobody depends on it.

- Breaking changes are free. When a better form exists, replace the old one in the same change:
  no deprecation, no "removed, use X" errors, no upgrade notes. Never argue for or against a
  change by what it breaks.
- Do not bump the version, tag or publish unless asked.
- Do not add to `CHANGELOG.md`. Record a design choice, and what was given up, in
  `docs/DECISIONS.md`.
- Update what describes a form when the form changes: moduledocs, `docs/expressions.md`, `usage-rules.md` (its examples
  are compiled by the tests, and it stays under 300 lines), `README.md`, `ARCHITECTURE.md`,
  `docs/tutorial.html`, `docs/comparison.html` and `examples/helpdesk`.
- `docs/open-work.md` is the one place for what is open. Keep it true: delete an item in the change that
  settles it. Keep issue numbers, review rounds and agents' names out of the README, the tutorial and
  moduledocs.

## The rule language

`test/support/model.ex` defines what an expression means, as an evaluator over rows in memory. The
compiler is right when it agrees with it, on both databases. `test/property_test.exs` compares the two
on random rules, rows and scopes that `test/support/model_world.ex` generates.
`test/support/model_call.ex` defines what one call of a declared write does, returns and announces, for
the operations in `test/support/model_ops.ex`, and `test/support/model_script.ex` what several calls and
`transact/1` do. Every option is in the table in `lib/roost/options.ex`, which decides what may be
declared; a new one needs a row there and an operation in `model_ops.ex` with it.

- Ask first before adding a new form.
  Give an application example and apply goals 6 and 7 in `docs/DECISIONS.md`.
- To change what a form means, change the model first, then the compiler, then `docs/DECISIONS.md`.
  Never change the model only to make a test pass: one of the two is wrong, so say which and why.
- A new column type or form also goes into the generator. What it does not generate is not tested.
- Where two values meet (a comparison, branches, arithmetic), their types are decided in `unify/3` and
  nowhere else. Fix a whole class in the one place that decides it, not the case that was reported.
- Look at your fix again, not only at the defect. Fixes have had defects of their own.

A failure prints the rule, the rows and both answers. Search longer (this takes two or three minutes), or
repeat one run by its seed, with:

```bash
ROOST_PROPERTY_RUNS=1000 ROOST_PG=1 mix test test/property_test.exs --seed 1
```

After changing the generator or the properties, check that they still notice what they should. This
breaks copies of the library on purpose and takes two or three minutes:

```bash
ROOST_PG=1 elixir test/breaks.exs
```

## Checks

There is no CI, so run these before a pull request:

```bash
mix format --check-formatted
mix compile --warnings-as-errors
ROOST_PG=1 mix test
(cd packages/roost_json_api && mix format --check-formatted && mix compile --warnings-as-errors && ROOST_PG=1 mix test)
(cd packages/roost_mcp && mix format --check-formatted && mix compile --warnings-as-errors && mix test)
(cd examples/helpdesk && mix test && ROOST_PG=1 mix test)
```

For wire schema changes, `cd packages/roost_json_api && uv run scripts/validate.py` checks
OpenAPI documents, input schemas and real responses.

JSON:API and MCP are packages in `packages/`, and their tests use `test/support` from here. A change to the
manifest, `Roost.Json`, `Roost.Surface` or `test/support` needs their tests too.

`mix test` alone covers SQLite. `ROOST_PG=1` adds a local PostgreSQL (`ROOST_PG_SOCKET_DIR`,
default `/tmp`). It creates a database `roost_test_<pid>` and drops it at the end; an interrupted run
leaves it behind.
