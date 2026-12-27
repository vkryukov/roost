# Open work

What is open in Roost. This page is the one place for it: keep it true, and delete an item in the change
that settles it. Reasons for settled choices are in [DECISIONS.md](DECISIONS.md).

**Where things stand.** The rule language, declared operations, the manifest, the JSON:API and MCP packages
and generated migrations work on SQLite and PostgreSQL. The language is checked against an independent model
([how](../ARCHITECTURE.md#checking-and-folding)). None of the items below is approved by being listed. A new
form in the language needs an application example and has to pass goals 6 and 7 in
[DECISIONS.md](DECISIONS.md#goals).

## Known limits

- MySQL is untested. It has no `RETURNING` and would need a second read.
- The model does not cover custom operation bodies, transactions opened outside the domain, JSON:API,
  text collation, out-of-range stored values, intermediate arithmetic overflow or float rounding across databases.
  It does exercise out-of-range integer arguments and text arguments containing NUL in expressions.
- Calls at the same time are compared with the model on PostgreSQL only, and only calls that each write one named
  item. Under `READ COMMITTED` a write over a filter can miss a row that comes to match while it runs, a condition on a
  related row sees it as it was when the statement began, and the reason of a refusal can be of a later moment.
- Strict mode sees queries, not struct or changeset writes. How much it and `mix roost.rules --check`
  catch in practice has not been measured.
- A comparison on a `citext` column can become case-sensitive, because Ecto calls the column a
  `:string`. Use Ecto around the scoped query.
- A caller gate cannot compare times: that comparison needs SQL and a gate runs before it.
- A read under an ability cannot filter by a related row its caller may not read, and a nested load cannot
  name an ability.
- Ecto reports no `source` in telemetry for a query around `Roost.query/3`, because it is a subquery.
- An upsert on PostgreSQL fails when the proposed row breaks a check constraint, though the row that is there
  would not. Use two operations instead.
- Each step of a larger change announces itself, so a handler has to know which operations are steps.
- [Aggregate plans](aggregate-performance.md) were measured on two synthetic data sets. General query
  overhead, production latency and a comparison with Ash are unmeasured.
- The Ash code in [the comparison](comparison.html) parses but was never compiled against Ash.

## Ideas, not designed

**Language**

- Ordered `first` and `list` aggregates, aggregates through two relationships, whole-query aggregates.
- Many-to-many and `through` relationships in expressions, and arguments for derived fields computed
  in Elixir.

**Writes**

- Nested writes. They need a contract for the child's tenant, permissions and ids and for `on_replace`.
  Until then association changes are refused (D42).
- A declared bundle of operations in one transaction. `transact/1` and `defoperation` compose them today, so
  ask first what a bundle adds, and whether it is authorized as a unit or per operation.
- Narrow guarded helpers for writes composed in Ecto, only where two places enforce one rule.
- `conflict:` for many rows at once. An import also wants to know which row was refused (D35).

**Tools and surfaces**

- GraphQL and other surfaces as packages that read the manifest.
- Relationships and `include` in the JSON:API package, with each related row read under its own rules.
- `assert_can` and `refute_can` for an application's tests.
- `on_delete:`, defaults and check constraints in generated migrations.
- A read-only planner for moving an application to Roost.

**Storage**

- A PostgreSQL schema per tenant, through Ecto's query prefix.
- Exporting rules as PostgreSQL row-level security, as a second lock.
- An evaluator for rows already in memory, as an optimization only.
- An internal dialect, only for a measured difference between databases.

## Checks and trials worth running

- Load existing predicates and `can` answers with a record before repeating identity logic in Elixir.
- Model cases shaped like applications: masks across devices, visibility by invite, writes that leave
  view, nested events and hidden values in aggregates.
- Test preloads and pages that change underneath.
- Try a feed with shared visibility or a connected graph of rows. The trial of a job lease with takeover is
  in D71.

## Measure before optimizing

| Candidate | What to measure |
|---|---|
| SQL shape | Joins left after folding, repeated null tests, repeated time expressions, a second clock read, whole-second handling on SQLite |
| Work per call | Repeated compilation in `explain`, checking each id in a reload, compiling a regex per validation |
| Aggregates | Skewed parents and missing indexes |
| Reports | Historical periods, exclusions, masks and end-to-end cost before replacing existing SQL |
