-- Every scheme has exactly one current version.
-- STUDY: a singular test is just a SELECT in tests/. It returns the rows that
-- BREAK the rule; zero rows = pass. Same idea as the built-in tests, written by hand.

select
    scheme_code,
    count_if(is_current) as current_versions
from {{ ref('dim_scheme') }}
group by scheme_code
having count_if(is_current) <> 1
