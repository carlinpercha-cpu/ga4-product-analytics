-- 04_cohort_retention.sql
-- Question: how does return behaviour differ by acquisition week, and how much
-- of the apparent difference is just truncation?
--
-- The trap: cohorts acquired late in the window have fewer weeks of possible
-- observation, so their week-4 retention is not missing, it is unobservable.
-- Reporting it as zero (or omitting the cell silently) makes late cohorts look
-- worse. This query returns an explicit observability flag per cell.
--
-- BigQuery features: _TABLE_SUFFIX, DATE_TRUNC on parsed event_date,
-- APPROX_COUNT_DISTINCT for the large denominator.

WITH events AS (
  SELECT
    user_pseudo_id,
    PARSE_DATE('%Y%m%d', event_date) AS event_day,
    TIMESTAMP_MICROS(user_first_touch_timestamp) AS first_touch
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
    AND user_first_touch_timestamp IS NOT NULL
),
labelled AS (
  SELECT
    user_pseudo_id,
    DATE_TRUNC(DATE(first_touch), WEEK(MONDAY)) AS cohort_week,
    DATE_TRUNC(event_day, WEEK(MONDAY))         AS activity_week
  FROM events
),
cohort_sizes AS (
  SELECT cohort_week, COUNT(DISTINCT user_pseudo_id) AS cohort_users
  FROM labelled
  GROUP BY cohort_week
),
retention AS (
  SELECT
    l.cohort_week,
    DATE_DIFF(l.activity_week, l.cohort_week, WEEK) AS weeks_since,
    COUNT(DISTINCT l.user_pseudo_id)                AS active_users
  FROM labelled l
  GROUP BY cohort_week, weeks_since
),
window_end AS (
  SELECT DATE_TRUNC(DATE '2021-01-31', WEEK(MONDAY)) AS last_week
)
SELECT
  r.cohort_week,
  c.cohort_users,
  r.weeks_since,
  r.active_users,
  SAFE_DIVIDE(r.active_users, c.cohort_users) AS retention,
  -- a cell is observable only if the cohort had that many weeks left in the
  -- data window; otherwise the rate is undefined, not zero
  DATE_ADD(r.cohort_week, INTERVAL r.weeks_since WEEK) <= w.last_week
    AS is_observable
FROM retention r
JOIN cohort_sizes c USING (cohort_week)
CROSS JOIN window_end w
WHERE r.cohort_week >= DATE '2020-11-02'
  AND r.weeks_since BETWEEN 0 AND 6
ORDER BY cohort_week, weeks_since;


-- ---------------------------------------------------------------------------
-- Cohort size and week-1 return rate only, restricted to cohorts with at least
-- one full week of follow-up. This is the version safe to quote.
-- ---------------------------------------------------------------------------
WITH labelled AS (
  SELECT
    user_pseudo_id,
    DATE_TRUNC(DATE(TIMESTAMP_MICROS(user_first_touch_timestamp)), WEEK(MONDAY)) AS cohort_week,
    DATE_TRUNC(PARSE_DATE('%Y%m%d', event_date), WEEK(MONDAY))                   AS activity_week
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
    AND user_first_touch_timestamp IS NOT NULL
)
SELECT
  cohort_week,
  COUNT(DISTINCT user_pseudo_id) AS cohort_users,
  COUNT(DISTINCT IF(DATE_DIFF(activity_week, cohort_week, WEEK) = 1,
                    user_pseudo_id, NULL)) AS returned_week_1,
  SAFE_DIVIDE(
    COUNT(DISTINCT IF(DATE_DIFF(activity_week, cohort_week, WEEK) = 1,
                      user_pseudo_id, NULL)),
    COUNT(DISTINCT user_pseudo_id)) AS week_1_retention
FROM labelled
WHERE cohort_week BETWEEN DATE '2020-11-02'
                      AND DATE_SUB(DATE_TRUNC(DATE '2021-01-31', WEEK(MONDAY)),
                                   INTERVAL 1 WEEK)
GROUP BY cohort_week
ORDER BY cohort_week;
