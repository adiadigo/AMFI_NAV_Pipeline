-- dim_scheme: SCD Type 2. One row per VERSION of a scheme.
-- A new version starts whenever the scheme's name, category or fund house changes.
--
-- STUDY: why a model and not a dbt snapshot?
-- A snapshot only sees changes from the day it first runs. NAV_PARSED already
-- holds a dated row for every scheme for every day of two years, so the changes
-- are already in the data. This model finds them with "gaps and islands":
--   1. compare each row with the previous one   -> mark where something changed
--   2. running sum of those marks               -> version 1, 2, 3 ...
--   3. GROUP BY scheme + version                -> one row per version
--
-- THE TRAP (why step 1 compares within one source only):
-- the two AMFI files describe the same scheme differently.
--   history file: NAV Name = 'ABC Flexi Cap Fund - Direct Plan - Growth', Plan/Option often blank
--   daily file:   Scheme Name = 'ABC Flexi Cap Fund', Plan = 'Direct Plan', Option = 'Growth Option'
-- Comparing a history row with a daily row would call the format switch a rename,
-- for EVERY scheme, on the day the daily feed took over. So each row is compared
-- only with the previous row FROM THE SAME FILE TYPE (partition by source_name).
-- Cost of this choice: a real rename on exactly the switch day goes unseen.
--  
-- Tracked (a change makes a new version): name, category, fund house.
-- Not tracked (latest value in the version is kept): plan, option, ISINs.
-- A scheme code is one plan + option, so those shouldn't change; when they
-- "change" it's almost always the two files formatting them differently.

with nav as (

    select
        scheme_code,
        nav_date,
        source_name,
        fund_house_key,
        category_key,
        scheme_base_name,
        scheme_full_name,
        plan_name,
        option_name,
        isin_growth,
        isin_reinvest,

        -- The name THIS row's file reports, normalised so that case and double
        -- spaces don't count as renames.
        upper(regexp_replace(
            iff(source_name = 'navhistory', scheme_full_name, scheme_base_name),
            ' +', ' '))                                         as tracked_name

    from {{ ref('stg_parser__nav') }}

),

-- Step 1: what did the same file say about this scheme last time?
-- IGNORE NULLS skips blank values, so a name missing for one day isn't a rename.
compared as (

    select
        *,
        lag(fund_house_key) ignore nulls over (
            partition by scheme_code, source_name order by nav_date)    as prev_fund_house_key,
        lag(category_key) ignore nulls over (
            partition by scheme_code, source_name order by nav_date)    as prev_category_key,
        lag(tracked_name) ignore nulls over (
            partition by scheme_code, source_name order by nav_date)    as prev_tracked_name
    from nav

),

-- Mark the first row of each version with a 1.
-- If either side is NULL, `a <> b` is NULL, not true, so it falls through to 0.
-- That's what makes "the first row from a new file type" a non-change.
flagged as (

    select
        *,
        case
            when fund_house_key <> prev_fund_house_key then 1
            when category_key   <> prev_category_key   then 1
            when tracked_name   <> prev_tracked_name   then 1
            else 0
        end                                                             as is_change
    from compared

),

-- Step 2: running total of the marks = version number. The first row is
-- version 1 (the + 1), and every later change bumps it.
numbered as (

    select
        *,
        1 + sum(is_change) over (
            partition by scheme_code order by nav_date
            rows between unbounded preceding and current row)           as version_number
    from flagged

),

-- Step 3: collapse each island into one row.
-- MAX_BY(x, nav_date) = "x on the latest date". Wrapping the date in
-- IFF(x IS NOT NULL, nav_date, NULL) makes it "the latest NON-NULL x": rows
-- whose date became NULL are skipped by MAX_BY.
versions as (

    select
        scheme_code,
        version_number,
        min(nav_date)                                                   as valid_from,
        max(nav_date)                                                   as last_nav_date,
        count(*)                                                        as nav_days,
        max_by(fund_house_key,   nav_date)                              as fund_house_key,
        max_by(category_key,     nav_date)                              as category_key,
        max_by(scheme_full_name, iff(scheme_full_name is not null, nav_date, null)) as scheme_full_name,
        max_by(scheme_base_name, iff(scheme_base_name is not null, nav_date, null)) as scheme_base_name,
        max_by(plan_name,        iff(plan_name        is not null, nav_date, null)) as plan_name,
        max_by(option_name,      iff(option_name      is not null, nav_date, null)) as option_name,
        max_by(isin_growth,      iff(isin_growth      is not null, nav_date, null)) as isin_growth,
        max_by(isin_reinvest,    iff(isin_reinvest    is not null, nav_date, null)) as isin_reinvest
    from numbered
    group by scheme_code, version_number

)

select
    -- One key per version. valid_from is fixed once a version exists, so the
    -- key stays the same on every rebuild (unless older history is re-fetched).
    md5(scheme_code::varchar || '|' || to_char(valid_from, 'YYYY-MM-DD'))   as scheme_version_key,
    scheme_code,
    version_number,

    -- Display name. The history name is already complete. A version seen only in
    -- the daily file has a short name, so add plan and option to it:
    -- 'ABC Flexi Cap Fund' -> 'ABC Flexi Cap Fund - Direct Plan - Growth Option'.
    -- ARRAY_CONSTRUCT_COMPACT drops NULLs (CONCAT_WS would return NULL instead).
    coalesce(
        scheme_full_name,
        array_to_string(array_construct_compact(
            scheme_base_name, initcap(plan_name), initcap(option_name)), ' - ')
    )                                                                   as scheme_name,
    scheme_full_name,
    scheme_base_name,
    fund_house_key,
    category_key,
    plan_name,
    option_name,
    isin_growth,
    isin_reinvest,

    -- ── the SCD2 columns ──────────────────────────────────────────────────
    -- valid_to = the day before the next version starts, so every calendar day
    -- (weekends included) belongs to exactly one version. The current version
    -- runs to 9999-12-31: a convention that keeps BETWEEN joins simple (no NULLs).
    valid_from,
    coalesce(
        dateadd(day, -1, lead(valid_from) over (partition by scheme_code order by version_number)),
        '9999-12-31'::date
    )                                                                   as valid_to,
    lead(valid_from) over (partition by scheme_code order by version_number) is null
                                                                        as is_current,
    last_nav_date,
    nav_days

from versions
