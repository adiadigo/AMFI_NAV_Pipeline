-- =============================================================================
-- Stage 2 parser, file 3 of 4: first runs, then automation
-- Run in order, and run 06_parser_checks.sql where it says so.
-- Placeholders: <YOUR_ROLE>, <YOUR_WH>
-- =============================================================================
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE AMFI_WH;
USE DATABASE AMFI_NAV;


-- 1. History, once. ~4.5M lines; expect a few minutes on XS.
--    Note the elapsed time: seconds / 3600 = credits used on XS.
CALL AMFI_NAV.STAGING.PARSE_NAV('navhistory');

--    >>> Now run checks 1-6 in 06_parser_checks.sql before going further.
--    If something is wrong, fix 04_parser.sql, re-run it, and CALL again:
--    the MERGEs make re-running safe.


-- 2. The stream on the daily raw table.
--    APPEND_ONLY: Snowpipe only ever inserts, so track inserts only.
--    SHOW_INITIAL_ROWS: the first read also returns every row already in the
--    table, so the daily files from October onwards get parsed once.
--    Without it, the stream would start "now" and the backlog would be skipped.
CREATE STREAM IF NOT EXISTS AMFI_NAV.RAW.NAVALL_LINES_STREAM
  ON TABLE AMFI_NAV.RAW.NAVALL_LINES
  APPEND_ONLY = TRUE
  SHOW_INITIAL_ROWS = TRUE;

-- Should be TRUE now.
SELECT SYSTEM$STREAM_HAS_DATA('AMFI_NAV.RAW.NAVALL_LINES_STREAM');


-- 3. Daily backlog, once, by hand.
CALL AMFI_NAV.STAGING.PARSE_NAV('navall');

-- Should be FALSE now: the commit moved the stream's bookmark forward.
SELECT SYSTEM$STREAM_HAS_DATA('AMFI_NAV.RAW.NAVALL_LINES_STREAM');

--    >>> Run the checks again.


-- 4. The task: every hour, IF the stream has new rows, parse them.
--    Why hourly and not a fixed time: your GitHub Actions runs start hours late
--    on some nights. Checking the WHEN condition uses no warehouse, so an hour
--    with no new data costs nothing. Only runs that find data wake the warehouse.
--    A named warehouse (not serverless) keeps the task under your resource monitor.
CREATE OR REPLACE TASK AMFI_NAV.STAGING.PARSE_NAVALL_TASK
  WAREHOUSE = AMFI_WH
  SCHEDULE = '60 MINUTE'
  WHEN SYSTEM$STREAM_HAS_DATA('AMFI_NAV.RAW.NAVALL_LINES_STREAM')
AS
  CALL AMFI_NAV.STAGING.PARSE_NAV('navall');

-- Tasks are created suspended. This switches it on.
ALTER TASK AMFI_NAV.STAGING.PARSE_NAVALL_TASK RESUME;


-- 5. Tomorrow morning: did tonight's file get parsed? (check 7 in 06)