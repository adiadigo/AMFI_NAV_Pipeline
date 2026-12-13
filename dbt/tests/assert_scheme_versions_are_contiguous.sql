-- A scheme's versions tile the calendar: no gaps, no overlaps.
-- Each version must end the day before the next one starts, and never end before it starts.
-- If this fails, a date could match two versions (duplicate fact rows) or none (NULL key).

with v as (

    select
        scheme_code,
        version_number,
        valid_from,
        valid_to,
        lead(valid_from) over (partition by scheme_code order by version_number) as next_valid_from
    from {{ ref('dim_scheme') }}

)

select *
from v
where valid_to < valid_from
   or (next_valid_from is not null and valid_to <> dateadd(day, -1, next_valid_from))
