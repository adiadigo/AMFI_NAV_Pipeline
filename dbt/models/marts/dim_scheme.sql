-- dim_scheme: one row per scheme_code, carrying its LATEST attributes.
--
-- STUDY: this is a Type 1 dimension: when a scheme is renamed or recategorised,
-- the row is overwritten and the old value is gone. The project plan swaps this
-- for SCD2 (dbt snapshots) later; for this week, Type 1 is enough to test keys.
--
-- OPEN DECISION (from the parser note): which name is "the" scheme name.
-- Default here: keep both, and scheme_name prefers the full history name.

with nav as (

    select * from {{ ref('stg_parser__nav') }}

),

latest as (

    select
        scheme_code,
        fund_house_key,
        category_key,
        plan_name,
        option_name,
        isin_growth,
        isin_reinvest,

        -- Each source fills only one of the two name columns, and the newest row
        -- usually comes from the daily file (no full name). So take the last
        -- NON-NULL value of each name across the scheme's whole history.
        last_value(scheme_base_name) ignore nulls over (
            partition by scheme_code order by nav_date, loaded_at
            rows between unbounded preceding and unbounded following
        )                                                       as scheme_base_name,
        last_value(scheme_full_name) ignore nulls over (
            partition by scheme_code order by nav_date, loaded_at
            rows between unbounded preceding and unbounded following
        )                                                       as scheme_full_name,

        min(nav_date) over (partition by scheme_code)          as first_nav_date,
        max(nav_date) over (partition by scheme_code)          as last_nav_date

    from nav
    -- Keep one row per scheme: its most recent NAV row. QUALIFY filters AFTER
    -- the window functions above have been computed over all the scheme's rows.
    qualify row_number() over (
        partition by scheme_code order by nav_date desc, loaded_at desc
    ) = 1

)

select
    scheme_code,
    coalesce(scheme_full_name, scheme_base_name)   as scheme_name,
    scheme_base_name,
    scheme_full_name,
    fund_house_key,
    category_key,
    plan_name,
    option_name,
    isin_growth,
    isin_reinvest,
    first_nav_date,
    last_nav_date
from latest
