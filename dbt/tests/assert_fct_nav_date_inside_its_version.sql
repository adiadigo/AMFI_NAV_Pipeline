-- Each fact row's NAV date falls inside the date range of the version it points to.
--
-- STUDY: why this can fail when the relationships test passes. The fact table is
-- incremental, so old rows keep the version key they got on the day they were
-- built. If dim_scheme is later re-cut (e.g. re-fetched history reveals an older
-- rename), the old key still exists, but no longer covers that date.
-- Fix when it fails: dbt build --select fct_nav_daily --full-refresh

select
    f.nav_id,
    f.nav_date,
    s.valid_from,
    s.valid_to
from {{ ref('fct_nav_daily') }} f
join {{ ref('dim_scheme') }} s
  on s.scheme_version_key = f.scheme_version_key
where f.nav_date not between s.valid_from and s.valid_to
