-- =============================================================================
-- Week 9 checks: run after `dbt build` is green in dev. Read-only.
-- Each query says what a healthy answer looks like.
-- =============================================================================
USE DATABASE AMFI_NAV;
USE SCHEMA DBT_DEV_MARTS;


SELECT day_name, ROUND(AVG(schemes_with_nav)) AS avg_schemes
FROM DIM_DATE
WHERE date_key >= DATEADD(day, -60, CURRENT_DATE()) AND schemes_with_nav > 0
GROUP BY day_name
ORDER BY avg_schemes DESC;

-- 1. Fact = staging. Expect the two numbers to be equal.
SELECT
    (SELECT COUNT(*) FROM AMFI_NAV.DBT_DEV_STG.STG_PARSER__NAV) AS staging_rows,
    (SELECT COUNT(*) FROM FCT_NAV_DAILY)                         AS fact_rows;


-- 2. How much history did SCD2 find?
--    Expect most schemes at 1 version and a small share at 2+.
--    If nearly EVERY scheme has 2 versions, something flags the history->daily
--    switch as a change. Run check 5.
SELECT
    versions_per_scheme,
    COUNT(*) AS schemes
FROM (SELECT scheme_code, COUNT(*) AS versions_per_scheme FROM DIM_SCHEME GROUP BY scheme_code)
GROUP BY versions_per_scheme
ORDER BY versions_per_scheme;


-- 3. Show real changes: the schemes with the most versions, every version listed.
--    Pick one rename for Thursday's post.
SELECT s.scheme_code, s.version_number, s.scheme_name, c.category_name,
       s.valid_from, s.valid_to, s.nav_days
FROM DIM_SCHEME s
JOIN DIM_CATEGORY c ON c.category_key = s.category_key
WHERE s.scheme_code IN (
    SELECT scheme_code FROM DIM_SCHEME
    GROUP BY scheme_code
    ORDER BY COUNT(*) DESC, scheme_code
    LIMIT 5)
ORDER BY s.scheme_code, s.version_number;


-- 4. Trading days per year. Expect roughly 240-250 for full years.
--    The weekday non-trading days should read like Indian market holidays
--    (26 Jan, 15 Aug, 2 Oct, Diwali, Holi...).
SELECT year,
       COUNT_IF(is_trading_day)                             AS trading_days,
       COUNT_IF(NOT is_trading_day AND NOT is_weekend)      AS weekday_holidays
FROM DIM_DATE
WHERE is_trading_day IS NOT NULL
GROUP BY year
ORDER BY year;

SELECT date_key, day_name, schemes_with_nav
FROM DIM_DATE
WHERE NOT is_trading_day AND NOT is_weekend
  AND date_key >= DATEADD(year, -1, CURRENT_DATE())
ORDER BY date_key;


-- 5. Do the two files spell categories and fund houses the same way?
--    Rows here are spellings seen in ONLY one file type. A few old categories are
--    normal (schemes that closed before the daily feed began). The same category
--    showing up once per file with slightly different text means dim_category
--    has duplicates to merge, and is worth a line in the post.
WITH seen AS (
    SELECT category_name, source_name, COUNT(DISTINCT scheme_code) AS schemes
    FROM AMFI_NAV.DBT_DEV_STG.STG_PARSER__NAV
    GROUP BY category_name, source_name
)
SELECT category_name,
       MAX(IFF(source_name = 'navhistory', schemes, 0)) AS schemes_in_history,
       MAX(IFF(source_name = 'navall',     schemes, 0)) AS schemes_in_daily
FROM seen
GROUP BY category_name
HAVING schemes_in_history = 0 OR schemes_in_daily = 0
ORDER BY category_name;


-- 6. Incremental proof. Run `dbt build` a second time and compare the two logs.
--    First run, fct_nav_daily line: "SUCCESS <millions>" (CREATE TABLE AS).
--    Second run: "SUCCESS <thousands>" (MERGE of about one day's rows).
--    This query shows how many rows the second run should have re-read:
SELECT COUNT(*) AS rows_in_lookback_window
FROM FCT_NAV_DAILY
WHERE parsed_at > (SELECT DATEADD(day, -1, MAX(parsed_at)) FROM FCT_NAV_DAILY);
