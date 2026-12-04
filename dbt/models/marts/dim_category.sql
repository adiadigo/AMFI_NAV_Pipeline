-- dim_category: one row per (scheme_type, category).
-- e.g. scheme_type 'Open Ended Schemes', category 'Equity Scheme - Large Cap Fund'

with nav as (

    select * from {{ ref('stg_parser__nav') }}

),

categories as (

    select
        category_key,
        max_by(scheme_type, nav_date)    as scheme_type,
        max_by(category_name, nav_date)  as category_name,
        min(nav_date)                    as first_nav_date,
        max(nav_date)                    as last_nav_date
    from nav
    group by category_key

)

select
    category_key,
    scheme_type,
    category_name,
    -- 'Equity Scheme - Large Cap Fund' -> 'Equity Scheme' + 'Large Cap Fund'.
    -- Older categories like 'Income' have no ' - ', so sub_category is NULL.
    nullif(trim(split_part(category_name, ' - ', 1)), '')   as asset_class,
    nullif(trim(split_part(category_name, ' - ', 2)), '')   as sub_category,
    first_nav_date,
    last_nav_date
from categories
