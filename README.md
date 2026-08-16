# ga4-product-analytics

Funnel, cohort, and experiment-design analysis on the Google Analytics 4
public sample in BigQuery — the event schema Google's own analysts work in.

Organised by question rather than by technique. Each file states what it is
asking, why the obvious version of the answer is wrong, and what the honest
version costs.

---

## Findings

*Filled in as queries run. Numbers below are measured; the rest are pending.*

**A two-week experiment on this store can detect a 21.8% relative lift in
purchase rate, and no less.** At 3,469 daily users and a 1.35% session purchase
rate, 80% power against a two-sided α = 0.05 needs an effect that large. Four
weeks gets to 15.4%. Most product changes do not move conversion by a fifth,
which means most experiments this store could run would be underpowered — the
useful answer to "how long should we run it" is often "this is not testable at
this traffic."

**The metric you test matters more than the duration.** `add_to_cart` fires at
6.7% of sessions against purchase's 1.35%, so the same traffic detects a much
smaller relative effect on it. Choosing a higher-frequency surrogate is worth
more power than doubling the runtime.

**`add_to_cart` was broken for the first month of the dataset, and no
aggregate would show you.** 39.3% of purchases in the full window come from
users with no cart event anywhere — but that splits into 66.5% in November and
17.5% afterward, a four-fold step change arriving on the same day across
desktop, mobile, and tablet alike. Device-uniform rules out a platform bug; the
same buyers have `view_item` events, so their sessions aren't under-tracked
generally. It's a tag deployment. Any cart metric pooled across the 92-day
window averages two measurement regimes, and the December jump reads as a
product win. Cart-derived queries here are restricted to 2020-12-01 onward;
see [`docs/instrumentation_break.md`](docs/instrumentation_break.md).

**Cross-session carts are real but small — 5.3% of purchases.** The attribution
sweep is nearly flat: 55.2% of purchases fall within an hour of a cart event,
60.6% within thirty days. So 91% of all attributable conversions happen inside
the first hour, and extending an attribution window from one hour to a month
buys five percentage points. Cart-to-purchase is fast when it happens at all,
which retires the concern that a cart-based surrogate carries a multi-day lag.

**The session-scoped funnel still fails, for a different reason than I first
thought.** 5,145 sessions began checkout with no cart event in that session, so
cart → checkout step conversion exceeds 100% and the query returns a clean
table of impossible numbers without erroring. `01` builds three scopes side by
side and flags the impossible steps rather than picking one silently.
*(pending)* Conversion by source, device, geography, with standard errors.
*(pending)* Cohort retention by acquisition week.
*(pending)* Revenue per session under three definitions, and the tail.
*(pending)* Product affinity by lift.

---

## Files

| File | Question |
|---|---|
| `01_funnel_scope.sql` | Session, user, or purchase-anchored — which scope actually measures a funnel here? |
| `02_funnel_ordering.sql` | Once scoped correctly, how much survives enforcing event order, and how long do buyers take? |
| `03_conversion_by_segment.sql` | Which sources, devices, and countries convert — and which gaps survive their standard errors? |
| `04_cohort_retention.sql` | How does return behaviour differ by acquisition week, net of truncation? |
| `05_revenue_per_session.sql` | What is revenue per session, and why does it depend on an unwritten choice? |
| `06_product_affinity.sql` | Which products co-occur more than their popularity predicts? |
| `07_experiment_power.sql` | What could a two-week test actually detect here? |
| `08_data_quality_checks.sql` | What has to be true for any of the above to mean anything? |
| `09_instrumentation_check.sql` | Is this event measured consistently across the window, or is there a break? |

Run `08` first, then `09`. Between them they establish what the rest of the
repo is allowed to claim.

---

## Three things worth reading the SQL for

**Funnel scope, then funnel order.** Two corrections stack, and they are easy
to conflate. Scope is whether you count per session, per user, or per purchase
with a lookback — and on this store the session scope is invalid because carts
cross sessions. Order is whether step *k* actually occurred after step *k−1*;
the standard `MAX(IF(event_name = ...))` construction ignores it entirely. `01`
handles scope, `02` handles order at the user level so a cart in session 1
correctly precedes a checkout in session 3. A funnel can be correctly scoped
and still wrong about order.

**Cohort truncation.** Cohorts acquired late in the window have fewer weeks of
possible observation, so their week-4 retention is not low — it is
unobservable. `04` returns an explicit `is_observable` flag per cell rather
than letting the join produce a zero, and the safe-to-quote version restricts
to cohorts with full follow-up.

**Instrumentation breaks are invisible in aggregates.** `09` splits any event's
firing rate by month and device, then narrows to daily resolution around a
suspected boundary. A behavioural shift ramps and usually differs by device; a
tag deployment is a step, identical everywhere, on one date. Running this before
trusting a metric is cheap; discovering it after publishing a funnel is not.

**Ratio-metric denominators.** "Revenue per session" means at least three
different numbers, and they diverge whenever heavy users behave differently
from light ones — which they do here: per-session purchase rate runs 0.005 at
one session to 0.042 at eight. `05` computes all three.

That last point is the seam with the companion repo. Randomisation happens at
the user, the metric is per session, and the naive session-level standard error
is consequently wrong. How wrong, and what to do instead, is
[`experiment-failure-modes`](https://github.com/carlinpercha-cpu/experiment-failure-modes):
at this store's calibrated intraclass correlation, the naive SE is 16.5% too
narrow on `add_to_cart` and A/A coverage falls to 91.5% against a nominal 95%.

---

## BigQuery specifics

`UNNEST` on repeated `event_params` and `items`, `_TABLE_SUFFIX` for wildcard
scans across date-sharded tables, `APPROX_QUANTILES` and
`APPROX_COUNT_DISTINCT` where approximation is acceptable, and notes on
partitioning, clustering, and bytes scanned in
[`docs/bigquery_notes.md`](docs/bigquery_notes.md).

Every full-window query scans about **949 MB**. Well inside the sandbox
allowance, but the validator estimate is worth reading before each run — cost
awareness is the part of BigQuery that does not transfer from ordinary SQL.

---

## Running it

Open [BigQuery](https://console.cloud.google.com/bigquery) in a sandbox
project — no billing account needed for public datasets. Paste one block at a
time; the files contain multiple statements separated by semicolons and the
console runs them as a script otherwise, which makes the output hard to read.

Dataset: `bigquery-public-data.ga4_obfuscated_sample_ecommerce`, covering
2020-11-01 to 2021-01-31.

---

## Limitations

- The sample is one storefront over one holiday quarter. Nothing here
  generalises to other traffic mixes, and the holiday window inflates
  new-visitor share specifically.
- `add_to_cart` is unusable before 2020-12-01. Cart-derived metrics use the
  restricted 62-day window; purchase- and revenue-derived metrics use all 92
  days, since `purchase` shows no comparable break.
- `user_pseudo_id` is device-scoped, so one person across two devices is two
  users. Cohort retention and the user-scoped funnel both understate as a
  result.
- Session-scoped `source`/`medium` from `event_params` differ from the
  user-scoped first-touch `traffic_source` record. `03` uses the former; a
  first-touch attribution analysis would give different segment rankings.
- Revenue is `ecommerce.purchase_revenue_in_usd`, which excludes tax and
  shipping treatment that a finance team would care about. 7.9% of purchase
  events carry no revenue at all.
- 15.9% of purchase events have no `transaction_id`, so the affinity analysis
  in `06` silently drops a sixth of orders. The exclusion is not random by
  assumption — `06` includes a coverage query comparing the dropped and
  retained populations on order value.
- 2.9% of `ga_session_id` values are shared across users, which is why every
  query keys on `(user_pseudo_id, session_id)` rather than session id alone.

## Related

- [`experiment-failure-modes`](https://github.com/carlinpercha-cpu/experiment-failure-modes)
  — simulation study of when experiment analysis breaks, calibrated on this
  dataset
- `mortgage-performance-sql` — competing-risks and delinquency analysis on
  Freddie Mac loan-level data
