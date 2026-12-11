-- Path: models/marts/facts/fct_ad_performance_daily.sql
-- Grain: one row per platform, ad_id and ad_date.


{{
    config(
        materialized='incremental',
        incremental_strategy='merge',
        unique_key='ad_performance_key',
        on_schema_change='fail'
    )
}}

with source as (

    select unioned.*
    from {{ ref('int_ads__ad_stats_unioned') }} as unioned

    {% if is_incremental() %}
        -- Reprocess the last N days so restated platform numbers are merged in.
        where unioned.ad_date >= (
            select
                date_sub(
                    max(loaded.ad_date), {{ var('lookback_days', 3) }}
                )
            from {{ this }} as loaded
        )
    {% endif %}

),

final as (

    select
        {{ dbt_utils.generate_surrogate_key(['platform', 'ad_id', 'ad_date']) }} as ad_performance_key,
        {{ dbt_utils.generate_surrogate_key(['platform', 'campaign_id']) }}      as campaign_key,
        platform,
        ad_id,
        ad_date,
        campaign_id,
        ad_group_id,
        currency_code,
        spend,
        spend_eur,
        impressions,
        clicks,
        is_clicks_reported,
        -- when this row was last written
        current_timestamp()                                                      as _loaded_at
    from source

)

select * from final
