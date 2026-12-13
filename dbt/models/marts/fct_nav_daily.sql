-- fct_nav_daily: one NAV per scheme per day, linked to the scheme version true that day.
--
-- STUDY: "incremental" means dbt does NOT rebuild this table from scratch each run.
--   First run (or --full-refresh): CREATE TABLE ... AS (the whole SELECT).
--   Later runs: run the SELECT for NEW rows only (the is_incremental() block),
--               then MERGE them in on nav_id: new nav_id -> insert, known nav_id -> update.
-- The dims stay full rebuilds: they're small, and rebuilding is simpler.
-- This table grows by ~15,000 rows a night forever, so it's the one worth the trouble.
--
-- on_schema_change='fail': if you add a column here, the next incremental run
-- stops instead of guessing. Fix: dbt build --select fct_nav_daily --full-refresh

{{ config(
    materialized = 'incremental',
    unique_key = 'nav_id',
    incremental_strategy = 'merge',
    on_schema_change = 'fail'
) }}

with nav as (

    select
        nav_id,
        scheme_code,
        nav_date,
        nav_value,
        source_name,
        loaded_at,
        parsed_at
    from {{ ref('stg_parser__nav') }}

    {% if is_incremental() %}
    -- "New" = parsed after the newest row already in this table, minus a day.
    -- Why parsed_at, not loaded_at: loaded_at is when Snowpipe STARTED reading a
    -- file, and a file can finish loading after a later one. Its rows could then
    -- arrive with a loaded_at older than what we've already seen, and be skipped
    -- forever. parsed_at is stamped by the parser run, which happens in order.
    -- Why minus a day: cheap insurance. Re-merging a day of rows changes nothing.
    -- {{ this }} = this model's own table, as it exists right now.
    where parsed_at > (
        select coalesce(dateadd(day, -1, max(parsed_at)), '1900-01-01'::timestamp_ltz)
        from {{ this }}
    )
    {% endif %}

),

versions as (

    select
        scheme_version_key,
        scheme_code,
        valid_from,
        valid_to,
        fund_house_key,
        category_key
    from {{ ref('dim_scheme') }}

)

select
    n.nav_id,
    n.scheme_code,
    n.nav_date,                     -- joins to dim_date.date_key

    -- The version whose date range contains this NAV's date.
    -- Fund house and category come from that version too, so a 2025 NAV is
    -- grouped under the category the scheme had in 2025, not today's.
    v.scheme_version_key,
    v.fund_house_key,
    v.category_key,

    n.nav_value,

    n.source_name,
    n.loaded_at,
    n.parsed_at

from nav n
-- LEFT join on purpose: if a NAV ever finds no version, the row is kept with a
-- NULL key and the not_null test fails loudly. An inner join would drop the row
-- silently, and you'd never know a NAV went missing.
left join versions v
    on  v.scheme_code = n.scheme_code
    and n.nav_date between v.valid_from and v.valid_to
