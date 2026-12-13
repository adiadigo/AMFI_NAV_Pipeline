-- Every NAV in staging made it into the fact table. Catches an incremental
-- filter that skips rows (the classic incremental bug: data silently missing).

select s.nav_id
from {{ ref('stg_parser__nav') }} s
left join {{ ref('fct_nav_daily') }} f
  on f.nav_id = s.nav_id
where f.nav_id is null
