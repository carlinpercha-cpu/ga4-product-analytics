-- 03_conversion_by_segment.sql
-- Question: which acquisition sources, devices, and countries convert, and
-- which of the differences survive a look at their standard errors?
--
-- Segment tables invite over-reading. Every block here reports a Wald standard
-- error on the conversion rate alongside the point estimate, because a 3x
-- difference on 40 sessions is not a finding.
--
-- BigQuery features: UNNEST for session-scoped source/medium (which lives in
-- event_params, not the user-scoped traffic_source record).

WITH sessions AS (
  SELECT
    user_pseudo_id,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')                      AS session_id,
    -- session-scoped attribution; traffic_source.* is first-touch/user-scoped
    MAX((SELECT value.string_value FROM UNNEST(event_params)
         WHERE key = 'source'))                        AS source,
    MAX((SELECT value.string_value FROM UNNEST(event_params)
         WHERE key = 'medium'))                        AS medium,
    MAX(device.category)                               AS device_category,
    MAX(device.operating_system)                       AS os,
    MAX(geo.country)                                   AS country,
    MAX(IF(event_name = 'purchase', 1, 0))             AS purchased
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
  GROUP BY user_pseudo_id, session_id
  HAVING session_id IS NOT NULL
)

-- Block A: source / medium
SELECT
  COALESCE(source, '(none)')  AS source,
  COALESCE(medium, '(none)')  AS medium,
  COUNT(*)                    AS sessions,
  SUM(purchased)              AS purchases,
  SAFE_DIVIDE(SUM(purchased), COUNT(*)) AS conversion_rate,
  SQRT(SAFE_DIVIDE(SUM(purchased), COUNT(*))
       * (1 - SAFE_DIVIDE(SUM(purchased), COUNT(*)))
       / COUNT(*))            AS se
FROM sessions
GROUP BY source, medium
HAVING sessions >= 500          -- suppress cells too small to interpret
ORDER BY sessions DESC
LIMIT 25;


-- Block B: device category and operating system
WITH sessions AS (
  SELECT
    user_pseudo_id,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')          AS session_id,
    MAX(device.category)                   AS device_category,
    MAX(device.operating_system)           AS os,
    MAX(IF(event_name = 'purchase', 1, 0)) AS purchased
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
  GROUP BY user_pseudo_id, session_id
  HAVING session_id IS NOT NULL
)
SELECT
  device_category,
  os,
  COUNT(*)       AS sessions,
  SUM(purchased) AS purchases,
  SAFE_DIVIDE(SUM(purchased), COUNT(*)) AS conversion_rate,
  SQRT(SAFE_DIVIDE(SUM(purchased), COUNT(*))
       * (1 - SAFE_DIVIDE(SUM(purchased), COUNT(*)))
       / COUNT(*)) AS se
FROM sessions
GROUP BY device_category, os
HAVING sessions >= 500
ORDER BY sessions DESC;


-- Block C: geography
WITH sessions AS (
  SELECT
    user_pseudo_id,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')          AS session_id,
    MAX(geo.country)                       AS country,
    MAX(IF(event_name = 'purchase', 1, 0)) AS purchased
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
  GROUP BY user_pseudo_id, session_id
  HAVING session_id IS NOT NULL
)
SELECT
  country,
  COUNT(*)       AS sessions,
  SUM(purchased) AS purchases,
  SAFE_DIVIDE(SUM(purchased), COUNT(*)) AS conversion_rate,
  SQRT(SAFE_DIVIDE(SUM(purchased), COUNT(*))
       * (1 - SAFE_DIVIDE(SUM(purchased), COUNT(*)))
       / COUNT(*)) AS se
FROM sessions
GROUP BY country
HAVING sessions >= 1000
ORDER BY sessions DESC
LIMIT 20;
