-- =============================================================================
-- Stage 2 parser, file 2 of 4: the logic
--   1. V_PARSE: a view with notebook steps 1-4 (classify, context, split+normalize, route)
--   2. PARSE_OUTPUT: a scratch copy of the view's result for one run
--   3. PARSE_NAV(source): the procedure that runs one batch end to end (+ step 5, dedup)
-- Re-runnable: everything is CREATE OR REPLACE.
-- =============================================================================
USE DATABASE AMFI_NAV;


-- -----------------------------------------------------------------------------
-- 1. The view. Read it top to bottom: each CTE is one box in your notebook.
--    It reads PARSE_INPUT and returns one row per DATA line, with either clean
--    typed columns or a quarantine_reason.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW AMFI_NAV.STAGING.V_PARSE AS
WITH

-- Step 1: classify each line by its shape. Order matters: the first match wins.
lines AS (
    SELECT
        source_name, source_file, file_row_num, loaded_at, line_text,
        CASE
            WHEN line_text ILIKE '%Scheme Code;%'           THEN 'header'
            WHEN COALESCE(TRIM(line_text), '') = ''         THEN 'blank'
            WHEN REGEXP_LIKE(line_text, '^ *[0-9]+ *;.*')   THEN 'data'        -- digits, then ';'
            WHEN REGEXP_LIKE(line_text, '.*Schemes *[(].*') THEN 'category'    -- '...Schemes(' or '...Schemes ('
            ELSE 'fund_house'                                                   -- anything else non-blank
        END AS line_type
    FROM AMFI_NAV.STAGING.PARSE_INPUT
),

-- Step 2: give every line the nearest category line and fund-house line above it.
-- IFF(...) keeps the text only on heading lines and NULL everywhere else.
-- LAST_VALUE(...) IGNORE NULLS, over "all rows from the top of this file down to
-- me", then returns the most recent non-NULL value: the nearest heading above.
-- PARTITION BY source_file restarts the lookup in every file.
ctx AS (
    SELECT
        l.*,
        LAST_VALUE(IFF(line_type = 'category', TRIM(line_text), NULL)) IGNORE NULLS
            OVER (PARTITION BY source_file ORDER BY file_row_num
                  ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)  AS category_line,
        LAST_VALUE(IFF(line_type = 'fund_house', TRIM(line_text), NULL)) IGNORE NULLS
            OVER (PARTITION BY source_file ORDER BY file_row_num
                  ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)  AS fund_house
    FROM lines l
),

-- Step 3a: read each file's header and build the "name -> position" map.
-- FLATTEN turns the header array into one row per column name, with its index.
-- Names are reduced to letters only and upper-cased, so 'NAV Name',
-- 'ISIN Div Payout/ ISIN Growth' etc. match regardless of spaces, slashes or a BOM.
header_names AS (
    SELECT
        h.source_file,
        f.index AS col_index,
        UPPER(REGEXP_REPLACE(f.value::STRING, '[^A-Za-z]', '')) AS n
    FROM (
        SELECT source_file, line_text
        FROM lines
        WHERE line_type = 'header'
        QUALIFY ROW_NUMBER() OVER (PARTITION BY source_file ORDER BY file_row_num) = 1  -- first header only
    ) h,
    LATERAL FLATTEN(INPUT => SPLIT(h.line_text, ';')) f
),
header_fields AS (
    SELECT
        source_file,
        col_index,
        CASE
            WHEN n LIKE '%REINVEST%'    THEN 'isin_reinvest'   -- check before '%ISIN%'
            WHEN n LIKE '%ISIN%'        THEN 'isin_growth'
            WHEN n = 'SCHEMECODE'       THEN 'scheme_code'
            WHEN n = 'SCHEMENAME'       THEN 'fund_name'       -- daily file
            WHEN n = 'NAVNAME'          THEN 'nav_name'        -- history file
            WHEN n = 'PLAN'             THEN 'plan_name'
            WHEN n = 'OPTION'           THEN 'option_name'
            WHEN n = 'NETASSETVALUE'    THEN 'nav'
            WHEN n = 'DATE'             THEN 'nav_date'
        END AS field
    FROM header_names
),
header_map AS (
    SELECT
        c.source_file,
        c.header_field_count,
        p.col_pos             -- e.g. {"scheme_code":0, "isin_growth":1, ..., "nav_date":7}
    FROM (SELECT source_file, COUNT(*) AS header_field_count
          FROM header_fields GROUP BY source_file) c
    LEFT JOIN (SELECT source_file, OBJECT_AGG(field, col_index::VARIANT) AS col_pos
               FROM header_fields WHERE field IS NOT NULL GROUP BY source_file) p
      ON p.source_file = c.source_file
),

-- Step 3b: keep only data lines, cut them on ';', attach their file's map.
data AS (
    SELECT
        c.source_name, c.source_file, c.file_row_num, c.loaded_at, c.line_text,
        c.category_line, c.fund_house,
        h.col_pos, h.header_field_count,
        SPLIT(c.line_text, ';') AS parts
    FROM ctx c
    LEFT JOIN header_map h ON h.source_file = c.source_file
    WHERE c.line_type = 'data'
),

-- Step 3c: pick each field BY NAME (col_pos:nav is "the position of nav in this
-- file"), then CLEAN it: trim, and '' or '-' become NULL.
raw_fields AS (
    SELECT
        d.*,
        ARRAY_SIZE(parts)                                                       AS field_count,
        STAGING.CLEAN(GET(parts, col_pos:scheme_code::INT)::STRING)             AS scheme_code_raw,
        STAGING.CLEAN(GET(parts, col_pos:nav::INT)::STRING)                     AS nav_raw,
        STAGING.CLEAN(GET(parts, col_pos:nav_date::INT)::STRING)                AS nav_date_raw,
        STAGING.CLEAN(GET(parts, col_pos:fund_name::INT)::STRING)               AS fund_name,
        STAGING.CLEAN(GET(parts, col_pos:nav_name::INT)::STRING)                AS nav_name,
        UPPER(STAGING.CLEAN(GET(parts, col_pos:plan_name::INT)::STRING))        AS plan_name,
        UPPER(STAGING.CLEAN(GET(parts, col_pos:option_name::INT)::STRING))      AS option_name,
        STAGING.CLEAN(GET(parts, col_pos:isin_growth::INT)::STRING)             AS isin_growth,
        STAGING.CLEAN(GET(parts, col_pos:isin_reinvest::INT)::STRING)           AS isin_reinvest
    FROM data d
),

-- Step 3d: convert types with TRY_ (NULL instead of an error), and split the
-- category line 'Open Ended Schemes ( Money Market )' into its two parts,
-- trimming the spaces inside the brackets.
typed AS (
    SELECT
        r.*,
        TRY_TO_NUMBER(scheme_code_raw)                                          AS scheme_code,
        TRY_TO_DECIMAL(nav_raw, 20, 6)                                          AS nav,
        TRY_TO_DATE(nav_date_raw, 'DD-MON-YYYY')                                AS nav_date,
        TRIM(REGEXP_SUBSTR(category_line, '^[^(]*'))                            AS scheme_type,
        TRIM(COALESCE(REGEXP_SUBSTR(category_line, '[(](.*)[)]', 1, 1, 'e', 1),
                      category_line))                                           AS category
    FROM raw_fields r
)

-- Step 4: decide each line's fate. NULL reason = good row. The first failing
-- check wins. Note the pairs: "_MISSING" means the field was never there
-- (raw is NULL); "_NOT_NUMERIC"/"_INVALID" means it was there but wouldn't convert.
SELECT
    source_name, source_file, file_row_num, loaded_at, line_text,
    scheme_code, nav_date, nav,
    fund_house, scheme_type, category,
    fund_name, nav_name, plan_name, option_name, isin_growth, isin_reinvest,
    CASE
        WHEN col_pos IS NULL                         THEN 'NO_HEADER_FOR_FILE'
        WHEN col_pos:scheme_code IS NULL
          OR col_pos:nav IS NULL
          OR col_pos:nav_date IS NULL                THEN 'HEADER_UNRECOGNISED'
        WHEN field_count <> header_field_count       THEN 'WRONG_FIELD_COUNT'
        WHEN scheme_code IS NULL                     THEN 'SCHEME_CODE_INVALID'
        WHEN nav_raw IS NULL                         THEN 'NAV_MISSING'
        WHEN nav IS NULL                             THEN 'NAV_NOT_NUMERIC'
        WHEN nav_date_raw IS NULL                    THEN 'DATE_MISSING'
        WHEN nav_date IS NULL                        THEN 'DATE_INVALID'
        WHEN fund_house IS NULL OR category IS NULL  THEN 'NO_HEADING_ABOVE'
    END AS quarantine_reason
FROM typed;


-- -----------------------------------------------------------------------------
-- 2. Scratch copy of one run's view output.
-- The procedure reads the result three times (counts, quarantine, merge).
-- Computing the view once and storing it is cheaper, and you can query it
-- afterwards to see exactly what the last run produced.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TRANSIENT TABLE AMFI_NAV.STAGING.PARSE_OUTPUT AS
SELECT * FROM AMFI_NAV.STAGING.V_PARSE WHERE FALSE;


-- -----------------------------------------------------------------------------
-- 3. The procedure: one call = one batch, all or nothing.
--    CALL AMFI_NAV.STAGING.PARSE_NAV('navhistory');  -- all history lines
--    CALL AMFI_NAV.STAGING.PARSE_NAV('navall');      -- new nightly lines from the stream
--
-- Why one explicit transaction: the stream's bookmark only moves when the
-- transaction that read it commits. If any step fails, ROLLBACK undoes every
-- write AND leaves the bookmark where it was, so the next run retries the same rows.
--
-- Not meant to run twice at the same time (both would use PARSE_INPUT).
-- The task never overlaps itself; just don't run 'navhistory' by hand while the
-- task is running.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE AMFI_NAV.STAGING.PARSE_NAV(P_SOURCE STRING)
RETURNS STRING
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
DECLARE
    n_lines   INTEGER DEFAULT 0;
    n_data    INTEGER DEFAULT 0;
    n_valid   INTEGER DEFAULT 0;
    n_bad     INTEGER DEFAULT 0;
    n_merged  INTEGER DEFAULT 0;
    bad_source EXCEPTION (-20001, 'P_SOURCE must be ''navall'' or ''navhistory''');
BEGIN
    IF (P_SOURCE NOT IN ('navall', 'navhistory')) THEN
        RAISE bad_source;
    END IF;

    BEGIN TRANSACTION;

    -- Fill the work table with this batch's lines.
    DELETE FROM AMFI_NAV.STAGING.PARSE_INPUT;
    IF (P_SOURCE = 'navall') THEN
        INSERT INTO AMFI_NAV.STAGING.PARSE_INPUT (source_name, source_file, file_row_num, loaded_at, line_text)
        SELECT 'navall', source_file, file_row_num, loaded_at, line_text
        FROM AMFI_NAV.RAW.NAVALL_LINES_STREAM;
    ELSE
        INSERT INTO AMFI_NAV.STAGING.PARSE_INPUT (source_name, source_file, file_row_num, loaded_at, line_text)
        SELECT 'navhistory', source_file, file_row_num, loaded_at, line_text
        FROM AMFI_NAV.RAW.NAVHISTORY_LINES;
    END IF;
    n_lines := SQLROWCOUNT;

    -- Steps 1-4, computed once.
    DELETE FROM AMFI_NAV.STAGING.PARSE_OUTPUT;
    INSERT INTO AMFI_NAV.STAGING.PARSE_OUTPUT SELECT * FROM AMFI_NAV.STAGING.V_PARSE;

    SELECT COUNT(*),
           COUNT_IF(quarantine_reason IS NULL),
           COUNT_IF(quarantine_reason IS NOT NULL)
      INTO :n_data, :n_valid, :n_bad
      FROM AMFI_NAV.STAGING.PARSE_OUTPUT;

    -- Step 4: failures to quarantine. MERGE on the line's address, so re-parsing
    -- the same file never stores the same bad line twice.
    MERGE INTO AMFI_NAV.STAGING.NAV_QUARANTINE t
    USING (SELECT * FROM AMFI_NAV.STAGING.PARSE_OUTPUT WHERE quarantine_reason IS NOT NULL) s
       ON t.source_file = s.source_file AND t.file_row_num = s.file_row_num
    WHEN NOT MATCHED THEN INSERT
        (source_name, source_file, file_row_num, line_text, quarantine_reason, loaded_at, quarantined_at)
    VALUES
        (s.source_name, s.source_file, s.file_row_num, s.line_text, s.quarantine_reason, s.loaded_at, CURRENT_TIMESTAMP());

    -- Step 5: one row per scheme per date.
    --   Inside the batch: QUALIFY keeps only the most recently loaded version.
    --   Against what's stored: update only if the incoming row is newer.
    --   Rule: the most recently LOADED file wins, whichever source it came from.
    --   (Your open history-vs-daily decision would change these two ORDER BY /
    --   comparison lines, e.g. by ranking source_name first.)
    --   Names: each source carries only one of fund_name / nav_name, so COALESCE
    --   keeps the other one if an earlier row had it. You get both names, and
    --   the "which name" decision moves to the dbt dimension.
    MERGE INTO AMFI_NAV.STAGING.NAV_PARSED t
    USING (
        SELECT *
        FROM AMFI_NAV.STAGING.PARSE_OUTPUT
        WHERE quarantine_reason IS NULL
        QUALIFY ROW_NUMBER() OVER (
            PARTITION BY scheme_code, nav_date
            ORDER BY COALESCE(loaded_at, '1970-01-01'::TIMESTAMP_LTZ) DESC,
                     source_file DESC, file_row_num DESC) = 1
    ) s
       ON t.scheme_code = s.scheme_code AND t.nav_date = s.nav_date
    WHEN MATCHED
     AND COALESCE(s.loaded_at, '1970-01-01'::TIMESTAMP_LTZ)
       > COALESCE(t.loaded_at, '1970-01-01'::TIMESTAMP_LTZ) THEN UPDATE SET
        nav           = s.nav,
        fund_house    = s.fund_house,
        scheme_type   = s.scheme_type,
        category      = s.category,
        fund_name     = COALESCE(s.fund_name, t.fund_name),
        nav_name      = COALESCE(s.nav_name,  t.nav_name),
        plan_name     = s.plan_name,
        option_name   = s.option_name,
        isin_growth   = s.isin_growth,
        isin_reinvest = s.isin_reinvest,
        source_name   = s.source_name,
        source_file   = s.source_file,
        file_row_num  = s.file_row_num,
        loaded_at     = s.loaded_at,
        parsed_at     = CURRENT_TIMESTAMP()
    -- The incoming row is older, so its NAV doesn't win, but it may carry the
    -- name the stored row lacks (e.g. history parsed first, then older daily files).
    WHEN MATCHED
     AND ((t.fund_name IS NULL AND s.fund_name IS NOT NULL)
       OR (t.nav_name  IS NULL AND s.nav_name  IS NOT NULL)) THEN UPDATE SET
        fund_name     = COALESCE(t.fund_name, s.fund_name),
        nav_name      = COALESCE(t.nav_name,  s.nav_name)
    WHEN NOT MATCHED THEN INSERT
        (scheme_code, nav_date, nav, fund_house, scheme_type, category, fund_name, nav_name,
         plan_name, option_name, isin_growth, isin_reinvest,
         source_name, source_file, file_row_num, loaded_at, parsed_at)
    VALUES
        (s.scheme_code, s.nav_date, s.nav, s.fund_house, s.scheme_type, s.category, s.fund_name, s.nav_name,
         s.plan_name, s.option_name, s.isin_growth, s.isin_reinvest,
         s.source_name, s.source_file, s.file_row_num, s.loaded_at, CURRENT_TIMESTAMP());
    n_merged := SQLROWCOUNT;

    INSERT INTO AMFI_NAV.STAGING.PARSE_RUNS
        (run_at, source_name, lines_in, data_lines, valid_lines, quarantined_lines, rows_merged)
    VALUES
        (CURRENT_TIMESTAMP(), :P_SOURCE, :n_lines, :n_data, :n_valid, :n_bad, :n_merged);

    COMMIT;

    RETURN P_SOURCE || ': ' || n_lines || ' lines in, ' || n_data || ' data lines, '
        || n_valid || ' valid, ' || n_bad || ' quarantined, ' || n_merged || ' rows merged';

EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        RAISE;
END;
$$;