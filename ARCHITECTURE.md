# Architecture

How Roost works underneath. The tutorial ([docs/tutorial.html](https://github.com/vkryukov/roost/blob/main/docs/tutorial.html)) shows what
you write; this file explains what happens to it. Function names in `code` refer to
[lib/](https://github.com/vkryukov/roost/tree/main/lib).

## Layers

```
Your application      LiveViews, controllers, Oban workers, API surfaces
Roost                expressions · rules · operations · manifest
Ecto (unchanged)      Schema · Query · Changeset · Repo · Migration · Sandbox
Database              PostgreSQL, SQLite; other ecto_sql adapters in principle
```

Roost has no data-layer abstraction, type system, SQL generator, row loader or form adapter,
because Ecto is all of those. It has no policy solver, because rules are order-independent and
fold to a plain filter. It has no in-memory expression engine, because the database is the only
thing that evaluates a row.

## Pieces

| Piece | Job |
|---|---|
| `Roost.Expr` (`lib/roost/expr.ex`) | `expr/1` turns Elixir syntax into inert data (tuples). `^x` splices a value or another expression. Also `cond`, `contains`, `lower`, `arg.x`, `name(arg: v)` and printing back to source. Every declared position (rules, `derive`, `allow:`, and a domain's `where:`, `ensure:`, `order_by:`, `set:` values and `to:`) takes the same syntax without `expr(...)`, through [Roost.Expr.declared/2](https://github.com/vkryukov/roost/blob/main/lib/roost/expr.ex); an explicit `expr(...)`, a module attribute, a remote call or a bound variable stays Elixir. |
| `Roost.Schema` (`lib/roost/schema.ex`) | Wraps `use Ecto.Schema`. Key, foreign key, timestamp and tenant defaults; constraint options on `field`; `derive` (expressions, `args:`, or `from:`/`with:` in Elixir); `permit`, `forbid`, `hide`. Exposes `__roost__/1`; checks expressions in `@after_verify` (`lib/roost/verify.ex`). |
| [Roost.Check](https://github.com/vkryukov/roost/blob/main/lib/roost/check.ex) | Resolve names, types, scope facts and aggregate dependencies at verification and use. |
| `Roost.Compiler` (`lib/roost/compiler.ex`) | Checked expression to Ecto `dynamic`, adding joins to the query as needed. |
| `Roost` (`lib/roost.ex`) | `query/3`, `all/4`, `get_by/6`, `page/4`, `load/5`, `can?/6`, `update/6`, `delete/6`, `insert/6`, `update/2` and `delete/2` on a `Roost.Target`, `explain/5`, `manifest/1`. |
| `Roost.Scope` | Plain maps, or a declared struct naming the actor, the tenant and the required facts. A `fact` is a function of the scope that is called when a rule first reads it, and once in a call (`once/1`). |
| `Roost.Changeset`, `Roost.Args` | Changesets built from `accept:` and field constraints; operation and derive arguments. |
| `Roost.Domain` | `read`, `create`, `update`, `delete`, `transition`; the functions they define; `changeset/3`, `load/3`, `can?/3`, `transact/1`. A `where:` list becomes one `and` chain when declared; `where:`, `ensure:`, `set:` values and `order_by:` are checked against the schema in `@after_verify`, as a schema's rules are. |
| `Roost.Options` (`lib/roost/options.ex`) | The one table of options: which each declaration and each kernel call takes, what each looks like, and what needs or excludes what. The documentation of `Roost.Domain` prints it. |
| `Roost.Operation` | `defoperation` is the only custom operation. It expands to a checked operation with a private body, or with `on: Schema` to a custom write whose body gets a `Roost.Target`. Validates scope facts and result shapes. |
| `Roost.Transaction`, `Roost.Event` | Queue events for declared writes that match rows and for successful custom operations until the outermost observed commit. |
| `Roost.Query` | Binding-free pipeline macros with Ecto's verb names. |
| `Roost.Rules` | The rules of a schema printed ability by ability (`mix roost.rules`), and `Roost.Rules.check/2` (`mix roost.rules --check`), which reports rule abilities no operation has and writes no permit names. |
| `Roost.Manifest` | `Roost.manifest/1`, plain data assembled from reflection. |
| `Roost.Explanation` | `Roost.explain/5`: one operation on one row as data. Each permit and forbid for the ability, the declared `where:` and the read's lookup field become one boolean column of one trusted statement over the row with that key in the tenant; a read's `where:` and lookup field compile in scoped mode, as the read compiles them. Only the gate is decided in Elixir. Not an operation: no domain function, no manifest entry. |
| `Roost.Json` | What any JSON surface needs: the JSON Schema of an operation's input and result, values as JSON, errors as text. |
| `Roost.Surface` | What the surfaces check alike when they compile: which fields one may show, filter by and sort by. All cursor fields must be public on that list. |
| `Roost.Migration` | `mix roost.gen.migration`: what the schemas declare, compared with the database's own catalog and written as an Ecto migration. |
| `Roost.Mcp` | The package `packages/roost_mcp` derives tool schemas and hints from the manifest. Local callers use `tools(scope)` and `call_tool/3` directly. `Roost.Mcp.Protocol` answers messages. A `scope:` callback enables the optional Plug endpoint. |
| `Roost.JsonApi` | A package of its own, `packages/roost_json_api`: a surface over the manifest, with the route words of AshJsonApi, allowlisted outputs, filters, sorts and keyset pages, as a Plug, and an OpenAPI document. |
| `Roost.Strict` | `use Roost.Strict, enabled: ...` in a Repo: a `prepare_query` guard against schemas with a tenant, a rule or a mask queried outside Roost without `trusted: true`. |

## The expression compiler

A predicate compiles to `true | false | dynamic`. A value compiles to `{:const, term}`, known
before the query runs, or `{:dyn, dynamic, ecto_type}`.

### Two-valued logic

SQL comparisons with `NULL` yield `UNKNOWN`, and `NOT UNKNOWN` is still `UNKNOWN`. That is how a
`forbid` gets skipped by missing data. Roost removes the third value:

- A comparison needs evidence: it is true only when both sides are present and related. This
  includes `!=`, which means "present and different", and `contains(a, b)`.
- `not` is exact: `not (a == b)` is true whenever `a == b` is false, so also when a side is missing.
- A boolean field used as a test treats `nil` as false.

The checker pushes negation down through checked conditions before emitting SQL.
It swaps `and` and `or` and rewrites `not (a < b)` as
`a >= b or is_nil(a) or is_nil(b)`, skipping null checks on constants.
A negated related predicate holds when the related row is absent.
Only `is_nil`, `exists` and membership need direct negation. The SQL emitter handles
one positive condition at a time. A condition used as a value (a derived field or
`can`) is wrapped in `COALESCE(..., FALSE)`.

De Morgan's laws therefore hold, and any rule can be negated. A bare comparison matches the rows
it matches in SQL; the departure is `not`: `not (priority == :high)` matches rows with no priority
and `priority != :high` does not. Likewise `forbid score < 0` does not fire for a row with no score,
and `forbid not (score >= 0)` does.

Comparing with a `nil` written in the expression, or an `in` list that holds one, can only be a
mistake, so `Roost.Expr` raises: at compile time for a literal, when the expression is built for a
spliced `^value`. A `nil` from a column or from an actor, scope or argument fact is missing data, and
makes the comparison false. `is_nil/1` is the test for a missing value.

The right side of `in` is known before the query runs: a list, or an actor, scope or argument fact
that holds one. `Roost.Expr` refuses anything else, and the compiler raises for a fact that holds
something other than a list. A `nil` fact is a missing side, and a `nil` in a fact's list is dropped,
so it matches nothing and `not in` stays exact. An empty list is decided without SQL. A column of the
row takes one list parameter when unmasked and all members match its type. Other comparisons
use a balanced tree of equalities. When the left side is a
constant too, each member is compared as `==` compares two constants: folded or sent to the database
by the same test, and raising for the same kinds (an atom beside a string).

### Checking and folding

[Roost.Expr.references/1](https://github.com/vkryukov/roost/blob/main/lib/roost/expr.ex)
collects the names a declaration mentions before it has a
caller. A relationship adds a step to a field's path and `parent` removes one.
This is enough to check which inputs a write needs and to find rules that might
ask for a scope fact, including through an aggregate's value or a predicate.

The checker's `run/5` walks a declaration at `@after_verify` and a caller expression at its use.
The same walk binds facts for a call. A skipped branch needs no caller values, but every branch
contributes names, static types and dependencies. A row-dependent choice needs both arms.
Each checked node records its type and whether it needs a join or depends on the input order
of a sum or average. A direct key reference also requires exact comparisons.

`unify/3` is the pair table for comparisons, arithmetic, branches and assignment (D30, D38).
Fold known numbers and booleans with the chosen types. Keep temporal comparisons as typed SQL
parameters. A known fractional instant beside a seconds column keeps the column bare for an
index, e.g. `at < 10:00:00.5` becomes `at <= 10:00:00`. Two row precisions cannot mix.

Cast both operands of `/` to float before division and emit `a / NULLIF(b, 0)`. The result
can be missing. A destination never changes the numerical operation. Explicit `set:` values
are checked separately from Ecto changeset data, then writability and duplicates are checked
across the combined assignment list.

The meaning of every form is written down once more, as an evaluator over rows in memory, in
`test/support/model.ex`. `test/property_test.exs` compares the two on random rules, rows and scopes,
and `test/breaks.exs` checks that it would notice a mistake.

When the left side of `and` or `or` settles the result, the emitter skips the other side.
This is why an admin's query can omit the policy clause and its joins.

A rule that reads an actor or scope fact that is not present raises (`Roost.Scope.fetch!/2`). A present `nil`
is "no evidence". A fact a `Roost.Scope` struct declares required must also be non-nil.

This folding is all that replaces Ash's SAT solver.

### Relationships and aggregates

- **To-one paths** (`representative.team`) become a left join with a named binding
  (`to_one/3`). Names are derived from the path, so a path used twice joins once. A path through
  `has_many` would repeat rows, so it is refused, as are a relationship with its own `where:` and
  one that goes through another table ([Roost.Schema.relationship/3](https://github.com/vkryukov/roost/blob/main/lib/roost/schema.ex)).
- **A derived field of a related row** (`ticket.mine?`) also tests that the row exists, by its
  primary key: with no related row a predicate does not hold and a value is `nil` (D26).
- **Aggregates** (`count(tickets, status == :open)`, `sum(tickets.sla_hours, status == :open)`,
  and `min`, `max`, `avg` of a related column) use one of two SQL shapes (D41).
  For a top-level primary-key equality with the key on the left and a literal on the right,
  or a single ability check, the compiler correlates each aggregate to its parent.
  For short reads (offset plus limit up to 101) without any join after filtering and ordering,
  it does that for the projection. Otherwise a left join groups the child rows by parent.
  Within one relationship and mode, identical grouped queries share a projection.
  The compiler compares the complete Ecto query excluding the select, including parameters.
  It adds only missing columns to the existing join, preserving its binding.
  SQL `NULL` values are skipped. With nothing
  to aggregate, because there is no related row or only `NULL` values, `count`, `count_distinct` and `sum` are `0` and
  the others `nil` (D17).
  `avg` is cast to a float on both databases. For `count_distinct` the D17 flag
  sees every qualifying row before deduplication. A SQL derive can be an input when
  every dependency is local, argument-free and has no mask. The checker rejects paths,
  nested aggregates and `exists` even in folded branches. The compiler emits the checked
  body in the child binding. Grouped projections index both persisted and virtual fields.
  Types follow ([Roost.Expr.aggregate_type/2](https://github.com/vkryukov/roost/blob/main/lib/roost/expr.ex)).
  A float or decimal sum or average marks every containing expression as order-sensitive.
  Reads can display these values. The checker rejects them in a rule, write or page decision,
  including a boolean derived from such a value. JSON:API checks this flag in the manifest.
  The [benchmark](docs/aggregate-performance.md) compares correlated
  lookups, a shared grouped scan and PostgreSQL lateral joins. Indexed lookups helped
  short parent-ordered pages. Sharing a scan helped broad multi-aggregate reports.
- **`exists(rel, cond)`** becomes a correlated `EXISTS`.
- **`parent(e)`** in the condition of either is the row the related ones belong to. The checker walks `e` over that row and
  marks each leaf that reads it with the number of steps out (`{:up, n, leaf}`), so types, folding and negation work as
  anywhere. The compiler reads the leaf's columns through `parent_as` and joins what its paths need into the
  subquery at hand. An aggregate whose condition looks out has an answer for each parent, so it is always correlated.
- **A derived field** referenced in an expression is inlined: its definition is compiled in the
  place it is used, in the mode of the caller.

`first` and `list` are not implemented. Dates use Ecto's `datetime_add`. `if` and string concatenation go
through `fragment` (`CASE`, `||`), and so does `lower`. `contains(a, b)` is `replace(a, b, '') <> a`, with the empty text
as a case of its own, because the two databases share no exact search (D66). `now()` and `ago/2` share one clock per call. A scope struct
using either must declare `:now`. A nil clock defaults to the first UTC second asked for in `Scope.once/1`.

## Two modes

| Where a table is referenced | Mode | Meaning |
|---|---|---|
| Inside a rule: `permit`, `forbid`, `hide`, the tenant | trusted | Reads the table directly, within the tenant. Skips read rules and masks. A rule never invokes another rule, so rules cannot recurse. |
| A caller's filter, sort, load or derived field | scoped | Each related table is joined as a subquery of its own `:read`-restricted query. A row the actor may not read is indistinguishable from no row. Hidden fields read as `nil`. |

The two modes use different binding names (trusted names end in `!`), so a rule's direct join is
never reused by a caller's filter.

**The tenant applies in both modes.** `tenant_rule/1` is added to every `source/3` and to the
`ON` clause of every trusted join. Without that, a foreign key pointing into another tenant
would let a rule borrow that tenant's facts.

A **hidden field** in scoped mode compiles to the column, to `nil`, or to
`CASE WHEN visible THEN col END`, depending on how far its visibility rule folds (`column/3`).
The same compilation is used in select, filter and sort, so a hidden field cannot be probed.
A filter on one is not an error; it sees `nil`.

For whole rows, `masks/1` only replaces columns Ecto would load. An expression
can still refer to a column with `load_in_query: false`. An internal join
therefore makes that column available to SQL, where it receives the same mask.
In `Roost.Schema`, `query_field!/3` rejects an omitted column when a cursor,
preload, calculation or published response needs its value on the struct.

An **aggregate over a hidden field** cannot use the masked column: per row it would add up the
values the caller may see and return a partial total. The aggregate instead computes one
flag from the same visibility rule (`max(CASE WHEN visible THEN 0 ELSE 1 END)`), and the
aggregate is `nil` when any contributing row is masked. A field with no `hide` adds nothing, and
in trusted mode, inside a rule, the aggregate reads every row of the tenant unmasked.

## Reads

A read may declare typed `args:` for its own `where:`. The read casts them once and pairs
the declaration with its values for that filter alone. The checker binds them in scoped mode,
including on a page. Caller filters and loads get their own contexts. A surface calls the
generated function via `Roost.Surface.read/5`, which keeps input separate from read options.

`restrict/6` is the core: it adds the tenant test and the policy for an ability to a query.
`policy/2` builds `any permit AND NOT any forbid` as one expression and hands it to `pred/4`.

- `build/3` (internal) starts from the restricted query and compiles `where:`, `order_by:` and
  `load:`. It uses `:read`, or the `ability:` its declaration names; no option of a call can choose the
  rule. Related rows always pass their own `:read`.
- `all/4` runs it. The result is an Ecto result: derived fields arrive through `select_merge`
  into virtual fields, relationships through Ecto preloads whose queries are themselves built
  by the same builder. `merge_loads/2` in `Roost.Query` combines nested filters and loads
  under the parent's scope and rejects incompatible sorts, arguments and pagination.
  It orders dependencies before their consumers, so each SQL calculation is selected
  once and each Elixir calculation runs once on its row, with the same bindings.
  The child query is separate from the parent's joins and aggregates.
- `only:` can return a count, an existence test or the chosen fields under the same filter,
  limit and offset. Only the fields need an order. All three skip the default loads.
- `lock:` compiles tests on related rows as `EXISTS`, as a write does, and locks the row's own table. It raises outside of a
  transaction and on SQLite.
- `load: [can: [...]]` selects each existing-row write's policy as a boolean into the `can` map.
- `query/3` and a list read with `only: :query` return the same **sealed** shape: `from x in subquery(inner)`, where `inner` is
  restricted, masked and optionally carries derived fields. Ecto composed around it can narrow,
  join and aggregate, and sees derived fields as ordinary columns. It cannot widen the rows
  (`or_where: true` is confined to the subquery's rows) or read a masked column. Whatever else
  that code joins is unscoped. With a named read the seal includes its ability, its filter
  with the values already bound, and the order that selects a limited or offset subset.
  The outer query decides the order in which to present those rows.

## Writes

The domain checks association changes after validation, before converting changes to
assignments. The insert boundary checks populated data too, and checks again after
deferred callbacks. Embeds have a separate guarded-update restriction.

`update_query/5` builds one statement:

```sql
UPDATE tickets AS t0 SET ...
WHERE tenant AND rule AND precondition AND target
RETURNING t0.id
```

- **Target.** An id must match one row; a list must match every id or the transaction rolls
  back with one opaque `:not_found`; a filter updates what qualifies and returns the count.
  A domain operation takes one row unless it declares `target: :many` (a list or a filter) or
  `target: :any`; the domain checks the target's shape before the transaction starts.
  A filter target is additionally restricted by `:read`, because a filter and its count would
  otherwise reveal facts about rows the actor may change but not see. An id target is not.
- **Own-column tests** stay in the statement's own `WHERE`. Under PostgreSQL `READ COMMITTED`,
  a statement that waited on a row lock re-evaluates that clause against the committed row.
- **Tests that need another table** cannot be joins in an `UPDATE`, so the compiler routes them to
  `exists_self/3`: a correlated `EXISTS` over one row of nothing, in which every
  column read from the row, including the foreign keys its joins follow, comes from the
  statement's own row through `parent_as` (`own/2`). It does not look the row up again: an insert that
  meets a row added since the statement began could not find it. The joins inside are left joins, so "no
  related row" keeps its meaning under `!=`, `not` and `is_nil`. After a lock wait the subquery
  sees the committed row; the *other* table is seen as of the statement's start.
- **`set:`** may read only the row's own columns; an expression that would need a join or a
  subquery raises. In a create there is no row, so the checker refuses every field, folds the value to a
  literal and the changeset takes it (`stamped/4`).
  The tenant field cannot be set.
- **What comes back** depends on the target. For one id or a list, `reread/7` applies `:read`,
  masks and any declared `load:` in the same transaction. It preserves the caller's order.
  A row the actor can no longer read becomes `%Roost.NotVisible{id: id}`. When the scope
  alone decides visibility and no load is requested, the statement supplies all the data.
  A filter gives a count and skips the load, including the gates of any `can:` answers.
  HTTP and MCP project the answer directly. Both check at compilation that a declared
  write loads the derived fields they publish. A custom operation loads its
  checked result before the event. The returned schema can differ from the target.
  The body remains responsible for which rows it returns.

`ensure:` is a post-condition checked on the written rows, with a rollback; a hard delete leaves no
row to check and refuses it. Arguments and changesets are checked before the transaction starts, so
invalid input does not roll back a caller's `transact/1`. A preview and an invalid submission
share the same field and argument casts in `Roost.Changeset`. Only field changes
reach the write. For a form, `Ecto.Changeset.merge/2` combines validations and errors,
with arguments in the form parameters. A constraint error after submission uses
the original inputs, preserving nested errors from an insert.

A create stamps the tenant from the scope. A refusal the scope already decides
comes before the insert. Otherwise, when the write rule needs the new row,
`confirm/7` checks it in SQL. It can select the read rule as a boolean in that
same query, including when looking up a kept row. A false read gives a marker.
Only a plain result combines those checks. For a `load:`, Roost uses the same
scoped read as an update, including for relationships. The parent can have
changed since `RETURNING` if the database ran an `AFTER` trigger.
An insert that needs no other statement runs without a
transaction, and its event follows it. With `conflict:` it is an `ON CONFLICT DO UPDATE` whose `WHERE` is the tenant and the rule, or
`false` when there is no `replace:`. Its `where:` joins that clause, and `new.field` is `EXCLUDED.field`.
A statement that leaves the row alone writes nothing and, on PostgreSQL, locks the row, which is then
read under the same rule. The list of rows written decides both whether to send
an event and which tag to give for `returns: :outcome`. An insert or a replacement
gives `:written`. A conflict left alone gives `:kept`. The tag costs no additional statement.
A delete is one guarded `DELETE` (or, with `set:`, an `UPDATE`). After a miss on one id
the domain reads that id under `:read` to choose between `:not_found` and `:not_allowed`
(`errors: :readable`, the default); `:opaque` and `:detailed` are opt-in.

An invariant that spans rows, such as a capacity limit, needs a lock taken in the operation's
body. `ensure:` is a check, not a lock. `Roost.update(target, set: [])` checks and locks the target
row without changing it; `Roost.query(scope, Schema, lock: "FOR UPDATE")` locks rows of a scoped
query. PostgreSQL cannot lock through an outer join, so that query compiles its related-row tests
as `EXISTS`, as an `UPDATE` does.

### Calls at the same time

- On PostgreSQL a write that waited for another re-checks its own columns against the committed row. A test on a
  related table sees that table as it was when the statement began.
- Calls that each write one named row end as if they had run one after another. A write over a filter can miss a
  row that comes to match while it runs.
- Two writes that each take several of the same rows can wait for each other. PostgreSQL then undoes one, which
  raises `Postgrex.Error` with `:deadlock_detected`. Nothing of it is left and it can be tried again.
- A refused write asks afterwards why. If another write commits in between, the reason can be of that later
  moment. The refusal itself stands.

## Operations, transactions, events

Each declaration makes one `Roost.Operation`. A transition becomes an update with a guard and a
field to set. An operation with a custom body keeps a private function for the body. The domain
indexes operations by name and keeps their original order for reflection. Its generated public
functions, scope first, dispatch by that same name.
[Roost.Verify](https://github.com/vkryukov/roost/blob/main/lib/roost/verify.ex) checks references across schemas
after compilation. The manifest projects those checked declarations into the public contract.

A custom write on a schema is `defoperation name(scope, target, args),
on: Schema` with an inline body; it defines `name(scope, target, params \\ %{})` and always runs
in the domain's transaction. The body receives a `Roost.Target` carrying the scope, schema,
ability (the operation's name unless it declares `ability:`; several writes may share one), the caller's target, the declared `where:` and the cast arguments. Passing it to
`Roost.update/2` or `Roost.delete(target, opts \\ [])` applies the tenant and the rule and compiles the declared
`where:` and any `where:` the body passes as one conjunction in the guarded statement; a miss on
the declared precondition is reported per `errors:`. The declared `where:` is eligibility: `can?/3`
and `load: [can: [...]]` are the gate (no SQL), the rule and that `where:`. It promises nothing
about what the body does: the body is trusted code, and direct Repo calls bypass these checks.
`kind:` (`:update` or `:delete`) is the operation's kind in the manifest, JSON:API routing and
events. Served over JSON:API, such an operation must declare `returns:` (checked at compile time
once the domain is compiled). One that returns the schema's struct is a `patch` or a `delete` and renders a
resource, the marker or the delete acknowledgement. A plain `route` requires an explicit JSON-compatible
result type. For other structs or lists of structs, return the public fields in typed maps.

A `defoperation` without `on:` checks the caller before casting, then checks
the return value before the commit. Row authorization remains with the body. With
`transaction: false` the body opens its own transactions, and its event waits only for one the caller has open.
The caller gate, `allow:`, is `true` or a condition on facts of the scope.
The expression checker in `lib/roost/check.ex` evaluates the gate from scope facts in Elixir
before the call runs any SQL.
Domain verification refuses a gate that requires more than scope facts (D36).
[Roost.Args](https://github.com/vkryukov/roost/blob/main/lib/roost/args.ex) normalizes types
for inputs and results. Once modules are available, the verifier checks both, down to the
fields of an object. A default has to pass its cast unchanged, since Ecto treats it as data.
A call casts arguments and checks results without changing them. A public result needs an
explicit JSON mapping. A `Decimal` is a string.

The rule and domain listings read compiled declarations. The manifest includes
accepted fields, argument defaults and blank handling, read limits, assignment expressions,
rule expressions, masks and derived definitions. An operation's kind describes the call.
`custom.run` and `custom.transaction` describe a user-supplied body. The listings never execute
the callback or decide whether a particular request is allowed.

`Domain.transact/2` passes a function or `Ecto.Multi` to `Repo.transact/2`. The optional
`use Roost.Transaction` in a Repo wraps that same Ecto entry point, including calls through
`Repo.transaction/2`. Each successful call contributes its events and callbacks to the
surrounding transaction. The outermost commit delivers them in registration order.
A declared write that matched no row sends no event. A successful custom operation sends its
own event even when it only read data. An operation that fails after its
input was accepted undoes the whole transaction, also when the function given to `transact/1` handles
the error: if it then returns `{:ok, _}`, the answer is `{:error, :rollback}`, and any further call to
the database in it raises. Invalid input undoes nothing. If Ecto reports an existing
transaction outside both entry points, Roost drops events and warns. Explicit callbacks
raise. Only domains with handlers build events.
A handler is trusted code and receives unmasked rows. A PubSub topic is not a scope.

Use the same process, Repo module and dynamic Repo instance for work that belongs together.
The registered name and pid of one instance identify the same queue. It is restored
before callbacks run, so a callback can start another transaction. Each handler or
callback runs with the committing pid selected and fresh scope facts even if the call that
wrote the rows is still on the stack. An explicit callback inside a detected but unobserved transaction
raises. Raw SQL transaction control bypasses this integration.

A job enqueued with `Oban.insert` rolls back with the data only if Oban uses the same Repo (and
dynamic repo or database) and the call is made from the process holding the transaction.

## Extensibility

Macros emit data; each module validates what is local at compile time; checks that span modules
run in `@after_verify`, which adds no compile-time dependency between schemas. There is no
transformer graph and no extension that rewrites another module. A trait is an ordinary `use`
macro that calls the same public macros. Surfaces live outside the domain and declare outputs,
filters and sorts as allowlists. `Roost.Manifest.operation!(domain, name)` gives the same entry
as the full `Roost.manifest/1`. The adapters look up individual entries, check the selected
route or tool against the current domain before running it and call its public function.
Run [the dispatch benchmark](bench/dispatch.exs) in Helpdesk to measure the work before SQL.

## Ecto facts the design relies on

Checked on Ecto 3.15, ecto_sqlite3 0.27, Postgrex 0.23:

- `as(^name)`, `parent_as(^name)` and `field(binding, ^name)` work inside `dynamic`.
- `join(q, :left, [], r in ^source, as: ^name, on: ^dynamic)` accepts interpolated names.
- `select_merge(q, ^%{field => dynamic})` works, including a nested map for `can`.
- A subquery whose select is a schema struct with merged fields yields structs to the outer
  query, and the merged fields are addressable as `t.field`.
- `exists(subquery(q))` and scalar `subquery(q)` comparisons work inside `dynamic`.
- `update(q, set: ^[field: dynamic])` and `update_all` with `select` (RETURNING) work on both
  adapters.
- An untyped parameter compared with a dynamically named field is not cast, so every constant
  is emitted as `type(^value, ^type)`.
