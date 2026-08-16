-- 07_experiment_power.sql
-- Question: given this store's observed traffic and conversion rate, what
-- effect could a two-week A/B test actually detect?
--
-- This is the query that connects the two repos. The parameters it produces
-- are the ones `experiment-failure-modes` is calibrated on, and the answer is
-- the honest response to "how long should we run it".
--
-- MDE = (z_{alpha/2} + z_beta) * sqrt(2 * p * (1 - p) / n_per_arm)
-- at 80% power, two-sided alpha = 0.05:  z_{alpha/2} = 1.959964, z_beta = 0.841621
--
-- Randomisation unit is the USER, so n_per_arm counts users, not sessions.
-- Using sessions here would understate the required sample -- see the
-- delta-method module in the companion repo for why.
--
-- WINDOW SPLIT. The purchase rate is stable across the full 92 days, but
-- `add_to_cart` did not fire reliably before 2020-12-01 (see
-- docs/instrumentation_break.md). Pooling would understate the cart rate and
-- therefore OVERSTATE the cart MDE. The cart column below is computed on
-- 20201201-20210131; the purchase column on the full window.

WITH sessions AS (
  SELECT
    user_pseudo_id,
    PARSE_DATE('%Y%m%d', event_date) AS event_day,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')                  AS session_id,
    MAX(IF(event_name = 'purchase', 1, 0))         AS purchased,
    MAX(IF(event_name = 'add_to_cart', 1, 0))      AS added_to_cart
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
  GROUP BY user_pseudo_id, session_id, event_day
  HAVING session_id IS NOT NULL
),
daily AS (
  SELECT event_day, COUNT(DISTINCT user_pseudo_id) AS users
  FROM sessions GROUP BY event_day
),
params AS (
  SELECT
    (SELECT AVG(users) FROM daily)                                   AS daily_users,
    (SELECT SAFE_DIVIDE(SUM(purchased), COUNT(*)) FROM sessions)     AS p_purchase,
    (SELECT SAFE_DIVIDE(SUM(added_to_cart), COUNT(*))
     FROM sessions WHERE event_day >= DATE '2020-12-01')             AS p_atc
),
grid AS (
  SELECT 7 AS days UNION ALL SELECT 14 UNION ALL SELECT 21
  UNION ALL SELECT 28 UNION ALL SELECT 56
)
SELECT
  g.days,
  ROUND(p.daily_users, 0)                              AS daily_users,
  ROUND(p.daily_users * g.days / 2, 0)                 AS n_per_arm,
  ROUND(p.p_purchase, 5)                               AS baseline_purchase_rate,
  ROUND((1.959964 + 0.841621)
        * SQRT(2 * p.p_purchase * (1 - p.p_purchase)
               / (p.daily_users * g.days / 2)), 5)     AS mde_absolute,
  ROUND((1.959964 + 0.841621)
        * SQRT(2 * p.p_purchase * (1 - p.p_purchase)
               / (p.daily_users * g.days / 2))
        / p.p_purchase, 4)                             AS mde_relative_purchase,
  ROUND((1.959964 + 0.841621)
        * SQRT(2 * p.p_atc * (1 - p.p_atc)
               / (p.daily_users * g.days / 2))
        / p.p_atc, 4)                                  AS mde_relative_add_to_cart
FROM grid g CROSS JOIN params p
ORDER BY g.days;


-- ---------------------------------------------------------------------------
-- What a 95/5 risk-containment split costs. Power is governed by the SMALLER
-- arm, so the effective sample is far below the headline traffic. This is the
-- "we can only give it to 5% of users, what does that cost you" question.
-- ---------------------------------------------------------------------------
WITH sessions AS (
  SELECT
    user_pseudo_id,
    PARSE_DATE('%Y%m%d', event_date) AS event_day,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')          AS session_id,
    MAX(IF(event_name = 'purchase', 1, 0)) AS purchased
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
  GROUP BY user_pseudo_id, session_id, event_day
  HAVING session_id IS NOT NULL
),
params AS (
  SELECT
    (SELECT AVG(users) FROM
      (SELECT event_day, COUNT(DISTINCT user_pseudo_id) AS users
       FROM sessions GROUP BY event_day))                        AS daily_users,
    (SELECT SAFE_DIVIDE(SUM(purchased), COUNT(*)) FROM sessions) AS p
),
splits AS (
  SELECT 0.50 AS treat_share UNION ALL SELECT 0.20
  UNION ALL SELECT 0.10 UNION ALL SELECT 0.05
)
SELECT
  CONCAT(CAST(ROUND((1 - s.treat_share) * 100) AS STRING), '/',
         CAST(ROUND(s.treat_share * 100) AS STRING))   AS split,
  ROUND(p.daily_users * 14, 0)                         AS total_users_14d,
  ROUND(p.daily_users * 14 * s.treat_share, 0)         AS treatment_users,
  -- harmonic-mean effective sample size for unequal arms
  ROUND(2 / (1 / (p.daily_users * 14 * s.treat_share)
             + 1 / (p.daily_users * 14 * (1 - s.treat_share))), 0)
                                                       AS effective_n_per_arm,
  ROUND((1.959964 + 0.841621)
        * SQRT(p.p * (1 - p.p)
               * (1 / (p.daily_users * 14 * s.treat_share)
                  + 1 / (p.daily_users * 14 * (1 - s.treat_share))))
        / p.p, 4)                                      AS mde_relative
FROM splits s CROSS JOIN params p
ORDER BY s.treat_share DESC;
