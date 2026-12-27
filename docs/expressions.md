# What an expression may do

One expression language serves derived values, filters, sorts, rules and writes. Roost checks each
expression before it builds SQL, so a declaration that compiles means the same on SQLite and
PostgreSQL. This page says which types may meet and which results may decide something. The meaning of
missing values is in [ARCHITECTURE.md](../ARCHITECTURE.md#two-valued-logic).

Import `Roost.Expr` for `expr/1` in ordinary Elixir code. To see how a rule groups its
conditions, use `Roost.Expr.format/1`. For instance, `(status == :open) in [true]`
needs those parentheses because Elixir binds `in` more tightly than `==`.

```elixir
# On a representative: both fields are counts
derive :percent_open, :float, coalesce(open_tickets / total_tickets * 100, 0)

# On a product: reviews.rating is a float
derive :average_rating, :float, avg(reviews.rating)
derive :recommended?, :boolean, average_rating >= 4
```

Both numbers are floats, and any read can load them. A page can sort by `percent_open`. It cannot sort by
`average_rating`: adding floats in a different order can change the last digits, and a row could then
appear on two pages.

## Inputs to a filter

```elixir
read :search_tickets, Ticket,
  args: [text: [type: :string, required: true], since: :utc_datetime],
  where: contains(lower(subject), lower(arg.text)) and (is_nil(arg.since) or inserted_at >= arg.since)
```

The declared `where:` reads cast inputs with `arg.name`. An optional argument without a default
is missing when omitted. The example asks for all dates in that case. A comparison with a missing
date alone would match no rows. A caller can supply additional conditions, but those conditions,
the sort and any loads do not inherit the read's arguments. A derive has its own `args:`.
Both check argument defaults at compile time. For an integer write `default: 10`.
Omitting it supplies `10`, while passing `nil` explicitly leaves a missing value.

Take an enum from the schema when the input has the same choices as a field. With
`args: [levels: {:array, Ticket.__schema__(:type, :priority)}]`, a read can ask
`where: priority in arg.levels`. The form casts the names to atoms and the generated input
schema lists the allowed names, even if the database stores integers. Use nonblank names other
than `nil`, `true` or `false`. A stored code cannot be the name of a different choice.

## A condition on a replacement

```elixir
create :record_best, Score,
  accept: [:user_id, :points],
  conflict: [:user_id],
  replace: [:points],
  where: points < new.points,
  returns: :outcome
```

In a create's `where:` and `replace:`, a bare name reads the existing row.
`new.points` reads the proposed score. The first score inserts a row without
testing the condition. A higher score replaces it. Both give `:written`.
A tie or a lower score leaves it alone and gives `:kept`. Use `ensure:` to
reject a result, including the first one.

## Numbers

1. `+`, `-` and `*` on two integers give an integer. If either side is a float, both become floats.
   Comparisons (except on [keys](#which-types-may-meet)) and branches do the same, so
   `coalesce(percent_open, 0)` can supply `0.0`.
2. `/` gives a float: `5 / 2` is `2.5`. A missing side, or a divisor of zero, gives `nil`.

The field a value is stored in never changes how it is computed. There is no integer division and no
decimal arithmetic.

**Zero can make a negated guard pass.** When `cost` is zero, `n / cost == 1` and `n / cost != 1` are both
false, so `not (n / cost == 1)` is true. Use `!=` when the quotient must exist and differ from one.

## Which results may decide something?

A `sum` or `avg` over floats or decimals is **order-sensitive**. So is everything computed from one,
including a boolean, a null test and a skipped branch.

| Value | Load | Unpaged filter or sort | Rules and writes | Page filter or key |
|---|---|---|---|---|
| Stored float, row arithmetic, ratio of counts | Yes | Yes | Yes | Yes |
| `count`, `count_distinct`, integer `sum` or `avg`, non-decimal `min` and `max` | Yes | Yes | Yes | Yes |
| Float `sum` or `avg`, decimal `avg`, or a result computed from one | Yes | Yes | No | No |
| Decimal `sum`, `min` and `max` | Yes | No | No | No |
| Derived field computed in Elixir (`from:`, `with:`) | After the read | No | No | No |

The other rules on this page still apply. `set:` reads only the row being written, so it takes no aggregate. In a `create` there is no
row yet, and it reads the caller, `arg.` and `now()`.

- **Reports.** `where: recommended?` and `order_by: [desc: :average_rating]` work on an ordinary read. Rounding
  can change which rows qualify and their rank.
- **Rules and writes.** Order-sensitive values are refused in permits, forbids, masks, gates, write targets,
  `where:`, `set:` and `ensure:`.
- **Pages.** Every filter and sort of a paged read is checked before page one. Showing either product field on
  a page sorted by id is fine. JSON:API lists always page, and use the manifest's `order_sensitive?` flag.

**What is not promised.** A calculation can round differently on the two databases, also in a permission.
Text order and out-of-range values follow the database. Repeatable integer sums and averages assume the
running total fits 64 bits. For an exact cutoff, store integer units and compare sums.

A page is stable while its rows, order, arguments and scope stay the same. Each page checks permission
again. A cursor contains the sort values and the primary key. List routes and tools check
that the caller may see these fields, including a read's default sort.
A column with Ecto's `load_in_query: false` can still be filtered on or selected
with `only:`. It cannot supply a cursor value because Ecto omits it from the row.

## Aggregates

- In a caller's read an aggregate covers the related rows the caller may read. In a rule it covers the
  tenant's rows, unmasked.
- One hidden value among them makes a value aggregate `nil`, also when that value is missing or repeats a
  visible one ([why](DECISIONS.md#d17-an-aggregate-over-a-masked-value-is-nil-not-partial)). `count` needs no value and still answers.
- `count_distinct` takes integers, ids, UUIDs and strings.
- An aggregate can read a column, or a SQL derived field that takes no arguments and uses only the related
  row's own unmasked columns, constants and scope facts.
- With nothing to aggregate, counts and `sum` are `0`; `min`, `max` and `avg` are `nil`.
- The condition of an aggregate or of `exists` is about the related row. `parent(...)` in it is about the row they
  belong to, and takes any expression over that row: `exists(members, user_id == actor.id and parent(seq) <= last_seq)`.
  In a condition within a condition it is one step out, and `parent(parent(...))` two. `parent.name`, with a dot,
  is a relationship called `parent`.

## Text

- `contains(subject, arg.text)` says whether a text holds another, letter for letter. `%` and `_` are ordinary letters, and
  the empty text is in every text. With a missing side it is false, and its `not` true, as in a comparison.
- `lower(name)` is the database's own. PostgreSQL lowers the letters of its locale, SQLite only A to Z. Put it on both sides:
  `contains(lower(name), lower(arg.text))` finds "Ada" by "ada" on both databases, and an exact match always. "Élan" by "élan" depends on the database.
- The start of a word is `contains(" " <> lower(name), " " <> lower(arg.text))`.
- Both take strings and enums whose members are stored by their names.
- A gate takes neither, and `set:` of a `create` no `lower`: those are settled before the database is asked.
- A search reads every row that the rest of the condition leaves. No index helps it, so for a large table put a full text or
  trigram search in Ecto around `Roost.query/3`.

## Which types may meet?

Two values need the same kind unless the table says otherwise. *Branches* are the arms of `if`, `cond` and
`coalesce`. `in` compares as `==` does, so `1 in [1.0]` holds.

| Operands | `==`, `!=`, `in` | `<`, `<=`, `>`, `>=` | Arithmetic | Branches |
|---|---|---|---|---|
| `:integer` or `:id` | Either | Either | As above | Integer |
| Float with float or integer | As floats, except keys | As floats, except keys | Float | Float |
| Boolean | Same | No | No | Same |
| String | Same | Database collation | No | Same |
| Binary | Same bytes | No | No | Same |
| `Ecto.UUID`, v7 included | Same | Key order | No | Same |
| `Ecto.Enum` | Same enum, or a member atom | No | No | As equality |
| Atoms known only from the caller | Atom with atom | No | No | In memory |
| Date, whole-second time, UTC or naive datetime | Same kind | Same kind | No | Same kind |
| Decimal, `:binary_id`, `:time_usec`, maps, embeds, arrays, custom types | No | No | No | No |

`<>` joins strings, and an enum as its member name. `is_nil` can test any stored column, fact or expression.

**Keys stay exact.** A float is refused in a direct comparison with an id, a primary key, a tenant or an
association's key, because two large ids can round to the same float.

**Lists.** The right side of `in` is a written or spliced list, a fact that holds one, or an argument
declared `{:array, type}`. Its element type is checked even when it is empty. A `nil` fact matches nothing,
and so does a `nil` inside a fact's list. A `nil` in a written list is refused.

**Sorting.** Booleans and enums sort by their stored order. For a database-specific sort, compose Ecto around
the scoped query.

**UUID keys.** Use `use Roost.Schema, id: :uuid` for tables that Phoenix generated with `--binary-id`.

## Accept and reject

Here `n` and `cost` are integers, `ratio` is a float, `status` an enum, `day` a date, `at` a UTC instant and
`naive` a naive datetime.

| Accept | Reject | Why |
|---|---|---|
| `n in [1, 2.0]` | `n in [1, "2"]` | Every member is checked |
| `status == :open` | `status == "open"` | An enum takes a member atom |
| `if(n > 0, do: n, else: 0.5)` | `coalesce(n, "0")` | No text conversion |
| `derive :rate, :float, n / cost` | `derive :rate, :integer, n / cost` | `4 / 2` is a float too |
| `set: [ratio: n * 0.5]` | `set: [n: n * 0.5]` or `set: [n: "1"]` | No narrowing or parsing |
| `from: [1, 2], to: 3` on `n` | `from: ["1"], to: :done` | Every source and destination is checked |
| `day == ^today` for a `Date` | `not (day == n)`, `day == at`, `at == naive` | Different kinds |
| `permit :read, max(items.x) >= 1` for a float `x` | `permit :read, sum(items.x) >= 1` | The sum depends on order |

An explicit `set:` can clear a column of a type outside the table with `nil`; use `accept:` or a changeset to
write a value to one.

## When the check runs

Declarations are checked when the module compiles, with every branch. An expression built at run time is
checked where it is used, together with the scope facts and arguments it reads. In
`actor.admin or n == scope.limit` the right side is always checked, but `limit` is fetched only when the left
side does not settle the answer.

A condition must be boolean. An optional fact that is `nil` does not hold; a fact that is absent raises, and
so does a required fact that is `nil`.

Mistakes in code raise `ArgumentError` naming the declaration. Bad input does not: an argument out of range is
a field error, a malformed key is a miss, and a malformed JSON:API filter or cursor is a 400.

## Time

One UTC clock serves a whole call. Leave `scope.now` as `nil` for the current second, or set it. A scope struct
needs a `:now` field if any expression uses `now()` or `ago/2`.

- Two columns of different precision do not meet, not even in `coalesce(at_us, at)`. A known instant can meet
  either, exactly.
- `ago(3, :month)` takes any unit when the number is known before the query. When it comes from a column, the
  unit is weeks to seconds and the clock must have no fraction of a second.
- A value with a fraction is refused for a field that keeps whole seconds.

## What the database must hold

Roost trusts the schema. It cannot see a column whose real type or contents differ from the declared one:
values must be in range, years 0001 to 9999, UUIDs lowercase, text valid UTF-8 without NUL and compared by
case. Connect to PostgreSQL with the session time zone UTC. For a `citext` column, look up with Ecto around
the scoped query.
