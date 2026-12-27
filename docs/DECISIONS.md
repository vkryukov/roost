# Decisions

This file records why the design is the way it is and what each choice gave up. The D-numbers are
stable: code and tests cite them. Dates are December 2026.

[Open work](open-work.md) has the known limits and the ideas not yet designed.

## Goals

1. Keep what makes Ash worth using: one introspectable model; one expression language for
   calculations, aggregates, filters and policies; authorization as a row filter; named
   operations from which APIs can be derived.
2. Drop flexibility that costs more than it returns: pluggable data layers and the in-memory
   engine behind them, Spark's transformer graph, the SAT solver, three envelope structs,
   separate single and bulk write paths, `manage_relationship`.
3. SQL only, on the application's own Repo, so Oban, the test sandbox and existing Ecto code
   share one connection and transaction. Oban compatibility is a requirement.
4. No silent fallbacks, and honest limits.
5. Not so minimal that it reads worse than Ash. Sugar is welcome where it removes boilerplate;
   syntax should not differ from Ecto's without a reason.
6. Specify portable behavior. Each adapter may use different SQL to deliver it.
7. Add a feature to the core when it removes a decision the application would otherwise
   have to keep consistent in two or more places.

## Decisions

### D1. Ecto is the foundation, not only the connection

A resource is an `Ecto.Schema`, a read is an `Ecto.Query`, input is an `Ecto.Changeset`.

*Why.* Keeping `Ecto.Repo` while rejecting the schema and query layers meant writing a schema
DSL, a type system, a SQL compiler for two dialects and row loading, and losing changesets,
forms, preloads and every library built on Ecto schemas.

*Cost.* Ecto's query builder is the ceiling: shapes only one adapter has need a `fragment`.
Structs carry `__meta__`. A SQL generator of our own would buy precise control over
adapter-specific shapes; nothing so far has needed it.

*Rejected.* Plain structs with an own SQL compiler (Basalt 1). Real PostgreSQL row-level
security as the mechanism: SQLite has none, it needs a session variable per transaction, and
policies that read other tables recurse. Exporting the rules *as* RLS policies for defence in
depth remains a possible add-on.

### D2. Expressions are two-valued

Every comparison, `!=` included, is true only when both sides are present; `not` is the exact
complement. Comparing with a literal or spliced `nil` raises, and so does a `nil` in a transition's
`from:`. The right side of `in` is a list, or an actor, scope or argument fact that holds one; a `nil`
in a fact's list matches nothing. `a in list` means `a == m1 or a == m2 ...`, also when every side is
known before the query runs, so `1 in [1.0]` is true and an atom beside a string raises.
Division by zero also gives a missing value. When `cost` is zero, `n / cost != 1` is false and
`not (n / cost == 1)` is true. Require presence explicitly when a missing quotient must deny access.

*Why.* It removes the NULL truth matrix and makes every rule safely negatable. "A comparison with
a missing side is false" is one rule for every operator, it selects the rows Ecto and Ash select
for a bare comparison, and it agrees with gates (D36). Ecto also refuses a `nil` comparison, and
Ash warns; here it would have been a constant answer for every row, given silently.

*Cost, to decide knowingly.* A `forbid` over missing data does not fire, `!=` included:
`forbid team != actor.team` skips a row with no team. Basalt 1 failed closed there. Authors who
want that write `forbid not (score >= 0)` or `forbid not (team == actor.team)`. That is acceptable
for nullable business data because required actor facts are treated differently (D4). `a != b` and
`not (a == b)` differ when a side is missing.

*Rejected.* `!=` as `not ==`, the first form: `priority != :high` matched rows with no priority, and
`permit owner_id != actor.id` let a row through because a side was missing. SQL's own `not`, as in
Ecto and Ash: missing data would switch off a negated rule. Reading `== nil` as `is_nil`: `nil` would
then equal `nil` in one spelling and not in another. `from: [nil, :open]` as `is_nil(status) or
status in [:open]`, for the same reason: an `update` with `where: is_nil(status)` says it. Sets and
other enumerables after `in`: a caller writes `^MapSet.to_list(set)`, and one shape stays to check. `in`
over a column or an expression: no portable SQL covers an array column on both databases.
Elixir's strict `in` for constants would make `1 in [1.0]` false. It would also return false for
`"banned" in [:banned]`, silently switching off a `forbid` on a type error.

### D3. The database is the only row evaluator

Elixir folds constants; it never evaluates a row.

*Why.* One implementation of the expression language, so no SQL/Elixir parity problem.

*Cost.* `can?/3` on one struct and the rule check on a create each cost a query. No in-memory
matching of a record against a filter. An evaluator for expressions over loaded fields could be
added later without changing semantics.

### D4. The scope is trusted, declared input

A rule that reads a fact the scope lacks raises, and so does one that reads a fact declared
`required:` when it is `nil`.
The scope is the application's own struct, as in Phoenix 1.8 generators and Ash's `scope:`.

### D5. Rules live on the schema; `:read` is applied automatically

Chosen over a policy module per domain because `:read` has to be found from any relationship.
Reads use the ability `:read`; a write's ability is its operation's name unless it declares
`ability:` (D22). Trusted and scoped
modes replace Basalt 1's `read_operation` per relation.

*Open.* One policy file per domain is easier to audit. Both layouts can share the semantics.

### D6. Permissions are data

`load: [can: [...]]` replaces the tri-state `preflight/4`. It is snapshot eligibility (the rule
and the declared `where:`), not a promise, and showing it is a disclosure.

### D7. One guarded statement per write; single is a set of one

No per-row fallback. A write that cannot be one statement is a `defoperation ..., on:` body.

### D8. Scoped queries are sealed; composed Ecto is trusted

`Roost.query` returns a subquery that outer Ecto cannot widen, with derived fields available
as columns. Code composed around it must not be built from surface input.

### D9. Errors say only what the actor could have read

Lists: one opaque `:not_found`. Single target: `:not_found` if the row is not readable,
`:not_allowed` with no reason if it is. `:forbidden` versus `:conflict` is opt-in per operation.
This is a compromise between three answers by default and one.

### D10. Events are delivered by the domain's own transaction (also the Repo's in D74)

Keep `Domain.transact/1` for automatic delivery. Domains using the same Repo share
the queue. The outermost commit releases events and a rollback discards them.
A Repo can also wrap Ecto's entry point (D74). Outside these two entry points
Roost warns and drops events, including on a successful commit.

*Why.* A game mutation could broadcast an uncommitted version when the caller rolled back. A handler on
the declared write sees the actual version and runs at the right time.

*Given up.* Transparent delivery in an arbitrary Repo transaction, and recovery
if the process dies after commit. Use a transactional job for durable work.

A declared write that matched no row (an empty list, a filter nothing matches) sends no event: nothing
happened, and a handler would only have to find that out. One that matched rows sends it even when it
had nothing to set, and a `defoperation` always does, because what its body did is not known.

### D11. Changesets are built, not written

Constraints go on `field`; `accept:` on the operation; Roost builds the `Ecto.Changeset`.
A hand-written changeset function stays possible. This replaced an earlier version that
required one and read constraints from it by running it on empty input, which
cannot see conditional casts or validations.

The row an update changes is not read first. Its changeset starts from fields that are
`%Roost.NotLoaded{}`, so every value that is cast or put is a change. Started from a new struct, Ecto
would drop one equal to the schema's default, and clearing a field through `changeset:` or `validate:`
was ignored with `{:ok, row}`. *Cost.* A function that reads a field it was not given gets the marker,
not a default that had nothing to do with the row: it should ask `get_change/3`. A custom type whose
`equal?/2` has no clause for other values raises. Embeds retain their empty values for Ecto.
Return a changeset field error for changed embeds and submitted `cast_embed` inputs,
both in the preview and before a guarded update. Client input can trigger this error. Ecto may see a clear
as unchanged because the old embed was never read. A callback that leaves neither a change nor
cast input cannot signal a clear. Use a `defoperation` to write embeds. Guarded updates also
refuse `prepare_changes` and `optimistic_lock`, which would never run. `changeset/3`, for a form, starts from a new struct.

`changeset:` replaces what Roost builds, so `accept:` beside it would do nothing and is refused (D25).
With no declared arguments a write's changeset takes the input directly. A session changeset
can take a user struct. Passing it through an empty schemaless cast first made the form work
and the create fail. A `defoperation` only takes arguments. Its form and body must both
respect Ecto's `:invalid` input, even when there are no arguments to fill in.

### D12. Sugar where it removes boilerplate

Key type, foreign key type and UTC timestamps are defaults of `use Roost.Schema`. Ecto's own
syntax is kept where it is already the short form (enums, associations). A position that Roost
declares as an expression takes it bare (`where: status == :open`, `permit :all, actor.role ==
:admin`); `expr(...)` is for building an expression as a value in ordinary code. A `set:` value is
an expression only when its syntax is one, so `set: [n: -1]` stays a value. Use `accept: [:meta]`
or a changeset to write a map. Explicit assignments use the expression types in D38.

### D13. Reuse through functions, not behaviours

A reusable change is a function returning an expression or options; complex logic is a
`defoperation` body, or a function in its own module that the body calls. Ash's change,
validation, preparation and calculation behaviours have no counterpart. Given up: hooks as a list that extensions can add to; one change serving both a
per-record and an atomic path; named lifecycle points before and after the transaction.

### D14. Transitions and the query pipeline are sugar

Roles were too, until D52 removed them. `transition ... from:, to:` means
a `where:` and a `set:`. A computed destination such as `to: arg.next` therefore
counts as a use of the argument even if no other expression reads it. Keywords were chosen over a positional form because
`:open -> :closed` is not valid Elixir in that position. An Ecto-style binding syntax inside `expr` (`t.status == :open`)
was rejected: the binding-free form is shorter, and two spellings of one thing is difference for
its own sake.

Keep Ecto's verbs for queries. In a module that uses both builders, `require Roost.Query, as: Q`
lets a binding-free `Q.where` sit beside an Ecto `where`. The cost is qualifying the builder
there. Importing the expression language on its own must leave ordinary Elixir alone, so its
printer is `Roost.Expr.format/1`. It groups operators as Elixir parses them, including
membership inside a comparison and the converse.

### D15. A caller gate is stricter than a rule

**Replaced by D36.**

`defoperation ..., allow:` is decided in Elixir, before arguments are cast, by its own small
evaluator, not by the rule compiler. It may name roles and combine `actor.` and `scope.` facts
with `and`, `or`, `not`, `==`, `!=` and `in` over a literal list; anything that reads a row or
an argument is a compile error, and the list is an allowlist, so later expression forms stay
out until added. A fact used as a condition must be exactly `true` or `false`; a comparison
needs two atoms, strings, numbers or booleans; and a fact that is missing, `nil` or of the
wrong kind denies the whole gate wherever it appears, even under `not`, `!=` or `or`.

*Why.* D3 keeps rows in the database; a gate reads no row, so Elixir can decide it with no SQL
and no parity problem. Rule logic (D2) treats any non-nil value as true and makes a negated
comparison with `nil` true, which is right for filtering rows and wrong for admitting a caller:
`scope.internal?` holding `"false"`, or `not actor.suspended?` with the fact missing, would
pass. A gate fails closed instead.

*Cost.* Two logics for similar-looking syntax. A role used in a gate must itself satisfy the
gate allowlist, checked when the domain is verified, so a role that reads a row (`agent_id ==
actor.id`) works in `permit` and not in `allow:`.

### D16. A write's result follows from its declaration

An update, transition or delete takes one row unless it declares `target: :many` (a list or a
filter) or `target: :any`; a list or a filter passed to a one-row operation raises. Until 0.3.0
the default was `:any`, so the shape of the result depended on the value passed at run time.

A written row the caller can no longer read is `{:ok, %Roost.NotVisible{id: id}}`, in the row's
place in a list. This replaces three spellings: `{:written, id}` from guarded writes, and
`{:committed, :not_visible}` and `{:pending, :not_visible}` from a 0.2.0 view after a write. It reverses an earlier
two-tuple design: whether the write has committed depends
only on whether the caller opened a transaction around the call, which the caller knows.

Given up: a bare `{:ok, row}` match also matches the marker, and fails on first field access
with a `KeyError`. The marker sits inside `{:ok, _}` so that one spelling serves a single row and
an element of a list; the documented match is the struct pattern, `{:ok, %Ticket{} = t}`.
`{:deleted, id}` stays: after a hard delete there is no row to see for anyone.

### D17. An aggregate over a masked value is nil, not partial

`sum`, `min`, `max` and `avg` aggregate a persisted column of a related schema, over the rows
the caller may read (scoped) or every row of the tenant (trusted, inside a rule). When the
column has a `hide` and any contributing row's value is masked from the caller, the aggregate
is `nil`. Each function admits a fixed set of column types (numbers for all four, dates and
times also for `min` and `max`); anything else is a compile error, not a cast.

*Why.* A mask is per row, so aggregating the masked column would return a total over the
visible values that looks like the whole one. `nil` says "not yours to know", as a masked field
does. The admitted types are the ones confirmed to round-trip on SQLite and PostgreSQL.

With nothing to add up `sum` is `0`, whether there is no row or only rows whose value is missing; SQL
says `NULL` for both, and Roost said `0` and `nil` until December 2026, so adding an empty row turned a
total of 0 into nil. `min`, `max` and `avg` of nothing are nil. A nil `sum` on a row that exists
therefore always means "hidden from you". Given up: telling "no values" from "values that add up to
0", which `count(items, not is_nil(cost))` answers.

*Cost.* A caller who may see most values gets nothing; a condition that excludes the masked
rows (`sum(items.cost, shown)`) gets the visible part explicitly. The check uses an extra
column in a grouped query or an inline condition in a scalar subquery.

### D18. One macro reads one row by key

**`fixed: true` and what it was for are gone (D36).** The key rule stands.

`read name, Schema, by: field` reads one row; `fixed: true` makes it the named read that 0.2.0
spelled `view`. A fixed read defines `name(scope, key)` only, so the caller cannot add loads or
filters. It is the only read a checked function can return (`returns: {:read, name}`) and the
only one <code>Roost.after_write/4</code> accepts, and `Roost.JsonApi` refuses to expose it. 0.3.0 keeps
these properties of the named view and drops the second macro.

Every read by a field applies one key rule: a key that does not cast to the field's type, or
that is or casts to `nil`, is `{:error, :not_found}`, and the same rule checks the key a body
returns before the transaction commits. The view's extra scalar test is gone, so a `Date` key
on a `:date` field is valid.

Given up: a fixed read is a flag on `read`, so a reader looks for `fixed: true` rather than a
distinct macro name to know that the caller cannot widen it.

### D19. Strict mode is one line in the Repo, and trusted reads say so

`use Roost.Strict, enabled: Mix.env() == :test` in the application's Repo defines
`prepare_query/3`. With it, a query that reads a schema with a tenant, a rule or a mask raises
unless Roost issued it (`roost: true`), it is composed around `Roost.query/3` (recognized by the
sealed query's root binding), or the call passes `trusted: true`. `enabled:` is required and is
the only switch; there is no application config key.

*Why.* Trusted Ecto looks exactly like ordinary Ecto, and the first application moved to Roost let a
trusted reload reach LiveView assigns unnoticed. A schema with rules and no tenant needs the
same protection as a tenant schema. One spelling, on the call itself, keeps the mark next to the
code a reviewer reads.

*Cost.* Only queries are checked: Ecto has no hook for struct inserts, updates and deletes or
for `insert_all` of rows. Only `from` and joins are inspected, not CTEs, unions or subqueries
inside `where` and `select`. `Repo.preload`, `Repo.get`, `Repo.reload` and
`unsafe_validate_unique` need the option passed. It is a development aid, not a boundary.

### D20. A custom write declares its precondition; its body is trusted

`defoperation name(scope, target, args), on: Schema` is a write whose body does the work. It
replaced 0.2.0's `update name, Schema, run:` function, which took the target first and could not
declare a result (D21), with `defoperation`'s scope-first head, inline body and declared result. The
precondition is declared as `where:` instead of living only in the body's `Roost.update/2`
call: there `can?/3` could not see it, so Helpdesk's admin was told they could escalate an
urgent ticket that the body then refused. Writes through the target compile the declared
`where:` and the body's own as one conjunction in the guarded statement (D7), and `can?/3` is
the gate, the rule and the declared `where:`.

The declared `where:` is eligibility, evaluated when asked. It promises nothing about what the
body does, about locks the body takes, or about a body that never uses the target: the body is
trusted code, and the rule and the `where:` gate only writes made through the target. So
`allow:` is required on every `defoperation`; whether the head binds the target proves nothing
about whether the body uses it. `kind:` (`:update` or `:delete`) keeps manifest, routing and
event consumers of the former `run:` form working.

Given up: an exposed operation must declare `returns:`, because a route cannot assume a
resource from a result that may be anything. The check needs the compiled domain, so it runs
when the API module is verified, not when it is expanded.

### D21. `defoperation` is the only custom operation

0.2.0 had three forms for one job, with three argument orders: `action` called its function
with `(args, scope)`, `update` and `delete` with `run:` called theirs with
`(target, args, scope)`, and `defoperation` takes the scope first. Arity was checked, order was
not, so a swapped argument compiled. `action` and `run:` on `update` and `delete` are gone. A
body that lives in another module is a one-line call from the `defoperation` body, so nothing
the removed forms did is lost.

*Cost.* `defoperation` requires `allow:`, which `action` and `run:` never asked for; a converted
operation states `allow: true` where it admitted every caller. A function reference is no
longer a complete declaration: the head names the arguments the body passes on.

### D22. A permit names abilities, and the names are checked

A write's ability was always its operation's name, so a permit had to list every operation that
does one thing (one application granted four operations on one predicate), and a misspelled name failed
closed with no signal. `ability:` on a write names the rule it is checked against, defaulting to
the operation's name. The same check applies to that default, to an explicit option and
to the ability a write takes in the kernel. A write named `:read` could otherwise mark a
message as read on the strength of permission to see it. Both `:read` and `:all` are
reserved. The latter names every ability. A read takes `ability:` too (D59).

Renaming a write's ability silently detaches every rule that still names the operation, and a
detached `forbid` fails open. So when an operation's ability differs from its name and a rule on
its schema names the operation, compilation fails, even when another operation has that name
as its ability (the rule cannot say which of the two it meant). `can?/3`, `load: [can: [...]]`, events and errors stay keyed by the
operation: two operations sharing an ability can still differ in their `where:`.

A typo is caught by `Roost.Rules.check/2` and `mix roost.rules --check`, not at compile time:
which abilities exist depends on every domain that uses a schema, and a schema compiles without
knowing them. The check takes the domains to consider and an `extra:` list for abilities used only
through kernel calls. *Given up:* ability hierarchies and wildcards beyond `:all`.

### D23. `explain` is a trusted kernel function, evaluated by the database

`Roost.explain(domain, scope, operation, record_or_id, args)` answers why an operation is or is
not allowed on one row: each permit and forbid that names the ability or `:all`, printed as
source with `matched?`, the declared `where:` with `held?`, the gate for a `defoperation ...,
on:`, and for a `read ..., by:` whether the lookup field is visible. It is one statement in
trusted mode that selects a boolean per rule for the row with that key in the tenant, as
`load: [can: ...]` does (D3); only the gate, which reads no row, is decided in Elixir (D36).
A write is explained as it is enforced. A read's `where:` and lookup field are compiled in scoped
mode, as the read compiles them, because there masked fields read as `nil` and related rows pass
their own read rule.

It is a kernel function, not a function generated on each domain: it reserves no name, is not an
operation, and cannot reach the manifest or a surface. It reveals facts about rows the scope may
not read, so it is for development and tests, and its result is never returned to a caller.
*Given up:* explaining a `create` (there is no row yet) or a custom operation's body, and
answering for a read's options, `limit:` or pagination.

### D24. A locking query is asked for by `lock:`

PostgreSQL refuses `FOR UPDATE` on the nullable side of an outer join, and a sealed query follows
relationships with outer joins. `Roost.query(scope, Schema, lock: "FOR UPDATE")` compiles the same
rule, masks and `where:` with `EXISTS`, as a guarded write does, and puts the lock on the outer
query, so the caller's own filter decides which rows are locked. Plain scoped queries keep the
joins, which give the planner more choice.
*Given up:* a `load:` whose value needs a join, such as an aggregate, in a locking query.

### D25. A declaration that cannot work, or would do nothing, does not compile

An option nobody reads, a mask on a derived field, a second `hide` for one field, a transition to
a state its enum lacks, a `set:` of the tenant or of another table's column, an exposed operation
without a usable route: each was accepted and then ignored or failed on every call. They are
refused, at compile time where the declaration is known and at the call otherwise (`wher:` on
`Roost.update/6`).

A mask belongs to a column. Masking a derived field could be built, but two meanings would follow:
a derived field already reads the masked value of each column it names, so hiding its inputs hides
it, in filters and sorts too.

The checker also refuses incompatible comparisons, nonboolean conditions, invalid destinations
and scalar arguments used as lists. It checks every branch before emitting SQL. A runtime fact
that cannot be checked until it is bound raises when needed. Returning false for it could grant
access under `not` or bypass a `forbid`.

### D26. A derived field of a missing row is nil

`ticket.mine?` asks about a row. When there is none, because the foreign key is `nil`, points into
another tenant, or points to a row the actor may not read, a predicate does not hold (and its
negation does), and any other derived field is `nil`. Before, the definition was computed over the
empty side of the left join, where `is_nil(deleted_at)` and `not (status == :closed)` are true: a
rule such as `permit :read, ticket.active?` passed a row whose foreign key led nowhere.

*Cost.* `rep.open_tickets` is `nil`, not `0`, for a ticket with no representative. A path to a
column keeps its D2 meaning, so `is_nil(ticket.deleted_at)` is still true with no ticket, and is
not the same as a predicate with that definition.

### D27. A key cannot be hidden

`hide` is refused on a primary key and on a column a relationship joins on, checked from both
ends. Masking the column alone did not hide it: `agent_id == 5` saw `nil` while `agent.id == 5`,
`exists(cases, ...)` and a preload all followed the real key. The tenant column may be hidden.

*Given up:* hiding who a row belongs to while its relationship stays declared. Hide the related
row with its own `:read` rule, which leaves the bare key visible.

Loading is held to the same: a relationship may not filter or sort by a hidden column, and a
`many_to_many` through a schema with rules, masks or a tenant is refused, because Ecto reads the join
table past them. A join table given by its name is loaded: Roost cannot know what it holds, so its rows
are the application's to keep inside a tenant.

Ecto's `load_in_query: false` leaves a value out of the returned struct.
Roost needs every part of the primary key to identify that row, even in a
`NotVisible` result. Preloads need their owner keys. An Elixir calculation,
page cursor or published result needs the fields it takes from the struct.
Refuse an omitted column there. Otherwise a default like `nil` could silently
stand in for the actual value. SQL expressions and explicit `only:` projections
can still use the column under its usual mask.

### D28. Domain eligibility checks need an existing row

`can?/3` and `load: [can: [...]]` require a row-targeted write. A create checks the new
row inside the transaction. Checking a different row cannot predict that outcome, so
these helpers refuse a create just as `explain` does. The kernel's `can?` checks an
ability directly and has no operation kind.

Both domain helpers also refuse a read. They answered for a read with its filter compiled
in trusted mode, so a filter on a hidden field revealed it. A read answers by what it returns, and
`Roost.explain/5` explains one for a developer.

### D29. A relationship's own `where:` is refused in an expression

`has_many :closed, Case, where: [status: :closed]` loads only closed cases, but `count(closed)`
counted all of them. Translating Ecto's `where:` was possible; writing the condition in the
expression, `count(cases, status == :closed)`, is one spelling and needs no second language.

### D30. One rule types two values

The pair table in `Roost.Check.unify/3` decides comparisons, branches, arithmetic and assignments.
The SQL compiler and constant folding use that decision. Two integers stay integers for `+`, `-`
and `*`. Mixed pairs and both arguments of `/` become floats *before* the operation. Keys stay
exact in direct comparisons. If only the other schema declares the association, use `:id`
for a plain integer foreign key. Every schema can then recognize its own keys when queried
alone, without a global registry. No implicit text parsing, decimal arithmetic or float-to-integer writes.

Keep a whole-second column bare beside a known fractional instant. For example, `at < 10:00:00.5`
becomes `at <= 10:00:00`. Pad a known second for a microsecond column. Refuse different precisions
on two row expressions and any assignment or branch that would discard a nonzero fraction.
This gives up mixed row precision to remove lossy casts from writes, derived values and cursors.

`ago` with a known count runs in Elixir in any supported unit. A row count takes weeks through
seconds and a whole-second UTC clock. Normalize the SQL result to whole seconds so SQLite compares
it in the column's representation. PostgreSQL needs ISO DateStyle and a UTC session (D38).

### D31. The meaning of an expression is an executable model

`test/support/model.ex` evaluates an expression over rows in memory, with no SQL and none of the
compiler's code. It is the definition of the language: when the two disagree, the compiler is wrong
or the model is changed here first. Property tests generate well-typed expressions, rows and scopes,
and compare filters, loaded values, `can`, `can?`, guarded writes, locking reads and `explain` with
it on both databases. Two more need no model: a hidden value changes nothing a caller sees, and
pages joined are the sorted list.

`test/support/model_call.ex` does the same for one call of a declared write: the result, the rows
afterwards and the events. `test/support/model_ops.ex` declares every two options that may stand
together, and a test says which two no operation has. Another counts what generated calls answer, so a
generator that stops reaching an outcome fails instead of staying green.

`test/support/model_script.ex` puts calls in a row and inside `transact/1`.

D3 stands: the library still has one evaluator of rows, the database. The model is test code.

Generate mixed numbers, fractional division, zero divisors and missing operands. Generate invalid
pairs separately and require rejection. Check exact examples exactly. Native rounding and text
collation can differ across databases. Test a repeating average against each database's own
loaded value in filters, guards and cursors.

### D32. A blank clears a field in an update

A form sends `""` for a box left empty. In a create the field takes its default, as if it had not been
sent. In an update of an `accept:`ed field it becomes nil (or its default
where that is empty: `""`, `[]`, `%{}`), and a
`required: true` field refuses it.

*Why.* Whoever empties a box in an edit form means "no value". Ecto's `cast/4` writes the schema's
default there, a value nobody sent: emptying a priority of `high` made it `normal`. It also let a
`required: true` field with a default be blanked without an error.

Use Ecto's trimming rule for both the input and the default. A space is data for
`:binary`. Looking at the original parameter after the cast lets a custom type run
once and preserves the difference between sending the default and clearing the field.

*Given up.* The same answer as Ecto's `cast/4`, which an author who knows Ecto may expect, and which a
`changeset:` function still gives. And safety by default on a `NOT NULL` column that has a default and is
not `required: true`: clearing it now raises in the database, as an explicit nil always did. An
argument (`args:`) keeps its default for a blank: it belongs to one call, so there is nothing to clear.

### D33. One table of options

`Roost.Options` lists each option once: what it looks like and which forms take it. A soft delete and a
read by key are forms of their own, because they take other options than the macro they share. The
kernel's calls are in the same module. A test writes every option into every form and compares the
compiler's answer with the table, and the documentation of `Roost.Domain` is printed from it.

*Why.* The options were checked in five places, each knowing its own part, so a clash was found only by
a reader who thought of it. Writing the table down found these, all accepted until then and now refused:

- ignored: `order_by:` and `limit:` on a read by key, and `offset:` in a call of one; `errors:` with
  `target: :many`; an argument that nothing reads; `validate:` with no input; an `update` that writes
  nothing; a `create` that takes no input and does not say so
- failed on every call: a `validate:` or `changeset:` of the wrong arity; an embed in `accept:`; a
  field with `writable: :insert` in an update
- wrong: a `writable: :never` field that a create took and dropped; an update that changes the primary
  key, after which a write to a list reported the row as one the caller may not see

D38 checks that a `set:` or transition state fits its column and that the argument on the right of
`in` is a list. A declared write needs one primary key for its guard and result. An explicit
`errors:` on a kernel call uses the declaration's three modes and needs one row. Checking it
before applying the defaults keeps a `target: :any` operation free to take both shapes.

*Given up.* A declared argument kept only to be required, and an `update` used only as a guarded lock:
`Roost.update/6` with `set: []` is that.

A name in both `accept:` and `args:` would have two casts and just one JSON property.
Refuse the overlap, including matching types whose constraints or defaults could differ.
An empty string cannot supply a required value unless the argument says `blank: true`.
Reflect this in JSON Schema. An update may still omit an accepted field.

Verify input and result types together after compilation, including the fields of objects.
Ecto casts a change, so a default has to be a value of its type already. It must satisfy
the value constraints too. When an expression uses an argument, its default must also
fit the expression type, including every element of an array. An Elixir body alone
can accept larger integers. This gives up writing `default: "2"` for an integer, which
could hand the application a string when it omitted the input. Presence is checked on
the call. A required string may still start as an empty input in a form.

Elixir derives take no arguments. A `from:` dependency must be loadable without
arguments, including a SQL derive whose defaults supply every required value.
Check the same argument contract for runtime and declared loads. Empty load requests
skip SQL but still require a schema with one primary key when records are present.

### D34. A write renews `updated_at`

Every guarded UPDATE that writes a column also writes the one `timestamps()` keeps, with the function and
type the schema gave it. A value the write gives itself wins, nil too. An update with nothing to set
changes nothing, this column included.

*Why.* `timestamps()` promises it, and Ecto's `Repo.update` does it. Roost uses `update_all`, which does
not, so the column kept the time of the create.

*Given up.* Ecto skips a change to the value a row already has, and then leaves `updated_at`. Roost does
not read the row first, so there the time is renewed.

### D35. No helper for bulk inserts

`Roost.Bulk.insert_all/4` validated and batched trusted rows for schemas without a tenant. It was removed:
it applied no rule and a `defoperation` can call `Repo.insert_all` or `Ecto.Multi`.
One application had five uses of it. Two were upserts of one row. The other three
shared the importer's checks for empty keys, duplicates and the number of the failing row.

*Given up.* Applications that need row numbers and preflight across batches must own
that behavior. Reconsider a shared importer if another application needs the same contract.

### D36. Three features that another part already covered

- **`allow:` has no language of its own.** It had an expression language of its own, with logic stricter than a
  rule's (D15) and about 140 lines to decide it. The rule compiler already folds what it knows without SQL, so
  it decides the gate too, and a condition means one thing everywhere. (Until D52 the condition had to be a role.)
- **No fixed reads:** `fixed: true`, `returns: {:read, name}` and <code>Roost.after_write/4</code> all served "write, then
  return the row with more loaded". `load/3` on the row a write returned does that.
- **No `transaction?: false`.** A custom operation without a transaction or an event is a plain function. (D57
  brings it back for operations that a surface serves.)

A gate requires a boolean. A missing fact or a string such as `"false"` used as a condition raises.
An optional nil condition does not hold, so `not actor.suspended?` holds for nil, as in a `permit`.

*Given up.* A check in the body
runs after the arguments are cast and inside the transaction. A read that takes its key and nothing else. And
one trap is the author's to know: a body that reads its row back by key gets `:not_found` for a row the caller
may not see, and that error undoes the write. A transaction
adds a `BEGIN` and a `COMMIT`, so a single statement with no events is worth keeping in a plain function.

### D37. A surface is a package; core has what they share

JSON:API lives in `packages/roost_json_api`, with Plug as its dependency, its tests and the options of
its route words. Core no longer knows of it. What another surface, such as MCP tools, would otherwise copy stays:

- `Roost.manifest/1`, the operations and schemas as data. It now has a read's `order_by:`, which the
  package used to take from a private function. The `order_sensitive?` flag on read filters and
  derived fields lets a surface check its page keys and filter allowlist before serving a request.
- `Roost.Json`: the JSON Schema of an operation's input and of a `returns:`, values as JSON, and the text of a
  changeset's errors. It refuses a struct it does not know, where JSON:API used to print its fields.
- The types of `returns:`, checked when the operation runs. They are what makes a result safe to publish.
- The domain's public functions, called with a scope. Rules, masks and the tenant are applied there, so a
  surface cannot get them wrong. Which fields it shows is its own choice, and must be an allowlist.

*Why.* JSON:API was the largest file of core and had its own kind of defect. One repository for now: the two
change together, and the package tests run on core's schemas.

*Given up.* `{:error, {:row, n, reason}}` as "invalid row n", a courtesy to the removed `Roost.Bulk` (D35).

A resource attribute may be null. A required input says what a write accepts,
and the schema alone cannot say that a database column always has a value.
A mask can hide even a required field. OpenAPI therefore permits null on
resource attributes. Filters, write inputs and typed action results keep
their own declarations.

The manifest omits the tenant column unless it is a primary key. A resource already
publishes that key as its ID and a page needs its type for the tiebreaker. A filter
on that ID cannot change the scoped tenant. A module in `returns:` must supply a
struct or a cast function, including inside maps and arrays.

### D38. One check for the portable expression language

The [type table and examples](expressions.md) define what a declaration may ask
of either database. Check names, condition types, pairs and destinations together.
Check declarations at verification and caller expressions at use. A missing or
ill-typed required fact raises. Treating it as false can grant access under `not`.

For declared writes, validate the final cast arguments a declared expression
reads before opening a transaction. Report out-of-range values as changeset
errors alongside other input errors. Validate array elements too. This gives
up passing a value outside the portable type through an unused branch of a
declared expression. Values used solely by Elixir keep Ecto's input domain.
A dynamic expression inside an arbitrary callback has no such preflight.

When evaluation reaches `in`, bind both operands before deciding membership. An
empty list matches nothing, but cannot excuse a missing fact or make a storage-only
field comparable. A typed array still supplies its element type. This gives up
short-circuiting either operand of membership. An enclosing skipped branch still
needs no caller values. The model previously skipped the list for a nil left side,
while the checker skipped left-side facts for an empty list. Neither shortcut
belongs to the contract.

Keep mixed integer and float arithmetic. Division gives a float, or nil on a
missing operand or zero divisor. Keep identity comparisons exact, including `:id`
results and elements of an `{:array, :id}` argument. Use one flag
for a dependency on a float or decimal sum or average. Reports may use it where
the type permits. Permissions, masks, writes and cursor pages must be repeatable
on one database. A plan change repeated a row on the next page
even with unchanged data. Native integer averages stay.

A call captures one clock. Maps can take a new `:now` key. A scope struct must
include `:now` to use `now()` or `ago/2`. This gives up an implicit clock on
structs without that field. Reading the system clock twice can give different
seconds, and adding an undeclared key changes what an application callback receives.

*Given up.* Implicit conversion between unrelated types, lossy writes and identical
floating-point cutoffs across databases. The portable language excludes decimal
comparison and arithmetic, comparing two timestamp columns of different precisions,
and custom or `:binary_id` keys. Use `Ecto.UUID` for UUID keys. Write map, array and
decimal values through `accept:` or a changeset. The only value `set:` admits for
those columns is a literal `nil`. Keep Ecto for storage and adapter-specific queries.
Neither a dialect abstraction nor a new query API is needed here.

### D39. Push negation through checked conditions

The checker takes the complement after binding the facts a condition needs.
For example, `not (a < b)` means `a >= b or is_nil(a) or is_nil(b)` by D2.
A missing related row satisfies the negation of its predicate. A condition
used as a value is always boolean, even a double negative of a nullable flag.

*Why.* One SQL emitter can handle filters, rules, loaded permissions and the check for
a row that failed a postcondition. The rewrite preserves a bare `deleted_at IS NULL`
for a live-row index. The test checks index eligibility with both query planners.

*Given up.* A nullable operand may appear twice in SQL. A guarded write keeps the
comparison and its missing-value checks together inside one correlated subquery.
The compiler still chooses between one membership parameter and comparisons.

### D40. Keep the shared expression language

Keep goal 1, including value calculations and aggregates. A related boolean in
one application already serves both selection and display. A trial on its reports
used one definition per feature for both filtering and loading. Ecto can do that in
a subquery too. The gain is that a named calculation is available across scoped reads,
with the same masking rule. We accept the cost of preserving types, skipped branches
and ordering restrictions in the checker. Set aside the conditions-only alternative.

A folded literal needs no join. A selected arm keeps only its own SQL needs. The
whole expression still determines whether a page or write may depend on it (D38).
The [aggregate measurements](aggregate-performance.md) show why equivalent answers
can warrant different SQL plans. D41 records how Roost chooses between them.

### D41. Choose aggregate SQL from the shape of the read

The same child query supplies both plans, including tenant, permissions, filters and D17.
Use a scalar subquery for `can?` and for a top-level filter of the form
`id == ^value` with the sole primary key on the left and a literal on the right.
Reversed equality and a caller's single-element `in` do not trigger this shortcut.
For a positive limit, use scalar lookups for display if no join has been introduced
and offset plus limit is at most 101 (a page of 100 plus one lookahead row).
PostgreSQL can evaluate lookups on skipped rows. SQLite skips that work on the
indexed fixture, so the shared cutoff can cost it time on deep offsets.
This cutoff is a heuristic. The lookup plan needs an index
on the child foreign key, typically with the tenant first.

Otherwise group by parent and share the join when the relationship, access mode
and child query match exactly, including bound values. A masked column carries
its own flag. Count and other visible columns stay independent. Sealed queries
and guarded writes retain grouping because an outer caller controls selection.

*Cost.* Correlated expressions can repeat work and a hot parent can have many
children. Grouping can still scan a tenant for a selective non-key predicate.
The compiler inspects Ecto's join and select structures to extend a projection.
We accept that dependency and keep tests for both shapes. We skip a cost model,
adapter branches and an application option. See the [measurements](aggregate-performance.md).

### D42. Write related rows through their own operations

A ticket changeset could otherwise create an agent without checking the agent's
tenant, permissions or events. After callbacks, reject association changes on the
association field, including in previews. On insert also check populated data and
run a final check after deferred callbacks. Previews never execute deferred work.
Embeds stay part of the row and keep the guarded-update restriction.

*Given up.* The convenience of Ecto association persistence inside a managed
write. Use child operations in a transaction. Direct Repo calls remain trusted.

### D43. Count distinct visible values

A support report can count different subjects among open tickets with
`count_distinct(tickets.subject, status == :open)`. Both D41 plans count distinct
non-null values, returning zero for none. Keep the D17 mask over the entire
qualifying group before deduplication. A hidden duplicate must give the same
answer as a hidden new value.

*Given up.* General distinct modifiers and equality for approximate or
adapter-dependent values. Admit integers, IDs, UUIDs and strings.

### D44. Reuse a simple SQL derive as an aggregate input

A ticket can define its own billable hours once for both display and a
representative's total. Check the whole expansion, even a folded branch. Allow
local columns without hide rules, constants and facts. Give each derive its
own projection slot alongside persisted columns in a shared grouped query.

*Given up.* Arguments, relationship paths, nested aggregates, existence checks,
Elixir callbacks and masked dependencies. A masked input inside a calculation
would need a second definition of whether the result contributes to D17.

### D45. A nested query describes a separate scoped read

A representative list can load open tickets in subject order while counting
all readable tickets. Use the same query value, scope, masks and checker as for
a list. Combine filters with AND and merge loads recursively. Require agreement
on sorts (including association order) and on cast derive arguments.

An Elixir calculation reads its dependencies from the same row. Schedule them
once, before their consumers. If a read loads `overloaded?: [max_open: 3]`,
an agent's badge uses that threshold too. Asking for the badge cannot change
the threshold back to its default. Two explicit thresholds still conflict.
Each call to `load/3` starts a fresh read and copies only the fields requested.
Repeat the threshold when refreshing a badge. A row stores the calculated
value, with no record of the arguments used on a previous call.

*Given up.* Overriding a declared sort or choosing an arbitrary argument set for
one output slot. A preload spans multiple parents, so reject limit and offset.
D29 still applies to query-shaped loads.

### D46. Keep assignments in the manifest

Show accepted fields and declared assignments in the domain listing. Keep the
expressions and literals in `set:` so a reviewer can see both a transition and
its version increment without parsing source.

*Given up.* A names-only list. Consumers can use `Keyword.keys/1`. Callback
behavior remains opaque.

### D47. Ask separately about a keyed read and an argument-dependent write

**Replaced by D64.**

A read by key must apply the masked filter, so `readable?/3` runs that lookup
without loads. Invalid keys and invisible or absent rows all answer false.
For a single-row write whose guard reads arguments, `eligibility/4` checks the
gate, prepares the real input (including validation) and tests existence under
the write guard. A version check therefore uses the value the write will see.

*Given up.* One generic permission question and parameterized permission loads.
These answers are snapshots. They predict neither the body nor postconditions
and cannot replace the guarded write. Creates still need the inserted row.

### D48. A feature earns its place by what it derives

Roost is a smaller Ash: declare a domain once and derive the rest. So the first question about a feature is
what an application stops writing after declaring its domain. Access rules are one of the derived things and
not the subject. By this test MCP tools and migrations came in, and a tool that compared the rules of two
commits, with an evaluator of its own in the library, stayed out.

### D49. Descriptions belong to the operation

`description:` on an operation, an argument and a field is what `@doc`, OpenAPI and an agent's tool list
show. An application on Ash kept such words once for each tool, beside the action. A result field can say `null: true`,
and an argument `blank: true` when an empty text means something, such as "clear it". Both were needed to
describe that application's operations truly.

*Given up.* Telling a null that was sent from an argument that was left out. An operation checks that itself.

### D50. MCP tools are a surface like JSON:API

`packages/roost_mcp` reads the manifest and calls the domain. Names, schemas and hints are derived. A read is
read-only, a create without replacement only adds, and a custom operation is taken
for the worst until told otherwise. Only a read defaults to safe repetition. A write
needs an explicit `idempotent: true`. A conflict key can be nullable, a replacement can
charge a counter twice, and a transition can end in a state it accepts.
An unknown argument is refused by name, since an agent that misspells one
would otherwise believe it was heard. `Roost.Surface` holds the checks both surfaces make.

It keeps no session and streams nothing, which both generations of the protocol allow.

*Given up.* Resources, prompts, tasks and OAuth. An application that has them puts its own Plug in front.

### D51. Migrations come from comparing with the database

`mix roost.gen.migration` asks the database what it has, where Ash keeps snapshots of each resource. There are
no files to keep in step, it works on a database Roost did not create, and `--check` can prove in CI that
nothing is missing. `unique` and `index` were added to say what a schema could not, with the tenant first.

It only adds, and reports what no schema has. A dropped column may belong to somebody else, and a rename looks
like a drop and an add.

*Given up.* Running without a migrated database. Check constraints, defaults, `on_delete:` and schemas with a
prefix are written by hand.

### D52. No roles

A role was a named condition about the caller, in a module of its own: `role :admin, actor.role == :admin`,
then `permit :all, to: :admin`. The rule says the same without it, `permit :all, actor.role == :admin`, and a
condition that repeats is a function that returns an `expr(...)`. One application had eight roles, seven of them
flags such as `scope.internal?`, declared only because `allow:` took nothing else. `allow:` now takes the
condition. A constant other than `true` is refused, and so is anything that reads a row, an argument or the time.

*Given up.* The rules as a table with a column for each role. `mix roost.rules` prints the condition for each
ability instead. A misspelled role was a compile error, and `actor.role == :amdin` is not.

### D53. JSON:API with the words and formats of AshJsonApi

`expose :close_ticket` made the operation's name the path and wrapped every answer as a resource. Moving one
domain of an Ash application then took a Plug of 200 lines to keep its paths and bodies. Now a word says how an operation
is served. `index`, `get`, `post`, `patch` and `delete` have the routes and documents of the JSON:API
specification. `route` serves a custom operation that is not about one kind of row, which the specification says
nothing of: arguments under `data`, and the value as it is. For `route`, both the
input and the success value use `application/json`. A list of counts, for instance, is
a valid answer but cannot be a [JSON:API document](https://jsonapi.org/format/#document-top-level).
This gives up one media type for every request. Resources and all error documents keep
`application/vnd.api+json`. Plug and OpenAPI choose the type by the same rule.
An application's error handler must give a 4xx or 5xx status. A success status
would promise the caller a body of another shape.

Where the specification leaves a choice, such as filters, pages and the plain format, the choice is
AshJsonApi's. It is in use and documented, and a client of an application that moves from Ash has little to
change. `filter[field]=a,b` meant either of two values and now means one, so a value may contain a comma;
`filter[field][in][]=` takes several. An error has a `code`, and `errors:` maps an application's own. Here and
in MCP it is given the scope too: the same refusal is a 401 to a caller whose session ended and a 403 to others.

An OpenAPI component takes a name like `GetTicket` for `get_ticket`. Other spellings,
including doubled underscores and names ending in `?`, get a separate `op.` prefix and
escaped punctuation. That gives up a uniform style for generated names. Two operations
must never silently describe each other's answers.

Match decoded path segments, and escape each literal segment when writing the
OpenAPI path. This gives up distinct routes for two spellings of the same URL.
Check UTF-8 in both the original segment and its once-decoded value. Reject invalid
route literals at compile time. Reject invalid request paths with a 400 even when no
route matches, since an error document can include the original path.
An object in a GET query keeps its name in Plug, as in `options[name]=Ada`.
Use OpenAPI's [deepObject](https://spec.openapis.org/oas/v3.1.0.html#style-examples)
with `explode: true` so clients send that name too. Prefer a JSON body for
structures more than one level deep. A path segment supplies one scalar.
Refuse an object or array there instead of documenting a call that cannot succeed.

A page cursor contains the sort values and the primary key. Base64 gives no
privacy. A list route or tool must publish those fields, including a read's
default order. JSON:API already publishes the key as `id`. This costs the
ability to order by a private value, and keeps a single readable cursor format
without a secret, server state or a second query for the boundary row.

*Given up.* Choosing the format separately from the word. Relationships and `include`, which AshJsonApi has:
until then `include` is refused rather than ignored. Filters other than equality and `in`. Offset pages.

### D54. Insert or update is a create that says which row it means

An upsert written by hand skips the schema's rule: the update half changes a row nobody asked about. So a
`create` takes `conflict:`, a `unique` or the primary key, and `replace:`, the fields to update. The rule and the
tenant are in the `WHERE` of `ON CONFLICT DO UPDATE`, and the row is checked again as it became,
as any new row is.
A caller who may not write the row that is there gets `:not_allowed`.

`conflict:` without `replace:` keeps the row. The same rule holds, so an answer never tells of a row the caller
could not have written. Nothing changed, so there is no event.

It must name a declared `unique`. The database would refuse anything else, but only when the operation runs, and
the tenant would be easy to forget.

*Given up.* Telling the caller whether the row is new (partly recovered in D71), and many rows in one call. Expressions over the row that
is there came with D55.

### D55. A create may read both rows, and a write asks only what it does not know

`replace:` takes `field: expression`, where a bare name is the row that is there, as in every other write, and
`new.name` the row that would have been added. `where:` reads both and says when to replace. When it does not
hold the answer is the row as it is, as without `replace:`: "keep the code if there is one" is an ordinary
outcome, and an error would undo the transaction around it. A limit that must refuse is `ensure:`, which holds for
the first row as well. `new.` is read nowhere else, so a relationship cannot be called `new` in an expression.

Counters were kept by hand because a create took three statements: the insert, its rule, and the row read back.
Rules such as `scope.internal?` never look at the row. The compiler already folds them, so a write now uses that
answer, and the row its statement returned, in place of asking again. A lone insert
then needs no transaction. A masked or refused read is folded in the same way. D77 covers the case where
both rules look at the row.

A create takes a key of several columns, since a counter's usually has. Other writes still take one value to name
their row.

*Given up.* A row as an `AFTER` trigger left it: when nothing is read again, the caller gets what the statement
returned. Naming a relationship `new`.

### D56. One HTTP API may serve several domains, and a list limits its items

`base ..., domain:` or `domain:` on a line of its own names the domain, as `tool ..., domain:` already does in
MCP. An application has one public API and one OpenAPI document, while its domains follow its data. Without it
each domain needed a module of its own and the application merged the documents.

`items: [max_length: 400]` holds each item of a list to the constraints a single value takes. `max_length:` beside it
is still about the list. An error names the first item that does not fit, since a list may hold thousands. The limit
is in the published schema, where an agent reads it before it calls.

*Given up.* Two operations of one name in an API: an OpenAPI `operationId` is unique, so one of them needs another
name. `required:` for an item, which would only say that nil is not one.

### D57. An operation may commit in steps

`transaction: false` on a `defoperation` runs its body without the domain's transaction. D36 left it out because
such work can be a plain function. A plain function cannot be a tool or a route, though, and some operations that
agents call must commit in steps. In one application, restoring a record first finishes other work in transactions
of its own, retries when more has arrived, and tells listeners only after the commit. Around it, one outer transaction
would hold every lock to the end and announce what might still be undone.

Only a `defoperation` without `on:` takes it: a write on a row promises to undo itself when it fails. `true` is
refused, since it would say nothing. The event is delivered when the body returns, or with the caller's transaction
when there is one.

A second spelling for a typed function would buy little. Six functions in one
application checked a caller, cast arguments by hand and ran a statement. Writing them as
`defoperation` with `transaction: false` saved nine lines across the six and checked their
results too. There are two differences to account for. A gate needs its caller facts
even for a denial, and a domain with listeners announces the operation. Keep a plain
function when those promises are unwelcome.

*Given up.* The promise that an error undoes the body's writes. The option is there to be seen where it is not kept.

### D58. An argument can be null on purpose, and can be an object

`null: true` on an argument of a `defoperation` tells a value that was sent as null from one that was left out: the
first clears something, and the second is not a key of `args`. An agent changing the name of an address must be able to
drop its description, and must not drop it by leaving it out. For an ordinary argument, an explicit null is nil even when omission supplies a default.

`{:map, [prefix: [type: :string, required: true], note: :string]}` is an argument with fields of its own. It
was the form of a result only, and an argument of type `:map` told an agent nothing about what to put in it. A field
the object does not have is refused, as an unknown argument of a tool is.

So a published input says null only where it means something: there, and in a field that an update may clear. Every
optional input used to say it, which taught an agent to send nulls that did nothing.

`{:one_of, [:private, :public]}`, also a result's form until now, gives the body an atom for the name that was sent.

A result field keeps its keyword options through verification, the manifest and
`mix roost.rules`. The listing can show the same form the author writes. This gives
up a separate internal tag for the field and keeps one check for a missing or null value.

All three are for a `defoperation`, whose body can ask what it was given. An expression reads `arg.name` and has no word for
"left out".

*Given up.* An error that says which item of a list was wrong when the items are objects; it names the field.

### D59. A read may answer to a rule of its own

`read :reachable, Address, ability: :start_thread` takes the rows that `permit :start_thread` allows, in place of
those `:read` allows. Everything else is a read as before: the tenant, `forbid`, masks, pages and `where:`.

*Why.* An address has two audiences: its owner reads it, and somebody else may learn that they can write to it.
With one rule for reading, both had to be in `:read`. That was tried in an application: a check
that asked "can the caller read it?" to mean "is it theirs?" then said yes to somebody else's address.
A caller's filter could not say it either. It follows `account.status` only where the caller may
read accounts, and a rule follows it always. So the application asked in a trusted scope, which checks nothing.

- The rule stands alone. A row it allows is returned even where `:read` does not, or the second audience
  would need the first one's rule again.
- Only the row itself answers to it. What a filter, derive or load follows from there passes its own `:read`.
- The declaration names it, and no option of a call can. A domain passes its callers' options on.
- It may be the ability of a write, and then lists the rows that rule allows. The write's `where:` is not
  part of a rule, so say it again.

*Given up.* Columns for each audience. A read returns every column that no `hide` masks, so a route, a tool or a
`returns:` picks the fields, or `hide` says who sees them. And `Roost.query/3` stays under `:read`, as does
`load/3`, which leaves a row that only the other rule allows as it was: name the loads in the read itself.

### D60. A fact of the scope may be asked for when it is read

`fact active?(scope), do: ...` in the scope's module declares a fact that a rule reads as `scope.active?`. It is asked
for when a rule or a gate first reads it, once in a call.

*Why.* A scope held plain values, so everything any rule might read had to be known before the first one ran. An
application whose callers have sessions and grants paid two queries for that in each call, also in a lookup that lets
everybody in. Ash asks when a policy gets to the check.

- It is a function and not a value in the struct. A field holding a function that nobody has called is true in `if`, so code
  that took it for the answer would let everyone in. A fact has no field: reading one raises, and the compiler warns.
- The answer is kept for the scope it was asked of, and until the outermost call ends. A page may keep its scope for
  hours, and must not keep what was true of its session when it opened.
- The rules of an ability are tried in the order they are written, but those that read a `fact` come last: often a field
  settles the answer. That includes a fact read through a predicate of the parent row or through the value being
  summed. The answer is the same in any order.
- `Roost.Scope.once/1` makes several calls one, as a surface does for a request: a list of tools asks the gates of all of
  them. Use `once(scope, fun)` when evaluating gates directly. It sets the clock before
  asking for facts, just as calling the operation does. Otherwise a slow gate and
  the query it guards can get different seconds and ask for the same fact twice.
- A handler or callback after commit starts fresh. For instance, a session that allowed the
  write could have been revoked by it. Delivery can pay for another check. It must not inherit
  an old answer just because the same process runs both.

*Given up.* Facts of the actor that are asked for (`actor.active?`): the actor is any struct of the application's. A
process that a body starts asks for itself. And a body that waits for long goes on with the answer from its start, as with a
value; it has to ask its own way.

### D61. The condition of `exists` can look at the row itself

`parent(...)` in the condition of `exists` or of an aggregate is about the row whose related rows they are:
`permit :read, exists(members, user_id == actor.id and parent(seq) <= last_seq)`.

*Why.* A participant who left a conversation sees its messages up to then. That compares a column of the
related row with one of the row, and could not be said, so an application decided who reads a message in
Elixir. Goal 6: it is one word for a comparison every SQL author would write. Goal 7: both databases have correlated subqueries.

- It is a call and not `parent.seq`, because a tree has a relationship called `parent`. Ash spells it the same.
- It takes any expression, not only a column. The compiler reads the row of a write from a subquery already, joins and all, so
  this cost no second way of doing it.
- A derived field means the same wherever it is read, so `parent()` in one that is not inside an `exists` of its own does not
  compile, also when every use of it would be inside one.
- What is hidden from a caller is nil in `parent()` too, in a filter. A rule reads it, as it reads everything.

*Given up.* An aggregate with such a condition cannot share a grouped scan. It runs once for each row (D41), so a long
unpaged list with one is slower. An `exists` with one is a join to PostgreSQL, as any other.

### D62. A read can answer with less than rows

`only:` in the call of a read asks for `:count`, `:any?`, one field or a list of fields. It is about the rows the read would
give, with the same rule, `where:`, `limit:`, offset and masks.

*Why.* A read gave whole rows, so an application that wanted a number, a yes or no or a column left it for Ecto: 66 of
the 215 places where one application called its Repo itself. Under `Roost.query/3` that is still safe, but from a plain schema
the rule has to be written again, and there it was forgotten.

- It is an option of the call and not of the declaration. Who may read which rows does not change with what is wanted of them, and
  one read answers all of it. A tool or a route keeps its declared shape.
- `:count` is always the number of rows. A field of that name is `[:count]`, for a list of fields gives maps.
- One field gives its values, a list gives maps and not structs, so nobody mistakes a part of a row for the row.
- These answers skip default loads and refuse `load:` or `page:` beside them. A count or a yes or no
  skips the default sort and refuses an explicit one. Even with a limit, the order can change which rows
  fit but never how many. Choosing fields keeps the order.

*Given up.* Sums and groups over a whole list, which stay Ecto around `Roost.query/3`, and `only:` in a `Roost.Query`: a nested load
gives rows to hang on their parent.

### D63. A read can lock what it gives

`lock: true` in the call of a read locks its rows until the transaction ends, and `lock: :skip_locked` passes over rows that
somebody has.

*Why.* A guarded write needs no lock. But work that reads a row, thinks, and then writes does, and `lock:` was an option of
`Roost.query/3` alone, so 17 places of one application left a declared read for it, most of them for one row by its key.

- It takes a word and not SQL. `Roost.query/3` still takes any string, for the rarer locks.
- Outside of a transaction it raises, and on SQLite, which locks no rows. There it would look right and hold nothing.
- As in `Roost.query/3` (D24), what a rule or a filter follows becomes `EXISTS`, so only the row itself is locked. An order or a
  field that needs a join raises.
- Loads are further statements on rows that are not locked, so a declared `load:` is left out and one in the call raises.

*Given up.* Locking the rows a load follows.

### D64. One way to ask about a permission

`can?/3` and `load: [can: ...]` stay. `readable?/3`, `eligibility/4` and `transitions/2` are gone (they were D47 and part of D14).

*Why.* Neither an application of 269 operations nor Helpdesk's own code called them. `get_ticket(scope, id, only: :id)` answers the
first since D62, and the manifest has the third.

*Given up.* `eligibility/4` said whether a write whose `where:` reads arguments would be allowed with these arguments, without running
it. Nothing says that now: run the write and handle its answer. If a screen has to know while somebody is
typing, it is worth having again.

### D65. A create sets fields too

`set:` on a `create` gives the new row constants, facts of the caller, arguments and the time.

*Why.* A create had only its input. The owner of a row was therefore accepted from the caller and a wrong one refused by the
rule, or put by a `validate:` function that did nothing else. An update already says such a thing in its declaration, where the
manifest and a reader see it.

- It is the option of an update with the same checks. There is no row yet, so a field in it is refused when the module compiles.
- It is applied after `validate:`, as in an update, and a field that a function writes too raises. A form's changeset does
  not hold it.
- The constraints of a field are about input, and are not asked of `set:`, as in an update.
- A field in `set:` counts as given: `conflict:` and `replace:` may name it. A met row takes the `updated_at` of the new
  row, so one that `set:` gives is taken as well. The model had the clock there, which was the same thing until now.

*Given up.* A `validate:` that looks at what `set:` gives. The two stand in one declaration, so the function can know.

### D66. Text can be searched

`contains(text, part)` is a condition, and `lower(text)` a value.

*Why.* An application searched its contacts and its directory by a piece of a name. The rule language had no word for it, so both
places left a declared read for a fragment of SQL that only PostgreSQL runs. A filter, a derive and a rule can say it now.

- `contains` is exact on both databases. `LIKE` is not: it takes `%` and `_` for wildcards and ignores case on SQLite. Each
  database's own search has a name that the other lacks, so the SQL compares the text with what is left when the part is taken out.
- Ignoring case is a word of its own, because there the databases differ: `lower` is A to Z on SQLite, and the letters
  of the locale on PostgreSQL. Hidden in `contains` nobody would see that.
- `lower` is never computed in Elixir, also not of a value that is known. Elixir lowers every alphabet, so one side would
  be lowered by other rules than the other, and "Élan" not found by "Élan". So a gate and `set:` of a create refuse it.

*Given up.* `starts_with`, patterns and ranked search. The start of a word is `contains(" " <> name, " " <> arg.text)`; the rest is
Ecto around `Roost.query/3`, which is also where an index can help.

### D67. The example runs on SQLite

Helpdesk runs on SQLite, and on PostgreSQL with `ROOST_PG=1`. Its tests run on both.

*Why.* A newcomer should need no server to try it. Only one line asked for PostgreSQL: `assign_ticket` read the representative with
`lock: true` (D63). It now begins with a write to that row, `hold_representative`. PostgreSQL locks a row that is written, and
SQLite has one writer at a time, so the count that follows is right on both. A test makes eight assignments at once for one free place.

- The Repo asks for immediate transactions on SQLite. One that reads first and writes later would otherwise fail when somebody
  wrote in between.

*Given up.* An inactive representative is `:not_allowed` and no longer `:not_found`, holding needs a permit of its own, and each
assignment touches `updated_at`. The example no longer shows `lock:`; the tutorial does, as a form for PostgreSQL.

### D68. One operation from declaration to call

A declaration makes one `Roost.Operation`, indexed by name. Its generated function, the manifest,
the explanation of a refusal and the checks after compilation all use it.

*Why.* A read kept its condition twice. A transition validated as both a transition and an update.
A custom write had a separate path even for the checks it shared with a declared one. One checked
description lets these paths meet. The function keeps its source line, and an ordinary clause of
either arity that could intercept a call is refused.

*Given up.* A separate representation for each spelling. A transition is an update with its
state change recorded, and a custom write adds a body to the same target and precondition.
The public description stays in the manifest so callers need not depend on this layout.
A body is indicated once, by `custom.run`. The manifest also says which bodies start a
transaction, which reads have a limit and which arguments accept a blank as a value.
A surface can tell whether a default supplies a required input without guessing from its type.

We tried ten calls on both databases, as an administrator, an agent and a viewer.
A page, lookup, count, create, validation error, update, transition on a list, both
kinds of delete and an escalation with a body kept their answer shapes, permissions
and events. D77 later saved a statement on each permitted create in that trial.
Keep the distinctions that showed up in those answers.
A page has a cursor, a lookup can miss and a count has no fields. A soft delete can
return a row or a visibility marker. A hard delete can only acknowledge the key.
In a body the target already carries the precondition, so `Roost.delete(target)`
is enough unless the body adds another condition.
The form, HTTP request and tool call can all supply the same arguments (D69).

### D69. A read can take the same input as a write

A read declares `args:` and uses them in `where:`. It takes the parameters between the key, if any,
and the options. A read with inputs (a key, arguments or both) gives a tagged answer. An ordinary
list needs no validation and still gives the list itself.

*Why.* A contact search had to splice a value into a filter in a function. To serve the function
also needed a custom operation, its input, the result shape and paging. A named read already
knows the result, how to page it and how to protect its fields. The same argument supplies a
form, an HTTP filter, a tool input and an explanation. Both databases run the existing checker
and SQL for a scoped condition. An argument can reuse a field's Ecto type directly. The manifest
describes an enum by its choices, wherever it appears in an array or map. The storage codes
stay with Ecto. A nested object gives the same list of named inputs as an operation. A package
can walk that list without knowing how Roost casts the input.

*Given up.* Inferring whether keywords mean arguments or read options. Even if every argument has
a default, pass an input map (possibly `%{}`) or a keyword list of argument names. The scope of
`arg.` ends at the declared filter. Use a derived field's own arguments for a calculation. A field
filter and a named argument cannot share a wire name. Enum choices must survive the trip through
a form and JSON. This rules out blank names, `nil`, `true`, `false` and some storage mappings.
With `[queued: "sent", sent: "S"]`, Ecto tries the stored code first and casts `"sent"` to
`:queued`. Refuse the declaration instead of publishing a choice that selects the wrong value.

### D70. Compose Ecto around the named read

A list read can return its source with `only: :query`. It and `Roost.query/3` now use the same
builder and the same subquery. The kernel handles an offset without a limit on both databases.
SQLite requires a limit there, so it uses the largest signed 64-bit row count.

*Why.* A grouped report about search results should own just the grouping. Repeating the
read's filter in the report could lose its validation, its audience or a condition. Returning
the inner query would let an outer `or_where` bring back excluded rows and unmasked columns.

*Given up.* Running loads in Elixir, preloading relationships, locking or paging in this mode.
Ask for SQL derives explicitly. An inner order can choose a limited or offset subset. The
outer query owns presentation order. Scope facts and inputs belong to the call that built the
query, so build it again for another caller.

### D71. Tell a write from a kept row

A create with `conflict:` that can leave the row alone can ask for `returns: :outcome`.
Inside the usual `{:ok, value}`, the value is `{:written, row}` or `{:kept, row}`.
An insert and a replacement both write a row. Without `replace:` a write
proves insertion. With `replace:` the declaration must give a `where:`.
The row is exactly what the create would otherwise give, including masks and
`Roost.NotVisible`. A refusal gives neither tag. A caller allowed to write can
learn that the row already existed even when it is hidden. Omitting the tag alone
cannot promise privacy. The returned id or a refusal may still reveal a conflict.
For a private signup, choose one acknowledgement in the application and decide
what to reveal on both paths.

*Why.* An invitation adds a contact unless one exists. An import can be retried.
Reading first to decide what happened duplicates the unique key and needs a lock.
The conflict statement already tells us whether it wrote a row, to decide whether
to send an event. The tag uses the same fact. As with any write, an enclosing
transaction can still roll back. A lock protecting a larger change may still be needed.

We tried claiming a job in one application. Its unique key names
what triggered it. A new claim and taking over an expired lease both let
the worker proceed. In the latter case the update increments the attempt
number, which stops the old worker. A busy or finished job gives `:kept`.

The HTTP API and tools publish the same two tags. A resource POST gets 201
when the result proves insertion and 200 when the row may already exist.
Mark the visibility of a hidden row separately. A retry can keep a hidden row.

*Given up.* Telling an insert from a replacement would need another read or
an adapter-specific trick. A kept row needs the lookup described in D55. In
the job trial a winning claim still took one statement on the runs table. A
loser took two. Keep the direct Ecto statement when a loser needs only
`:taken`. A contact retry under a lock the application already holds can also
be cheaper with a read first.

### D72. One form for the input to one operation

An import takes ticket fields and a source id. The form used to show only field
errors, and the call itself stopped at an invalid argument. Report both together.
The two casts stay separate. Only the field changeset can reach a write.

*Why.* Phoenix already reads form inputs from changes and then parameters. Merge
the validation metadata and errors, and put argument defaults in the parameters.
Copy only the declared arguments. A second cast retains even inputs it does not
use and could restore a token the changeset function discarded. The data remains
a schema struct, so Phoenix can name the form and Ecto still redacts sensitive
fields. A preview and a submission run the same callbacks on the same inputs.
For updates both give the form fresh schema defaults in place of the markers
used inside the callback.

*Given up.* Stopping at the first bad argument. A field callback can run on
invalid input, just as it can on a form preview. Keep it free of side effects.
Arguments alongside fields are form parameters, never extra keys in a struct.
A form over arguments alone remains an ordinary schemaless changeset.

Keep the two changesets until a declared write returns. If the database reports a
constraint violation, the form gets its errors on the original inputs. Reconstructing
input from SQL assignments lost the arguments and could show a query expression as a
field value. Rebuilding it from parameters would run the application's callbacks twice.
Keep nested changesets from a failed insert too, since an embed can gain an error
inside `prepare_changes`.

Keep the argument names found while checking an operation's expressions.
The form and the call use the same changeset to check those values after
the application's validator runs. A validator can change a number that fit
in SQL into one that does not. A body can still take a larger number if it
never goes into an expression. This costs a list of names on the operation
and keeps SQL limits out of ordinary Elixir arguments.

### D73. Read a manifest entry for one operation

A domain has an index of its checked operations (D68). The complete manifest and
`Roost.Manifest.operation!/2` project the same entries from it. An API fixes its own
paths and methods at compile time and resolves the operations for that method.
An MCP server indexes the tools it offers by their string names. Both check the
selected declaration against the current domain before running it. Page checks
look up only the fields in question.

*Why.* On a local run of [the Helpdesk benchmark](../bench/dispatch.exs), rejecting
an empty search took about 31 microseconds for HTTP and 47 for MCP. Reading individual
entries brought both to about 6. These are request setup and input validation times,
with no SQL, network or server throughput in the measurement.

*Given up.* A cache of compiled contracts. An application may recompile a schema
or domain independently of its routes. A declaration that no longer describes
the inputs or outputs must fail before a write. The full listing still does work
proportional to what it describes.

### D74. Give Ecto and the domain one commit

`Domain.transact` delegates to `Repo.transact`, including its arity-one functions and
`Ecto.Multi` results. A Repo can opt in with `use Roost.Transaction` after `use Ecto.Repo`.
It wraps Ecto's existing transaction entry point and adds `Repo.after_commit/1` for
small callbacks such as waking a process. Work is scoped to a process, Repo module
and dynamic Repo instance. A nested success contributes its work to its caller.
The outermost commit releases it. Rollback, throw, exit and exception discard it.
A transactional operation captures its queue before entering the body. Switching
instances for an independent call is fine. Restore the instance before returning
from a body or deferred changeset callback. Otherwise the operation raises even
without listeners. Ecto accepts a name or a pid for one instance, so Roost identifies
the queue by pid. Each handler and callback runs with that pid selected.
Changing it inside one callback cannot redirect the next. If that Repo
stops, a query in the handler can fail
instead of silently reaching the new owner of its registered name.

*Why.* One application had its own queue, a transaction override, and four
domains wiring the queue back to Roost. The same commit decides when a subscriber
may see the write and when a waiter may wake. On SQLite and PostgreSQL an Ecto
transaction owns that decision. Roost needs no language for workflows.

*Given up.* The application must use the domain or wrap the Repo to get events.
A separate domain hook would ask the application to rebuild the queue and
guarantee exactly-once delivery after commit. Put the Repo integration after an
existing `transact/2` override and let it own `after_commit/1`. A callback
cannot be promised in an unobserved transaction, so requesting one raises. Delivery
is in memory and a failure is logged. Insert a job in the transaction for durable work.

### D75. An agent in the application can use a tool without HTTP

An application lists operations and fields with `tool`. It passes its own scope to
`tools/1` and `call_tool/3`. When it also provides a way to get the scope from a
connection, the same module serves MCP over HTTP. Plug is optional.

Both HTTP packages take ordinary functions for the work a request needs. A
Phoenix application that already has the scope in the connection can say
`scope: fn conn -> conn.assigns.current_scope end`. These expressions run at
request time. Keeping them in module attributes would require a public
function just so the compiler could store a reference to it.

*Why.* A local assistant needs an input schema, a short list of choices and a way
to run the chosen operation. The MCP package already derives all three. Helpdesk
can give an assistant just the search, with a smaller page and fewer fields than
the web client gets. Both calls check the caller's scope.

Describe the complete fields of a returned row and the acknowledgement of
an invisible write as separate alternatives in the output schema. Otherwise
a real column named `visible` inherits the marker's boolean type. Refuse a
projection that could give exactly the same answer as a marker, such as
`[:id, :visible]` with a boolean field. A custom delete can acknowledge a
deletion only when it returns the schema it writes. Both markers must already
carry the schema's exact key, including every part of a composite key. A declared
hard delete has only one possible success, so `tool :purge_ticket` needs no
choice of fields. A tool can project one row or a flat list. For nested
results the application chooses which fields to include in an explicit map.

*Given up.* A separate package for model clients. Each application translates a
tool description for the client it uses and owns the conversation, approvals,
credentials and costs. The domain knows nothing about those choices.

### D76. A read and a write can return the same card

Use `load:` on a create, update, transition or soft delete. The returned rows and
the event's result use the same scoped read. The raw rows of the event stay as the
statement returned them. A filter still answers with a count. On a read, a surface
can ask for extra derives. A derive loaded with specific arguments can be
shown, but its default value cannot be used to filter or sort that page.

On a write the surface projects the answer it gets. A second read could fail
after commit and invite the caller to retry a successful write. A route or tool
that publishes a derived field checks for it in the write's `load:` at compile
time. This also holds for a `defoperation` returning a row or a flat list of
rows. Check its `load:` against the result schema. Check the body's answer
before loading, then load it before announcing. A missing calculation would
otherwise look like a real null in both JSON and an agent's tool result.

*Why.* Helpdesk had an operation that repeated the subject constraints, called the
create and loaded two fields. It could announce both calls. The read and create now
share one list and opening a ticket is one operation. A game invitation had a
similar follow-up read to load both players. Asking for them in the create
keeps the read inside the transaction. Both paths take six statements
besides the transaction itself. Both check who can see
each player's email. With the declaration every caller gets the same result
and a failed load undoes the insert.

*Given up.* A write that could answer from `RETURNING` alone needs a transaction
and a scoped read when it asks for loads. A load can fail and undo the write.
Relationships still take their usual preload queries. A custom operation's
load is a scoped read even if the body already fetched those fields. Closing
a case after reading an agent changes the agent's open case count. Refresh
the declared fields together so that dependent labels use that same count.
To keep a value the body computed with per-call arguments, return it in a
typed map. The body must authorize its own rows. As with
`load/3`, a row missing from the scoped read stays as supplied. Markers and
deletion acknowledgements keep their places in lists. With `transaction: false`
a load failure cannot undo work the body has already committed.

### D77. Check a create and read its result together

To add a contact, both the write and the read may need to look at its owner.
When Roost checks the written row or looks up a row it kept, the same query
can answer both questions. The write rule goes in `WHERE`. The read rule is
a boolean in `SELECT`, just as for `can:`. A missing row refuses the write.
A false answer lets the write stand and gives the caller `Roost.NotVisible`.
If the scope alone refuses the write, skip the read rule and all its facts.

*Given up.* The check can fetch more than an existence test. It saves a trip
when the scope decides which fields to hide. A mask that needs the row can
still require a separate read. When the read depends on the row, ask for mask
facts only after the check finds a row the caller can see.

Keep this shortcut for plain results. Every `load:` uses the ordinary scoped
read. Preloading relationships directly onto a checked parent saved one
statement in the invitation example. It needed another way to apply masks,
distinguish a fresh parent from `RETURNING` after a trigger and finish nested
calculations. One read path for all loads is worth that trip.
