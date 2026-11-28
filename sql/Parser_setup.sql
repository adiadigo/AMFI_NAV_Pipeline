-- =============================================================================
-- Stage 2 parser, file 1 of 4: one-time setup
-- Run top to bottom, once. Placeholders: <YOUR_ROLE>, <YOUR_WH>, <NAVALL_PIPE>,
-- <NAVALL_STAGE>. Find the last two with SHOW PIPES IN SCHEMA AMFI_NAV.RAW;
--
-- What this file creates:
--   A. a loaded_at column on both raw tables (needed for "latest file wins")
--   B. the STAGING schema and a tiny helper function
--   C. the output tables: nav_parsed, nav_quarantine, parse_runs (a run log)
--   D. parse_input, the "work table" the parser reads from
-- =============================================================================
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE amfi_wh;
USE DATABASE AMFI_NAV;


-- -----------------------------------------------------------------------------
-- A. loaded_at on the raw tables
-- Why: two versions of the same day differ only by their hash, and a hash has
-- no order. A load timestamp is what lets the parser say "this one is newer".
-- -----------------------------------------------------------------------------

-- A1. Add the column. (Snowflake won't add a column with a CURRENT_TIMESTAMP
--     default to a table that already has rows, so we fill it in two ways:
--     existing rows from load history now, new rows from the pipe in A3.)
ALTER TABLE RAW.NAVALL_LINES     ADD COLUMN IF NOT EXISTS loaded_at TIMESTAMP_LTZ;
ALTER TABLE RAW.NAVHISTORY_LINES ADD COLUMN IF NOT EXISTS loaded_at TIMESTAMP_LTZ;

-- A2. Backfill existing rows from Snowflake's own load history.
--     ACCOUNT_USAGE keeps a year of history but can lag up to ~2 hours.
--     File paths may be stored with or without the stage prefix, so we match
--     on "one path ends with the other" (done per file, not per row, so it's fast).
CREATE OR REPLACE TEMPORARY TABLE file_load_times AS
WITH ch AS (
    SELECT table_name, file_name, MAX(last_load_time) AS last_load_time
    FROM SNOWFLAKE.ACCOUNT_USAGE.COPY_HISTORY
    WHERE table_catalog_name = 'AMFI_NAV'
      AND table_schema_name  = 'RAW'
      AND table_name IN ('NAVALL_LINES', 'NAVHISTORY_LINES')
    GROUP BY table_name, file_name
),
files AS (
    SELECT DISTINCT 'NAVALL_LINES' AS table_name, source_file FROM RAW.NAVALL_LINES
    UNION ALL
    SELECT DISTINCT 'NAVHISTORY_LINES', source_file FROM RAW.NAVHISTORY_LINES
)
SELECT f.table_name, f.source_file, MAX(ch.last_load_time) AS loaded_at
FROM files f
JOIN ch
  ON ch.table_name = f.table_name
 AND (ENDSWITH(ch.file_name, f.source_file) OR ENDSWITH(f.source_file, ch.file_name))
GROUP BY f.table_name, f.source_file;

UPDATE RAW.NAVALL_LINES r
SET loaded_at = f.loaded_at
FROM file_load_times f
WHERE f.table_name = 'NAVALL_LINES' AND r.source_file = f.source_file AND r.loaded_at IS NULL;

UPDATE RAW.NAVHISTORY_LINES r
SET loaded_at = f.loaded_at
FROM file_load_times f
WHERE f.table_name = 'NAVHISTORY_LINES' AND r.source_file = f.source_file AND r.loaded_at IS NULL;

-- Expect 0 in both columns. If not, those rows will be treated as "oldest",
-- which is harmless unless a file was loaded twice in two versions.
SELECT
    (SELECT COUNT_IF(loaded_at IS NULL) FROM RAW.NAVALL_LINES)     AS navall_missing,
    (SELECT COUNT_IF(loaded_at IS NULL) FROM RAW.NAVHISTORY_LINES) AS navhistory_missing;

-- A3. Make the pipe fill loaded_at for every new file.
--     A pipe's COPY can't be edited, only replaced. Do this well before the
--     nightly run (18:00 UTC / 11:30 PM IST).
--
--     Step 1: pause, and wait until pendingFileCount is 0.
ALTER PIPE RAW.PIPE_NAVALL SET PIPE_EXECUTION_PAUSED = TRUE;
SELECT SYSTEM$PIPE_STATUS('RAW.PIPE_NAVALL');

--     Step 2: note the current notification_channel (the SQS ARN S3 sends events to).
SHOW PIPES LIKE 'PIPE_NAVALL' IN SCHEMA RAW;

--     Step 3: recreate it with ONE change: the extra loaded_at column.
--     Compare with your 02_ingestion.sql; everything else must match it.
--     If Snowflake rejects METADATA$START_SCAN_TIME, use METADATA$FILE_LAST_MODIFIED
--     (the S3 upload time), which orders versions just as well.
USE SCHEMA AMFI_NAV.RAW;

CREATE OR REPLACE PIPE RAW.PIPE_NAVALL
  AUTO_INGEST = TRUE
AS
COPY INTO RAW.NAVALL_LINES (line_text, source_file, file_row_num, loaded_at)
FROM (
    SELECT t.$1, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, METADATA$START_SCAN_TIME
    FROM @RAW.STG_NAVALL t
);

--     Step 4: the notification_channel should be the same ARN as in step 2.
--     If it changed, update the S3 event notification to the new ARN.
SHOW PIPES LIKE 'PIPE_NAVALL' IN SCHEMA RAW;

--     DO NOT run ALTER PIPE ... REFRESH. A recreated pipe forgets which files it
--     loaded, so REFRESH would load recent files a second time.
--
--     For future history refetches, add the same column to your one-off COPY:
--       COPY INTO RAW.NAVHISTORY_LINES (line_text, source_file, file_row_num, loaded_at)
--       FROM (SELECT t.$1, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, METADATA$START_SCAN_TIME
--             FROM @RAW.stg_navhistory t);


-- -----------------------------------------------------------------------------
-- B. Schema and helper
-- -----------------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS AMFI_NAV.STAGING;

-- One rule used for every field: trim it, and treat '' and '-' as missing.
-- Written once as a function so the parser doesn't repeat it nine times.
CREATE OR REPLACE FUNCTION AMFI_NAV.STAGING.CLEAN(v STRING)
RETURNS STRING
AS
$$
    NULLIF(NULLIF(TRIM(v), ''), '-')
$$;


-- -----------------------------------------------------------------------------
-- C. Output tables
-- -----------------------------------------------------------------------------

-- One row per scheme per date. The PRIMARY KEY is documentation only:
-- Snowflake does not enforce it (that's a convention, not a guarantee), so
-- 06_parser_checks.sql tests it instead.
CREATE TABLE IF NOT EXISTS AMFI_NAV.STAGING.NAV_PARSED (
    scheme_code     NUMBER(10)    NOT NULL,
    nav_date        DATE          NOT NULL,
    nav             NUMBER(20,6)  NOT NULL,
    fund_house      STRING,
    scheme_type     STRING,        -- e.g. 'Open Ended Schemes'
    category        STRING,        -- e.g. 'Equity Scheme - Multi Cap Fund'
    fund_name       STRING,        -- base name, from the daily file's 'Scheme Name'
    nav_name        STRING,        -- full name, from the history file's 'NAV Name'
    plan_name       STRING,        -- upper-cased: 'DIRECT PLAN', 'REGULAR PLAN'
    option_name     STRING,        -- upper-cased: 'GROWTH', 'IDCW PAYOUT'
    isin_growth     STRING,
    isin_reinvest   STRING,
    source_name     STRING,        -- 'navall' or 'navhistory': which source won
    source_file     STRING,        -- which file won
    file_row_num    NUMBER,
    loaded_at       TIMESTAMP_LTZ,
    parsed_at       TIMESTAMP_LTZ,
    PRIMARY KEY (scheme_code, nav_date)
);

-- Every data line that failed, with the reason. Nothing disappears silently.
CREATE TABLE IF NOT EXISTS AMFI_NAV.STAGING.NAV_QUARANTINE (
    source_name        STRING,
    source_file        STRING,
    file_row_num       NUMBER,
    line_text          STRING,
    quarantine_reason  STRING,
    loaded_at          TIMESTAMP_LTZ,
    quarantined_at     TIMESTAMP_LTZ
);

-- One row per parser run: the numbers you'll quote in your posts.
CREATE TABLE IF NOT EXISTS AMFI_NAV.STAGING.PARSE_RUNS (
    run_at             TIMESTAMP_LTZ,
    source_name        STRING,
    lines_in           NUMBER,   -- every line handed to the parser
    data_lines         NUMBER,   -- of those, lines classified as data
    valid_lines        NUMBER,   -- data lines that parsed cleanly
    quarantined_lines  NUMBER,   -- data lines that went to quarantine
    rows_merged        NUMBER    -- rows inserted or updated in NAV_PARSED
);


-- -----------------------------------------------------------------------------
-- D. The work table
-- The parsing logic (a view, in file 04) always reads from this one table.
-- Each run first fills it with "the lines to parse": the new nightly lines from
-- the stream, or all history lines. That way one copy of the logic serves both.
-- TRANSIENT = no 7-day Fail-safe copy, so no storage cost for scratch data.
-- -----------------------------------------------------------------------------
CREATE TRANSIENT TABLE IF NOT EXISTS AMFI_NAV.STAGING.PARSE_INPUT (
    source_name   STRING,
    source_file   STRING,
    file_row_num  NUMBER,
    loaded_at     TIMESTAMP_LTZ,
    line_text     STRING
);
