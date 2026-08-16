# BigQuery notes

Working notes on the environment, kept because cost and schema behaviour are
the parts of BigQuery that are not obvious from knowing SQL.

## Cost

Every query here scans the full `events_*` wildcard across 92 daily shards.
Observed cost per full-window scan: **949 MB processed, 950 MB billed**.

The sandbox free allowance is far above what this repo consumes, but the habit
matters more than the number. Two things worth doing every time:

1. **Read the validator before running.** The editor shows "This query will
   process X when run" in the top right, before you spend anything. If it
   surprises you, narrow `_TABLE_SUFFIX` first.
2. **Check actual bytes after.** The Job Information tab under the results grid
   gives the real figure, which can differ from the estimate.

BigQuery bills on **bytes scanned from the columns you reference**, not rows
returned. `LIMIT` does not reduce cost. Selecting fewer columns does.

## `_TABLE_SUFFIX`

The GA4 export writes one table per day, `events_YYYYMMDD`. The wildcard
`events_*` addresses all of them and `_TABLE_SUFFIX` filters which shards get
scanned:

```sql
WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
```

The filter is on the string suffix, not a date, so it must be quoted. Omitting
it scans every shard in the dataset.

## `UNNEST` on repeated fields

Two repeated structures matter here, and they need different treatment.

**`event_params`** is a repeated key/value record. Pull one key with a scalar
subquery, which keeps one row per event:

```sql
(SELECT value.int_value FROM UNNEST(event_params) WHERE key = 'ga_session_id')
```

The value lives in a typed field — `int_value`, `string_value`, `float_value`,
`double_value` — and reading the wrong one returns NULL silently rather than
erroring. `ga_session_id` is `int_value`; `source` and `medium` are
`string_value`.

**`items`** is a repeated record on purchase events. Cross-join it to get one
row per item, which multiplies the event rows:

```sql
FROM `...events_*`, UNNEST(items) AS item
```

That row multiplication is why `06_product_affinity.sql` counts
`COUNT(DISTINCT transaction_id)` rather than `COUNT(*)`.

## Session identity

`ga_session_id` is unique **within a user**, not globally. Every query groups
by `(user_pseudo_id, ga_session_id)`. Check 4 in `08_data_quality_checks.sql`
quantifies how many ids are shared across users, which is the evidence that the
compound key is necessary.

## Approximate aggregation

`APPROX_COUNT_DISTINCT` uses HyperLogLog++ and is materially cheaper than exact
`COUNT(DISTINCT)` on large columns, with roughly 1% relative error. Acceptable
for a daily-active-users trend line, not for a denominator that feeds a
conversion rate or a cohort size — those use exact counts here.

`APPROX_QUANTILES(x, 100)` returns 101 boundary values; index with
`[OFFSET(50)]` for the median. Used in `05_revenue_per_session.sql` for the
order-value distribution, where the tail is the point.

## Partitioning and clustering

The public dataset is date-sharded rather than partitioned, which is the older
GA4 export pattern. In a table you own, the equivalent is a partitioned table
on `event_date` clustered by `event_name`:

```sql
CREATE TABLE dataset.events
PARTITION BY event_date
CLUSTER BY event_name, user_pseudo_id AS SELECT ...
```

Partitioning prunes whole blocks by the partition column; clustering sorts
within them so filters on the cluster keys read less. Both reduce bytes
scanned, which is the thing that costs money.
