-- 05_revenue_per_session.sql
-- Question: what is revenue per session, and why does the answer depend on a
-- choice nobody writes down?
--
-- "Revenue per session" has at least three defensible definitions that give
-- materially different numbers:
--   A  sum(revenue) / count(sessions)          -- ratio of sums
--   B  mean over sessions of per-session revenue -- same as A, by construction
--   C  mean over USERS of (their revenue / their sessions) -- ratio of ratios
-- A and C differ whenever heavy users convert differently from light ones,
-- which they do here (see experiment-failure-modes: per-session purchase rate
-- runs 0.005 at one session to 0.042 at eight).
--
-- This matters for experiments: the randomisation unit is the user, so the
-- variance of A is NOT the naive session-level variance. See the delta-method
-- module in the companion repo.
--
-- KNOWN DATA ISSUE (from 08, check 3): 450 of 5,692 purchase events (7.9%)
-- carry no revenue. Mean order value computed over `revenue > 0` therefore
-- uses a smaller denominator than total revenue / purchase count, and the two
-- will disagree by roughly that share. Both are reported below rather than
-- picking one.

WITH session_revenue AS (
  SELECT
    user_pseudo_id,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')                       AS session_id,
    SUM(IFNULL(ecommerce.purchase_revenue_in_usd, 0))   AS revenue
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
  GROUP BY user_pseudo_id, session_id
  HAVING session_id IS NOT NULL
),
per_user AS (
  SELECT
    user_pseudo_id,
    COUNT(*)      AS sessions,
    SUM(revenue)  AS revenue
  FROM session_revenue
  GROUP BY user_pseudo_id
)
SELECT
  (SELECT COUNT(*) FROM session_revenue)                       AS sessions,
  (SELECT COUNT(*) FROM per_user)                              AS users,
  -- A: ratio of sums (the metric an experiment would actually move)
  (SELECT SAFE_DIVIDE(SUM(revenue), COUNT(*)) FROM session_revenue)
                                                               AS rev_per_session_ratio_of_sums,
  -- C: mean of per-user ratios (what a naive per-user average gives)
  (SELECT AVG(SAFE_DIVIDE(revenue, sessions)) FROM per_user)   AS rev_per_session_mean_of_ratios,
  -- revenue per user, for reference
  (SELECT SAFE_DIVIDE(SUM(revenue), COUNT(*)) FROM per_user)   AS rev_per_user;


-- ---------------------------------------------------------------------------
-- The heavy tail. Revenue metrics are dominated by a handful of sessions, and
-- capping is a bias-variance trade teams make explicitly. This quantifies what
-- winsorising at the 99th and 99.9th percentile costs and buys.
-- ---------------------------------------------------------------------------
WITH session_revenue AS (
  SELECT
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')                     AS session_id,
    user_pseudo_id,
    SUM(IFNULL(ecommerce.purchase_revenue_in_usd, 0)) AS revenue
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
  GROUP BY user_pseudo_id, session_id
  HAVING session_id IS NOT NULL
),
q AS (
  SELECT
    APPROX_QUANTILES(revenue, 1000) AS deciles
  FROM session_revenue WHERE revenue > 0
)
SELECT
  (SELECT COUNTIF(revenue > 0) FROM session_revenue)  AS sessions_with_revenue,
  (SELECT COUNTIF(revenue = 0) FROM session_revenue)  AS sessions_zero_revenue,
  (SELECT ROUND(AVG(revenue), 2) FROM session_revenue WHERE revenue > 0)
                                                      AS mean_order_value,
  ROUND(deciles[OFFSET(500)], 2)                      AS median_order_value,
  ROUND(deciles[OFFSET(990)], 2)                      AS p99_order_value,
  ROUND(deciles[OFFSET(999)], 2)                      AS p999_order_value,
  ROUND(deciles[OFFSET(1000)], 2)                     AS max_order_value,
  -- share of total revenue contributed by the top 1% of orders
  ROUND(
    (SELECT SUM(IF(revenue >= (SELECT deciles[OFFSET(990)] FROM q), revenue, 0))
       / SUM(revenue) FROM session_revenue), 4)       AS revenue_share_top_1pct
FROM q;
