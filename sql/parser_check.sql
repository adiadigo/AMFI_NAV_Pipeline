-- =============================================================================
-- Stage 2 parser, file 4 of 4: checks
-- Each query says what to expect. Run after each CALL in 05_parser_run.sql.
-- =============================================================================
USE DATABASE AMFI_NAV;


-- 1. Run log. Within each run: data_lines = valid_lines + quarantined_lines.
SELECT *, data_lines - valid_lines - quarantined_lines AS must_be_zero
FROM STAGING.PARSE_RUNS
ORDER BY run_at DESC;


-- 2. Reconciliation against raw, using a DIFFERENT rule from the parser's:
--    "lines with exactly 8 fields that aren't the header". If this number differs
--    from data_lines in check 1, some lines were classified differently from how
--    they look, and the quarantine reasons in check 3 will show which.
SELECT
    (SELECT COUNT(*) FROM RAW.NAVHISTORY_LINES
      WHERE ARRAY_SIZE(SPLIT(line_text, ';')) = 8
        AND line_text NOT ILIKE '%Scheme Code;%')                         AS raw_8_field_lines,
    (SELECT data_lines FROM STAGING.PARSE_RUNS
      WHERE source_name = 'navhistory' ORDER BY run_at DESC LIMIT 1)      AS parser_data_lines;
--    (For navall, compare against the SUM of data_lines over all 'navall' runs.)


-- 3. Quarantine by reason. Expect a small number, mostly NAV_NOT_NUMERIC ('N.A.').
--    Anything with NO_HEADER_FOR_FILE or HEADER_UNRECOGNISED needs a look first.
SELECT source_name, quarantine_reason, COUNT(*) AS lines,
       ANY_VALUE(line_text) AS example
FROM STAGING.NAV_QUARANTINE
GROUP BY 1, 2
ORDER BY lines DESC;


-- 4. One row per scheme per date (the PRIMARY KEY Snowflake doesn't enforce).
--    Expect no rows.
SELECT scheme_code, nav_date, COUNT(*)
FROM STAGING.NAV_PARSED
GROUP BY 1, 2
HAVING COUNT(*) > 1;


-- 5. Did the headings attach correctly?
--    Fund houses: expect ~40-50 names that all look like '... Mutual Fund'.
--    A NAV, a code or a category text here means step 1 misclassified something.
SELECT fund_house, COUNT(DISTINCT scheme_code) AS schemes
FROM STAGING.NAV_PARSED
GROUP BY 1
ORDER BY 2 DESC;

--    Categories: same category from both files should now be ONE row
--    (brackets trimmed), e.g. 'Money Market' not 'Money Market' + ' Money Market '.
SELECT scheme_type, category, COUNT(DISTINCT scheme_code) AS schemes
FROM STAGING.NAV_PARSED
GROUP BY 1, 2
ORDER BY 1, 2;

--    Plan/option values after upper-casing. Expect a short list.
SELECT plan_name, option_name, COUNT(*) AS rows_
FROM STAGING.NAV_PARSED
GROUP BY 1, 2
ORDER BY 3 DESC;


-- 6. Your spot check from week 4: expect 22.77.
SELECT scheme_code, nav_date, nav, fund_house, category, fund_name, nav_name,
       plan_name, option_name, source_name, source_file
FROM STAGING.NAV_PARSED
WHERE scheme_code = 148921 AND nav_date = '2026-11-05';


-- 7. Is the task running, and did it succeed? (after it's resumed)
SELECT name, state, scheduled_time, completed_time, return_value, error_message
FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY(TASK_NAME => 'PARSE_NAVALL_TASK'))
ORDER BY scheduled_time DESC
LIMIT 10;


-- 8. Precision guard: NAVs are stored with 6 decimals. Expect 0 raw NAVs with more.
SELECT COUNT(*) AS navs_with_7plus_decimals
FROM RAW.NAVHISTORY_LINES
WHERE REGEXP_LIKE(line_text, '.*;[0-9]+[.][0-9]{7,};[0-9]{2}-[A-Za-z]{3}-[0-9]{4}');


-- 9. Both names kept? After both sources are parsed, overlapping dates should
--    have fund_name AND nav_name filled.
SELECT COUNT_IF(fund_name IS NOT NULL AND nav_name IS NOT NULL) AS both_names,
       COUNT_IF(fund_name IS NULL)                              AS no_base_name,
       COUNT_IF(nav_name  IS NULL)                              AS no_full_name
FROM STAGING.NAV_PARSED;