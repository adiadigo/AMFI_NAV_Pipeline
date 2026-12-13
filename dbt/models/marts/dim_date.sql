-- dim_date: one row per calendar day, from the first NAV date to the end of next year.
--
-- STUDY: why a date table at all, when nav_date is already a date?
--   1. Questions like "returns by quarter" or "Indian fiscal year" need year,
--      quarter and FY columns. Computing them in every query repeats work and
--      invites mistakes. Compute once here, join everywhere.
--   2. The fact table only has dates that HAVE a NAV. Holidays are missing rows,
--      and "a missing row" can't carry a flag. This table has every day, so a
--      holiday is a row with is_trading_day = false.
--
-- is_trading_day is learned from the data, not from an exchange holiday list:
-- a day counts when at least half as many schemes published a NAV as on the
-- busiest day.
-- Why not "any NAV at all"? Liquid and overnight funds publish NAVs on some
-- weekends and holidays too, so "any NAV" would mark Sundays as trading days.
-- Dates before real coverage starts, and future dates, are NULL: unknown, not false.

with nav_days as (

    select
        nav_date,
        count(*)                          as schemes_with_nav
    from {{ ref('stg_parser__nav') }}
    group by nav_date

),

bounds as (

    select
        min(nav_date)                                       as first_date,
        max(nav_date)                                       as last_nav_date,
        last_day(dateadd(year, 1, current_date()), 'year')  as end_date,
        -- The busiest day. A day can't have more rows than there are schemes,
        -- so old leftover dates can't drag this number around.
        -- (A median was tried first: hundreds of old dates holding 1-3 stale rows
        -- each outnumbered the real days, pulled the median down to ~3, and every
        -- weekend with a few liquid-fund NAVs passed as a trading day.)
        max(schemes_with_nav)                               as busiest_day_schemes
    from nav_days

),

-- Real coverage starts at the first day with a full set of NAVs. Earlier dates
-- exist only because closed schemes keep their last NAV date (2008, 2015, ...).
coverage as (

    select min(n.nav_date)                                  as coverage_start
    from nav_days n
    cross join bounds b
    where n.schemes_with_nav >= 0.5 * b.busiest_day_schemes

),

-- One row per day. GENERATOR makes N empty rows; ROW_NUMBER turns them into
-- 0, 1, 2, ... day offsets. (SEQ4() alone can skip numbers, so don't use it as a counter.)
-- 20,000 days is about 55 years. Old closed schemes can carry very old dates,
-- so leave room. The WHERE below trims the excess; empty rows cost nothing.
spine as (

    select
        dateadd(day, row_number() over (order by seq4()) - 1, b.first_date)  as date_key
    from bounds b,
         table(generator(rowcount => 20000))

),

days as (

    select
        s.date_key,
        coalesce(n.schemes_with_nav, 0)                     as schemes_with_nav,
        case
            when s.date_key < c.coverage_start or s.date_key > b.last_nav_date
                then null                                   -- no real data: unknown
            else coalesce(n.schemes_with_nav, 0) >= 0.5 * b.busiest_day_schemes
        end                                                 as is_trading_day
    from spine s
    cross join bounds b
    cross join coverage c
    left join nav_days n on n.nav_date = s.date_key
    where s.date_key <= b.end_date

)

select
    date_key,

    -- ── calendar ───────────────────────────────────────────────────────────
    year(date_key)                                  as year,
    quarter(date_key)                               as quarter,
    month(date_key)                                 as month,
    monthname(date_key)                             as month_name,       -- 'Jan'
    weekiso(date_key)                               as iso_week,
    dayofweekiso(date_key)                          as day_of_week,      -- 1 = Mon ... 7 = Sun
    dayname(date_key)                               as day_name,         -- 'Mon'
    dayofweekiso(date_key) in (6, 7)                as is_weekend,
    date_trunc(month, date_key)                     as month_start,
    date_key = last_day(date_key)                   as is_month_end,

    -- Indian financial year runs April to March. Convention: name it by the
    -- year it ENDS in, so 1 Apr 2026 - 31 Mar 2027 is FY 2027 ("FY27").
    year(dateadd(month, 9, date_key))               as fiscal_year,

    -- ── trading days ──────────────────────────────────────────────────────
    schemes_with_nav,
    is_trading_day,

    -- The most recent trading day on or before this date. Week 11's returns need
    -- this: "NAV one month ago" on a Sunday means the NAV of the Friday before.
    last_value(iff(is_trading_day, date_key, null)) ignore nulls over (
        order by date_key
        rows between unbounded preceding and current row
    )                                               as last_trading_day

from days
