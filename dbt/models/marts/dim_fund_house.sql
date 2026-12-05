-- dim_fund_house: one row per fund house (AMC).
--
-- STUDY: {{ ref('stg_parser__nav') }} does two jobs at once:
--   1. It becomes the right schema for the current target (DBT_DEV_STG in dev,
--      DBT_CI_STG in CI). Hard-coding the name would make CI read dev's data.
--   2. It tells dbt "build stg_parser__nav before this". That's how dbt knows
--      the order without you writing one.

with nav as (

    select * from {{ ref('stg_parser__nav') }}

)

select
    fund_house_key,
    -- Keys are built from upper(name), so two spellings that differ only in case
    -- share a key. Keep the most recently seen spelling as the display name.
    max_by(fund_house_name, nav_date)   as fund_house_name,
    count(distinct scheme_code)         as scheme_count,
    min(nav_date)                       as first_nav_date,
    max(nav_date)                       as last_nav_date
from nav
group by fund_house_key
