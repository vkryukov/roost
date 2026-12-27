# Aggregates and speed

## In short

Index the child's foreign key, with the tenant first. For one row or a short page Roost looks up each parent's
children. For a longer list it groups the child table once and shares that scan between aggregates. A page that
filters or sorts by an aggregate may have to compute it for every parent first.

With 10,000 parents and 100,000 children, loading a count, a sum and a minimum took this long. These are warm
medians on one machine:

| | First page of 20 | All parents |
|---|---:|---:|
| PostgreSQL | 0.4 ms | 13 ms |
| SQLite | 0.2 ms | 32 ms |

The rest of this page is the experiment behind these numbers.

## The experiment

The original experiment used [the benchmark](../bench/aggregate.exs). The
benchmark captures the SQL actually executed by `Roost.all/4` and `Roost.can?/5`.
It checks the original and each alternative against the public call's full
answer, including row order, before timing that case.

## Fixture and query shapes

- Each distribution has 100,000 children, 10,000 generated parents, and seven
  parent fixtures for boundary cases. Uniform gives each generated parent about
  ten children. Skewed places 60,000 children under the first 100 parents,
  about 600 per hot parent and four per remaining generated parent. The parent
  sort key equals its ID. Both databases have a parent index on `(tenant_id,
  sort_key, id)` and a child index on `(tenant_id, parent_id)` and run `ANALYZE`.
- Reads load the billable count alone or count, sum and minimum together. The
  scoped child set includes only readable, billable rows in the tenant. A
  masked contributor makes the value aggregate `NULL` under D17. The ability
  checks use count and sum with trusted child rules, which include all billable
  rows in the tenant and read values unmasked.
- The alternatives use one scalar correlated subquery per aggregate, one fused
  grouped subquery for all requested aggregates, or one PostgreSQL lateral
  subquery per parent that computes all requested aggregates together. Fused
  grouping helps distinguish the cost of multiple child scans from the cost of
  grouping before matching parents.
- The checks include no contributors, all-NULL values, a masked NULL, a mix
  of visible and masked values, denied and filtered-out masked children, and a
  child from another tenant pointing at the same parent. An edge case returns
  scoped count two and NULL sum/minimum, while its trusted ability passes on
  three same-tenant rows with sum 15. Another case checks an allowed ability on
  a parent that the caller cannot read. A nulls-last sort checks the ordering
  of masked and empty results.

## Implemented plans (D41)

The benchmark ran before and again with both optimizations. Both runs
checked all 182 combinations of backend, distribution, case and SQL shape
against the public calls, including row order. Each run also checked the
fixed edge cases. The table compares the SQL captured from Roost itself.
Times are medians of 11 warm adapter calls in milliseconds, including decoding.
The first four rows use uniformly distributed children. The last page starts
with the busiest parents in the skewed fixture.

| Query | SQLite before | SQLite after | PostgreSQL before | PostgreSQL after |
|---|---:|---:|---:|---:|
| First 20 by parent key | 66.264 | 0.223 | 25.772 | 0.387 |
| First 20 by count | 70.714 | 26.284 | 25.928 | 10.187 |
| Full report | 76.818 | 31.677 | 30.165 | 13.090 |
| Ability on one ID | 41.502 | 0.052 | 0.103 | 0.086 |
| First 20 by parent key, skewed | 60.146 | 5.277 | 23.844 | 3.540 |

For `page_multi` each of three scalar subqueries looks up children by tenant
and parent. PostgreSQL shows 20 loops per child index scan. For the report
and the page ranked by count, the child table appears once instead of three
times. A different child filter or access mode still needs a separate group.
The grouped query can reuse a count in a filter, sort and result.

A broad count alone already took one scan. SQLite's uniform median rose from
24.492 to 25.872 ms and PostgreSQL's fell from 11.862 to 11.638 ms. There is
no demonstrated gain for that case. PostgreSQL already optimized single-key
reads. The largest improvement there is on pages.

### Deep offsets

The follow-up benchmark adds `page_offset` (20 parents after skipping 9,000)
for 196 combinations in total. With uniform data, PostgreSQL ran each correlated
subquery 9,020 times. Roost used one shared group and took 10.134 ms versus
42.680 ms for the scalar alternative. SQLite took 24.345 ms grouped versus
0.405 ms correlated. Its plan avoids probing skipped parents. The simpler shared
rule gives up that SQLite advantage. Prefer cursor pages for deep traversal.
The benchmark compares warm adapter medians over 11 executions. See the replay
instructions below for the alternative SQL and plan output.

D41 uses the same rules on both adapters. The offset plus limit cutoff of 101 allows
a 100-row page plus its lookahead. This experiment measures 20 rows and
does not establish an optimal cutoff. A missing child index can turn every
correlated lookup into a scan. Non-key filters can still cause Roost to group
a whole tenant. See [D41](DECISIONS.md#d41-choose-aggregate-sql-from-the-shape-of-the-read)
for the tradeoffs.

## Original experiment

The remaining results describe the initial compiler and hand-written alternatives.
Running the script today puts the implemented plans in the Roost column.

`page_count` and `page_multi` take the first 20 parents in parent-key order.
`page_cold` skips the first 100 parents before taking 20. `page_by_count` ranks
all parents by billable count, breaking ties by ID. The 1% and 25% filters
take the first 100 and 2,500 parents by sort key. `selective_repeat` starts
from the 1% filter and tests, sorts on and returns the same count. It returns
70 uniform and 100 skewed parents. `hot` and `cold` check IDs 1 and 501. A
report covers all 10,005 parents visible to the caller.

### SQLite 3.55.0

Median adapter wall time in milliseconds.

| Case | Uniform Roost | Uniform scalar | Uniform fused | Skewed Roost | Skewed scalar | Skewed fused |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `page_count` | 22.055 | 0.139 | 22.192 | 18.946 | 1.749 | 18.913 |
| `page_multi` | 67.381 | 0.225 | 24.030 | 62.953 | 5.234 | 24.496 |
| `page_cold` | 66.161 | 0.207 | 24.945 | 62.722 | 0.136 | 23.884 |
| `page_by_count` | 71.207 | 21.132 | 26.550 | 70.376 | 27.240 | 26.380 |
| `selective_1pct` | 68.608 | 0.630 | 25.472 | 68.313 | 28.464 | 26.377 |
| `selective_25pct` | 70.216 | 13.392 | 25.371 | 66.494 | 36.187 | 24.809 |
| `selective_repeat` | 70.551 | 0.657 | 26.399 | 70.331 | 37.727 | 26.761 |
| `one_hot` | 69.079 | 0.072 | 24.732 | 65.776 | 0.419 | 23.874 |
| `one_cold` | 69.689 | 0.074 | 25.033 | 65.528 | 0.127 | 23.727 |
| `ability_hot` | 42.071 | 0.051 | 21.460 | 38.112 | 0.254 | 19.180 |
| `ability_cold` | 42.030 | 0.078 | 21.286 | 39.919 | 0.092 | 20.538 |
| `report_count` | 24.947 | 23.580 | 24.898 | 23.693 | 22.913 | 23.722 |
| `report_multi` | 77.855 | 54.800 | 30.806 | 71.340 | 57.278 | 29.252 |

The Roost plan materializes three grouped results for a multi-aggregate
read, using the tenant prefix of the child index each time. It does this even
with a primary-key equality on the parent. The scalar plan uses the tenant
and parent ID on each child probe. For a parent-key page, the parent sort index
lets that plan reach the limit after 20 parents. The uniform count-only page
shows a large difference even with a single child scan in either SQL shape.
The multi-aggregate page takes 0.225 ms with scalar subqueries on uniform
data and 5.234 ms with skewed data because each hot parent has about 600
children. Skipping the hot parents brings it back to 0.136 ms. A 1% parent
filter on skewed data touches 60% of the children and fused grouping wins.

The broad count-only report runs in roughly 23–25 ms with each shape. Fusing
the three aggregates cuts the broader report from 77.855 to 30.806 ms on
uniform data and from 71.340 to 29.252 ms on skewed data.

### PostgreSQL 18.7

Median `EXPLAIN ANALYZE` server execution time in milliseconds. The replay
also emits adapter wall times.

| Case | Uniform Roost | Uniform scalar | Uniform fused | Uniform lateral | Skewed Roost | Skewed scalar | Skewed fused | Skewed lateral |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `page_count` | 9.466 | 0.045 | 9.407 | 0.048 | 9.377 | 1.405 | 9.513 | 1.366 |
| `page_multi` | 28.652 | 0.120 | 10.741 | 0.044 | 29.280 | 4.447 | 11.564 | 1.659 |
| `page_cold` | 29.478 | 0.102 | 10.918 | 0.051 | 28.728 | 0.085 | 11.265 | 0.046 |
| `page_by_count` | 28.441 | 17.821 | 11.278 | 19.164 | 28.750 | 23.436 | 10.921 | 22.147 |
| `selective_1pct` | 24.660 | 0.500 | 9.134 | 0.196 | 24.295 | 20.826 | 9.525 | 7.729 |
| `selective_25pct` | 26.100 | 12.547 | 9.698 | 4.617 | 25.507 | 28.152 | 9.589 | 9.893 |
| `selective_repeat` | 26.683 | 0.584 | 10.104 | 0.262 | 24.186 | 26.243 | 9.447 | 6.469 |
| `one_hot` | 0.015 | 0.017 | 0.009 | 0.008 | 0.295 | 0.197 | 0.106 | 0.073 |
| `one_cold` | 0.018 | 0.016 | 0.008 | 0.009 | 0.013 | 0.012 | 0.007 | 0.007 |
| `ability_hot` | 0.009 | 0.010 | 0.008 | 0.009 | 0.188 | 0.125 | 0.098 | 0.068 |
| `ability_cold` | 0.011 | 0.012 | 0.009 | 0.009 | 0.008 | 0.009 | 0.007 | 0.006 |
| `report_count` | 9.688 | 19.907 | 9.951 | 21.341 | 9.709 | 19.395 | 9.245 | 17.820 |
| `report_multi` | 29.711 | 58.404 | 11.975 | 24.143 | 28.218 | 50.882 | 11.041 | 22.229 |

On the uniform parent-key page with three aggregates, Roost scans the child
table three times before the top-N sort, with 1,954 shared buffer hits. The
fused grouped query scans it once, with 688 hits. The scalar and lateral plans
can use the parent sort index and perform 60 and 20 child-index searches,
respectively, with 720 and 242 hits. Ordering by count takes away that early
stop. The scalar plan computes count for all 10,005 parents and computes sum
and minimum for the winners. The lateral plan computes all three for every
parent. Fused grouping is fastest for that order on both distributions.

For a single ID, PostgreSQL pushes the equality into each Roost group and
probes the child index on both keys. A skewed read of ID 1 still touches its
600 children three times. Fusion reduces that to one pass and lowers server
time from 0.295 ms to 0.106 ms grouped or 0.073 ms lateral. The lighter
single-ID reads and abilities have less than 0.020 ms of server time in every
shape. The PostgreSQL and SQLite plans differ most on these key lookups.

In `selective_repeat`, Roost shares one grouped count across the three uses
and still scans separately for sum and minimum. PostgreSQL's scalar form runs
one count probe for the filter on each of the 100 candidates and a second
count probe for every returned row. The sum and minimum make two more probes
per returned row. That is 310 child-index searches on uniform data and 400 on
skewed data, versus 100 lateral searches in either distribution. For the
broad report with three aggregates, scalar uses 30,015 searches and lateral
uses 10,005. The fused grouped plan still scans the child table once and
reduces server time by about 2.5× relative to Roost in both profiles.

## Implications

The first candidates are parent-key pages and SQLite single-ID reads and
abilities. Grouping remains competitive for broad count-only reports and
fits ordering by an aggregate when many parents contribute. Combining
aggregates over the same child row set is a separate optimization with a
measured benefit on both engines. Choosing a shape based only on a parent
percentage, or on the number of returned rows, misses child fan-out and
whether the aggregate itself is required for ordering or filtering.

### Comparing the original timings

The summary at the top uses the D41 rerun above. In the
original experiment the PostgreSQL uniform wall medians for Roost,
scalar and fused grouping were 27.355, 0.445 and 10.402 ms for `page_multi`,
and 31.781, 62.756 and 14.242 ms for `report_multi`. The PostgreSQL table
above isolates server execution. The benchmark uses ORDER BY and LIMIT 20,
not a cursor round trip. The alternative SQL uses literal fixture constants
where Roost binds parameters. Treat small differences with caution.

## Replay

From the project root with test dependencies installed and local PostgreSQL
running, use a fresh output directory. PostgreSQL uses `ROOST_PG_SOCKET_DIR`
(defaults to `/tmp`) and `ROOST_PG_USER` (defaults to `$USER`). The script runs
SQLite in memory and creates and drops its own PostgreSQL database. Pass
`--db sqlite` or `--db postgres` to run one backend.

```bash
mkdir -p /tmp/roost-aggregate-results
MIX_ENV=test mix run bench/aggregate.exs --db both --runs 11 \
  --plans /tmp/roost-aggregate-results/plans.txt \
  > /tmp/roost-aggregate-results/timings.tsv
```

Each timing is the median of 11 warm executions through the local Ecto SQL
adapter after two warmups, rotating shape order within a case. Wall time
includes driver work and row decoding. It excludes expression compilation,
fixture construction and `EXPLAIN`. PostgreSQL uses unnamed queries and also
reports median server execution time over five `EXPLAIN ANALYZE` runs with
buffers on and per-node timing off. The plan file contains the SQL, parameters
and median PostgreSQL plan, or SQLite `EXPLAIN QUERY PLAN` output, for each
case. Timings represent one local, warm, single-client fixture on arm64 macOS
with one populated tenant and a small set of deliberately cross-tenant rows.
Production latency, cold caches, multiple populated tenants, I/O under load,
other indexes and more complex child rules remain unmeasured.
