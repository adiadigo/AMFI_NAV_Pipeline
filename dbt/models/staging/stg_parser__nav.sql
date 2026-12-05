-- stg_parser__nav: one row per scheme per date, renamed and tidied.
--
-- STUDY: a dbt model is ONLY a SELECT. No CREATE, no INSERT. dbt wraps it in
--   CREATE OR REPLACE VIEW <db>.<schema>.stg_parser__nav AS ( ...this... )
-- because dbt_project.yml says staging models are views. Look at the compiled
-- SQL in the workspace (Compile button) to see exactly what dbt sends.
--
-- Rule for staging models: rename, retype, tidy. No joins, no business logic.
-- One staging model per source table. That rule is a convention, not a law,
-- but it keeps "what the source said" separate from "what we decided it means".

with source as (

    select * from {{ source('parser', 'nav_parsed') }}

),

renamed as (

    select
        -- ── keys ───────────────────────────────────────────────────────────
        -- One column that identifies the row, so a plain `unique` test can check
        -- the grain. (dbt's built-in unique test only takes one column.)
        scheme_code::varchar || '|' || to_char(nav_date, 'YYYY-MM-DD')      as nav_id,
        scheme_code,
        nav_date,

        -- Hash keys for the dimensions. Computed HERE, once, so the dims and
        -- every future fact table get identical keys from identical rules.
        -- upper() so 'HDFC Mutual Fund' and 'Hdfc Mutual Fund' collapse to one.
        -- STUDY: md5 keys are a convention (dbt_utils.generate_surrogate_key does
        -- the same thing). The necessity is just "one stable, single-column key".
        md5(upper(trim(fund_house)))                                         as fund_house_key,
        md5(upper(trim(coalesce(scheme_type, ''))) || '|'
            || upper(trim(category)))                                        as category_key,

        -- ── measure ────────────────────────────────────────────────────────
        nav                                                                  as nav_value,

        -- ── attributes ────────────────────────────────────────────────────
        trim(fund_house)                                                     as fund_house_name,
        trim(scheme_type)                                                    as scheme_type,
        trim(category)                                                       as category_name,
        trim(fund_name)                                                      as scheme_base_name,  -- daily 'Scheme Name'
        trim(nav_name)                                                       as scheme_full_name,  -- history 'NAV Name'
        plan_name,
        option_name,
        isin_growth,
        isin_reinvest,

        -- ── lineage: where this row came from ──────────────────────────────
        source_name,
        source_file,
        loaded_at,
        parsed_at

    from source

)

select * from renamed
