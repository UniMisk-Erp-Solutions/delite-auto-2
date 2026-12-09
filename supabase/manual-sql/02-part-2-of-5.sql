-- Store backend - SQL part 2 of 5. Run the parts in order, each one once.
-- Contains 27 migrations: 20260921100300 .. 20261022190000

-- ===== 20260921100300_analytics_reporting_commerce.sql =====
-- Analytics reporting, part 2: products / carts / search / recommendations / journeys / insights /
-- maintenance. Same conventions as part 1 (SECURITY DEFINER + role check first; cohort-by-session-
-- start periods; cart metrics by last activity; test + internal traffic excluded by default).
--
-- Role matrix (documented in delite-analytics.md):
--   aggregates ............ owner, admin, analytics
--   cart lists / journeys .. owner, admin, analytics, support   (need-to-know for follow-up)
--   customer identity ...... full name/email/phone only for owner, admin, support (masked otherwise)
--   customer journey ....... owner, admin, support
--   maintenance ............ owner, admin (test-data purge / internal visitors); owner (retention purge)

-- ---------------------------------------------------------------------------------------------
-- Products
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_products(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb, p_limit integer default 500)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select id, visitor_id from private.analytics_sessions_in(p_start, p_end, p_filters)),
  ev as (
    select e.* from public.analytics_events e
     where e.session_id in (select id from sess) and e.odoo_template_id is not null),
  ev_agg as (
    select odoo_template_id as t,
      count(*) filter (where event_name = 'product_view') as views,
      count(distinct visitor_id) filter (where event_name = 'product_view') as unique_viewers,
      count(distinct session_id) filter (where event_name = 'product_view') as view_sessions,
      count(*) filter (where event_name = 'add_to_cart') as adds,
      coalesce(sum(quantity) filter (where event_name = 'add_to_cart'), 0) as units_added,
      count(distinct session_id) filter (where event_name = 'add_to_cart') as add_sessions,
      count(*) filter (where event_name = 'remove_from_cart') as removes,
      count(*) filter (where event_name = 'wishlist_add') as wishlist_adds,
      count(*) filter (where event_name = 'recommendation_impression') as rec_impressions,
      count(*) filter (where event_name = 'recommendation_click') as rec_clicks,
      count(*) filter (where event_name = 'recommendation_add_to_cart') as rec_adds
    from ev group by odoo_template_id),
  cart_agg as (
    select ci.odoo_template_id as t,
      count(distinct c.id) filter (where c.checkout_started_at is not null) as checkout_carts,
      count(distinct c.id) filter (where c.status = 'abandoned') as abandoned_carts,
      coalesce(sum(ci.observed_line_value) filter (where c.status = 'abandoned'), 0) as abandoned_value
    from private.analytics_carts_in(p_start, p_end, p_filters) c
    join public.analytics_cart_items ci on ci.cart_id = c.id and ci.removed_at is null
    group by ci.odoo_template_id),
  ord_agg as (
    select oi.odoo_template_id as t, count(distinct oi.order_id) as orders, sum(oi.quantity) as units_sold,
           coalesce(sum(oi.observed_line_value), 0) as revenue
      from public.analytics_order_items oi where oi.session_id in (select id from sess) group by oi.odoo_template_id),
  keys as (select t from ev_agg union select t from cart_agg union select t from ord_agg)
  select coalesce(jsonb_agg(to_jsonb(r) order by r.views desc, r.adds desc), '[]'::jsonb) into res
  from (
    select k.t as odoo_template_id,
      coalesce(e.views, 0) as views, coalesce(e.unique_viewers, 0) as unique_viewers, coalesce(e.view_sessions, 0) as view_sessions,
      coalesce(e.adds, 0) as adds, coalesce(e.units_added, 0) as units_added, coalesce(e.add_sessions, 0) as add_sessions,
      coalesce(e.removes, 0) as removes, coalesce(e.wishlist_adds, 0) as wishlist_adds,
      coalesce(c.checkout_carts, 0) as checkout_carts, coalesce(c.abandoned_carts, 0) as abandoned_carts,
      coalesce(c.abandoned_value, 0) as abandoned_value,
      coalesce(o.orders, 0) as orders, coalesce(o.units_sold, 0) as units_sold, coalesce(o.revenue, 0) as revenue,
      coalesce(e.rec_impressions, 0) as rec_impressions, coalesce(e.rec_clicks, 0) as rec_clicks, coalesce(e.rec_adds, 0) as rec_adds
    from keys k
    left join ev_agg e on e.t = k.t left join cart_agg c on c.t = k.t left join ord_agg o on o.t = k.t
    order by coalesce(e.views, 0) desc, coalesce(e.adds, 0) desc
    limit p_limit) r;
  return res;
end;
$$;

create or replace function public.admin_analytics_product_detail(
  p_template_id integer, p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb,
  p_tz text default 'Asia/Kolkata')
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select * from private.analytics_sessions_in(p_start, p_end, p_filters)),
  ev as (select e.* from public.analytics_events e where e.session_id in (select id from sess) and e.odoo_template_id = p_template_id),
  funnel as (
    select count(distinct session_id) filter (where event_name = 'product_view') as view_sessions,
           count(*) filter (where event_name = 'product_view') as views,
           count(distinct visitor_id) filter (where event_name = 'product_view') as unique_viewers,
           count(distinct session_id) filter (where event_name = 'add_to_cart') as add_sessions,
           count(*) filter (where event_name = 'add_to_cart') as adds,
           count(*) filter (where event_name = 'remove_from_cart') as removes
      from ev),
  cart_stats as (
    select count(distinct c.id) filter (where c.checkout_started_at is not null) as checkout_carts,
           count(distinct c.id) filter (where c.status = 'abandoned') as abandoned_carts,
           count(distinct c.id) as carts
      from private.analytics_carts_in(p_start, p_end, p_filters) c
      join public.analytics_cart_items ci on ci.cart_id = c.id and ci.removed_at is null and ci.odoo_template_id = p_template_id),
  orders as (
    select count(distinct oi.order_id) as orders, coalesce(sum(oi.observed_line_value), 0) as revenue, coalesce(sum(oi.quantity), 0) as units
      from public.analytics_order_items oi where oi.session_id in (select id from sess) and oi.odoo_template_id = p_template_id),
  viewers as (select distinct session_id from ev where event_name = 'product_view'),
  srcs as (select s.source_channel as label, count(*) as n from sess s where s.id in (select session_id from viewers) group by 1 order by 2 desc limit 8),
  devs as (select coalesce(s.device_type, 'unknown') as label, count(*) as n from sess s where s.id in (select session_id from viewers) group by 1 order by 2 desc),
  geos as (select coalesce(s.country_name, 'Unknown') as country, coalesce(s.region, 'Unknown') as region, coalesce(s.city, 'Unknown') as city, count(*) as n
             from sess s where s.id in (select session_id from viewers) group by 1, 2, 3 order by 4 desc limit 10),
  recs as (
    select coalesce(surface, 'unknown') as surface, coalesce(strategy, 'unknown') as strategy,
           count(*) filter (where event_name = 'recommendation_impression') as impressions,
           count(*) filter (where event_name = 'recommendation_click') as clicks,
           count(*) filter (where event_name = 'recommendation_add_to_cart') as adds
      from ev where event_name like 'recommendation_%' group by 1, 2),
  cocart as (
    select ci2.odoo_template_id as t, count(distinct ci2.cart_id) as carts
      from public.analytics_cart_items ci
      join private.analytics_carts_in(p_start, p_end, p_filters) c on c.id = ci.cart_id
      join public.analytics_cart_items ci2 on ci2.cart_id = ci.cart_id and ci2.odoo_template_id <> ci.odoo_template_id and ci2.removed_at is null
     where ci.odoo_template_id = p_template_id and ci.removed_at is null
     group by ci2.odoo_template_id order by 2 desc limit 8),
  pdp as (
    select round(avg(v.engaged_seconds), 2) as avg_engaged,
           round((percentile_cont(0.5) within group (order by v.engaged_seconds))::numeric, 2) as median_engaged,
           round(avg(v.max_scroll_percent), 1) as avg_scroll, count(*) as page_views
      from public.analytics_page_views v where v.session_id in (select id from sess) and v.odoo_template_id = p_template_id),
  daily as (
    select to_char(date_trunc('day', occurred_at at time zone p_tz), 'YYYY-MM-DD') as day,
           count(*) filter (where event_name = 'product_view') as views, count(*) filter (where event_name = 'add_to_cart') as adds
      from ev group by 1)
  select jsonb_build_object(
    'odoo_template_id', p_template_id,
    'funnel', (select to_jsonb(funnel) || to_jsonb(cart_stats) || to_jsonb(orders) from funnel, cart_stats, orders),
    'pdp', (select to_jsonb(pdp) from pdp),
    'sources', (select coalesce(jsonb_agg(to_jsonb(srcs)), '[]'::jsonb) from srcs),
    'devices', (select coalesce(jsonb_agg(to_jsonb(devs)), '[]'::jsonb) from devs),
    'geography', (select coalesce(jsonb_agg(to_jsonb(geos)), '[]'::jsonb) from geos),
    'recommendations', (select coalesce(jsonb_agg(to_jsonb(recs)), '[]'::jsonb) from recs),
    'co_carted', (select coalesce(jsonb_agg(jsonb_build_object('odoo_template_id', t, 'carts', carts)), '[]'::jsonb) from cocart),
    'daily', (select coalesce(jsonb_agg(to_jsonb(daily) order by day), '[]'::jsonb) from daily))
  into res;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Carts
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_carts_summary(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb, p_tz text default 'Asia/Kolkata')
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  with c as materialized (select * from private.analytics_carts_in(p_start, p_end, p_filters)),
  created as (select count(*) as n from private.analytics_carts_in(p_start, p_end, p_filters, 'created') x where x.current_item_count > 0 or x.converted_at is not null),
  k as (
    select
      count(*) filter (where status = 'active') as active,
      count(*) filter (where status = 'abandoned') as abandoned,
      count(*) filter (where status = 'converted') as converted,
      count(*) filter (where recovered) as recovered,
      coalesce(sum(observed_cart_value) filter (where status = 'abandoned'), 0) as abandoned_value,
      round(avg(observed_cart_value) filter (where status in ('abandoned', 'converted', 'active')), 2) as avg_cart_value,
      round(avg(observed_cart_value) filter (where status = 'abandoned'), 2) as avg_abandoned_value,
      round(avg(current_item_count) filter (where current_item_count > 0), 2) as avg_items,
      count(*) filter (where status = 'abandoned' and checkout_started_at is not null) as abandoned_after_checkout,
      count(*) filter (where status = 'abandoned' and now() - last_activity_at < interval '6 hours') as age_30m_6h,
      count(*) filter (where status = 'abandoned' and now() - last_activity_at >= interval '6 hours' and now() - last_activity_at < interval '24 hours') as age_6h_24h,
      count(*) filter (where status = 'abandoned' and now() - last_activity_at >= interval '24 hours' and now() - last_activity_at < interval '3 days') as age_1d_3d,
      count(*) filter (where status = 'abandoned' and now() - last_activity_at >= interval '3 days') as age_3d_plus
    from c),
  daily as (
    select to_char(date_trunc('day', last_activity_at at time zone p_tz), 'YYYY-MM-DD') as day,
           count(*) filter (where status = 'abandoned') as abandoned,
           coalesce(sum(observed_cart_value) filter (where status = 'abandoned'), 0) as abandoned_value,
           count(*) filter (where status = 'converted') as converted
      from c group by 1)
  select jsonb_build_object(
    'created', (select n from created),
    'kpis', (select to_jsonb(k) from k),
    'daily', (select coalesce(jsonb_agg(to_jsonb(daily) order by day), '[]'::jsonb) from daily))
  into res;
  return res;
end;
$$;

create or replace function public.admin_analytics_abandoned_carts(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb,
  p_status text default 'abandoned', p_limit integer default 50, p_offset integer default 0)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb; v_total integer;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  select count(*) into v_total
    from private.analytics_carts_in(p_start, p_end, p_filters) c
   where (p_status = 'abandoned' and c.status = 'abandoned') or (p_status = 'recovered' and c.recovered)
      or (p_status = 'all' and c.status in ('abandoned', 'converted', 'active'));

  select jsonb_build_object('total', v_total, 'rows', coalesce(jsonb_agg(to_jsonb(r) order by r.last_activity_at desc), '[]'::jsonb))
    into res
  from (
    select c.id as cart_id, c.status, c.recovered, c.last_activity_at, c.abandoned_at, c.converted_at,
           round(extract(epoch from (now() - c.last_activity_at)) / 60.0) as minutes_since,
           c.current_item_count as item_count, c.observed_cart_value as cart_value,
           (c.checkout_started_at is not null) as checkout_started, c.visitor_id,
           private.analytics_identity(c.user_id) as identity,
           s.country_name, s.region, s.city, s.device_type, s.source_channel,
           s.engaged_seconds as session_engaged_seconds, s.page_view_count as session_page_views,
           (select v.path from public.analytics_page_views v where v.session_id = s.id order by v.started_at desc limit 1) as last_path,
           (select coalesce(jsonb_agg(jsonb_build_object('odoo_template_id', ci.odoo_template_id, 'quantity', ci.quantity, 'unit_price', ci.observed_unit_price)), '[]'::jsonb)
              from (select * from public.analytics_cart_items x where x.cart_id = c.id and x.removed_at is null order by x.observed_line_value desc limit 4) ci) as items
      from private.analytics_carts_in(p_start, p_end, p_filters) c
      left join public.analytics_sessions s on s.id = coalesce(c.last_session_id, c.session_id)
     where (p_status = 'abandoned' and c.status = 'abandoned') or (p_status = 'recovered' and c.recovered)
        or (p_status = 'all' and c.status in ('abandoned', 'converted', 'active'))
     order by c.last_activity_at desc
     limit least(p_limit, 200) offset greatest(p_offset, 0)) r;
  return res;
end;
$$;

create or replace function public.admin_analytics_cart_detail(p_cart_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  with c as (select * from private.analytics_cart_status where id = p_cart_id),
  sids as (
    select distinct sid from (
      select e.session_id as sid from public.analytics_events e where e.cart_id = p_cart_id
      union select session_id from c union select last_session_id from c where last_session_id is not null) x where sid is not null),
  sess as (select s.* from public.analytics_sessions s where s.id in (select sid from sids)),
  tl as (
    select v.started_at as at, 'page_view' as kind, v.path as label, v.engaged_seconds as engaged, null::integer as template_id,
           null::integer as qty, null::numeric as value, v.max_scroll_percent as scroll, v.session_id
      from public.analytics_page_views v where v.session_id in (select sid from sids)
    union all
    select e.occurred_at, e.event_name, coalesce(e.search_query, e.surface, e.page_path), null, e.odoo_template_id,
           e.quantity, e.value, null, e.session_id
      from public.analytics_events e where e.session_id in (select sid from sids)
    order by 1 limit 400)
  select jsonb_build_object(
    'cart', (select to_jsonb(c) - 'visitor_id' from c),
    'visitor_id', (select visitor_id from c),
    'identity', (select private.analytics_identity(user_id) from c),
    'items', (select coalesce(jsonb_agg(jsonb_build_object('odoo_template_id', ci.odoo_template_id, 'odoo_variant_id', ci.odoo_variant_id,
                'quantity', ci.quantity, 'observed_unit_price', ci.observed_unit_price, 'observed_line_value', ci.observed_line_value,
                'removed', ci.removed_at is not null) order by ci.added_at), '[]'::jsonb)
                from public.analytics_cart_items ci where ci.cart_id = p_cart_id),
    'sessions', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'started_at', started_at, 'landing_path', landing_path,
                'source_channel', source_channel, 'referrer_domain', referrer_domain, 'utm_campaign', utm_campaign, 'device_type', device_type,
                'browser_family', browser_family, 'country_name', country_name, 'region', region, 'city', city,
                'engaged_seconds', engaged_seconds, 'page_view_count', page_view_count) order by started_at), '[]'::jsonb) from sess),
    'timeline', (select coalesce(jsonb_agg(to_jsonb(tl) order by at), '[]'::jsonb) from tl))
  into res;
  if res -> 'cart' is null or res -> 'cart' = 'null'::jsonb then return null; end if;
  return res;
end;
$$;

create or replace function public.admin_analytics_cart_pairs(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb,
  p_min integer default 2, p_limit integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select id from private.analytics_sessions_in(p_start, p_end, p_filters)),
  citems as (
    select distinct ci.cart_id, ci.odoo_template_id
      from private.analytics_carts_in(p_start, p_end, p_filters, 'created') c
      join public.analytics_cart_items ci on ci.cart_id = c.id and ci.removed_at is null),
  cpairs as (
    select a.odoo_template_id as a, b.odoo_template_id as b, count(*) as carts
      from citems a join citems b on a.cart_id = b.cart_id and a.odoo_template_id < b.odoo_template_id
     group by 1, 2 having count(*) >= p_min order by 3 desc limit p_limit),
  oitems as (
    select distinct oi.order_id, oi.odoo_template_id from public.analytics_order_items oi where oi.session_id in (select id from sess)),
  opairs as (
    select a.odoo_template_id as a, b.odoo_template_id as b, count(*) as orders
      from oitems a join oitems b on a.order_id = b.order_id and a.odoo_template_id < b.odoo_template_id
     group by 1, 2 having count(*) >= p_min order by 3 desc limit p_limit)
  select jsonb_build_object(
    'carted_together', (select coalesce(jsonb_agg(to_jsonb(cpairs)), '[]'::jsonb) from cpairs),
    'purchased_together', (select coalesce(jsonb_agg(to_jsonb(opairs)), '[]'::jsonb) from opairs),
    'carts_with_items', (select count(distinct cart_id) from citems),
    'orders', (select count(distinct order_id) from oitems),
    'min_support', p_min)
  into res;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Search
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_searches(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb, p_limit integer default 200)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select id, visitor_id from private.analytics_sessions_in(p_start, p_end, p_filters)),
  s as (
    select e.id, e.session_id, e.visitor_id, e.occurred_at, e.search_query, e.search_query_norm, coalesce(e.result_count, -1) as result_count,
      exists (select 1 from public.analytics_events k where k.session_id = e.session_id and k.event_name = 'search_result_click'
                and k.search_query_norm = e.search_query_norm and k.occurred_at >= e.occurred_at) as clicked,
      exists (select 1 from public.analytics_events a where a.session_id = e.session_id and a.event_name = 'add_to_cart'
                and a.occurred_at >= e.occurred_at) as added,
      exists (select 1 from public.analytics_events p where p.session_id = e.session_id and p.event_name = 'purchase'
                and p.occurred_at >= e.occurred_at) as purchased
    from public.analytics_events e
   where e.event_name = 'search_submitted' and e.session_id in (select id from sess) and e.search_query_norm is not null),
  q as (
    select search_query_norm as query, mode() within group (order by search_query) as display,
           count(*) as searches, count(distinct visitor_id) as unique_searchers,
           count(*) filter (where result_count = 0) as zero_results,
           count(*) filter (where clicked) as clicks, count(*) filter (where added) as adds, count(*) filter (where purchased) as purchases,
           max(occurred_at) as last_searched_at
      from s group by search_query_norm),
  k as (
    select count(*) as searches, count(distinct visitor_id) as unique_searchers,
           count(*) filter (where result_count = 0) as zero_results, count(*) filter (where clicked) as clicks,
           count(*) filter (where added) as adds, count(*) filter (where purchased) as purchases
      from s)
  select jsonb_build_object(
    'kpis', (select to_jsonb(k) from k),
    'queries', (select coalesce(jsonb_agg(to_jsonb(x) order by x.searches desc), '[]'::jsonb) from (select * from q order by searches desc limit p_limit) x))
  into res;
  return res;
end;
$$;

create or replace function public.admin_analytics_search_detail(
  p_query_norm text, p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select id from private.analytics_sessions_in(p_start, p_end, p_filters)),
  s as (
    select e.* from public.analytics_events e
     where e.event_name = 'search_submitted' and e.search_query_norm = lower(trim(p_query_norm)) and e.session_id in (select id from sess)),
  clicked as (
    select k.odoo_template_id as t, count(*) as n from public.analytics_events k
     where k.event_name = 'search_result_click' and k.search_query_norm = lower(trim(p_query_norm))
       and k.session_id in (select id from sess) and k.odoo_template_id is not null group by 1 order by 2 desc limit 10),
  added as (
    select a.odoo_template_id as t, count(*) as n
      from s join public.analytics_events a on a.session_id = s.session_id and a.event_name = 'add_to_cart' and a.occurred_at >= s.occurred_at
     where a.odoo_template_id is not null group by 1 order by 2 desc limit 10),
  med as (
    select round((percentile_cont(0.5) within group (order by k.duration_ms))::numeric / 1000.0, 1) as median_secs_to_click
      from public.analytics_events k where k.event_name = 'search_result_click' and k.search_query_norm = lower(trim(p_query_norm))
       and k.session_id in (select id from sess) and k.duration_ms is not null)
  select jsonb_build_object(
    'query', lower(trim(p_query_norm)), 'searches', (select count(*) from s),
    'zero_results', (select count(*) from s where result_count = 0),
    'clicked_products', (select coalesce(jsonb_agg(jsonb_build_object('odoo_template_id', t, 'n', n)), '[]'::jsonb) from clicked),
    'added_products', (select coalesce(jsonb_agg(jsonb_build_object('odoo_template_id', t, 'n', n)), '[]'::jsonb) from added),
    'median_secs_to_click', (select median_secs_to_click from med))
  into res;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Recommendations
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_recommendations(
  p_start timestamptz, p_end timestamptz, p_group text default 'surface',
  p_filters jsonb default '{}'::jsonb, p_limit integer default 200)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select id from private.analytics_sessions_in(p_start, p_end, p_filters)),
  ev as (
    select e.* from public.analytics_events e
     where e.event_name like 'recommendation_%' and e.session_id in (select id from sess)),
  agg as (
    select case p_group when 'strategy' then coalesce(strategy, 'unknown')
                        when 'product' then odoo_template_id::text
                        else coalesce(surface, 'unknown') end as label,
           min(case when p_group = 'product' then null else coalesce(surface, 'unknown') end) as surface,
           count(*) filter (where event_name = 'recommendation_impression') as impressions,
           count(*) filter (where event_name = 'recommendation_click') as clicks,
           count(*) filter (where event_name = 'recommendation_add_to_cart') as adds
      from ev where p_group <> 'product' or odoo_template_id is not null group by 1)
  select coalesce(jsonb_agg(to_jsonb(a) order by a.impressions desc, a.clicks desc), '[]'::jsonb)
    into res from (select * from agg order by impressions desc limit p_limit) a;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Journeys
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_session_journey(p_session_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  with s as (select * from public.analytics_sessions where id = p_session_id),
  tl as (
    select v.started_at as at, 'page_view' as kind, v.path as label, v.engaged_seconds as engaged, null::integer as template_id,
           null::integer as qty, null::numeric as value, v.max_scroll_percent as scroll
      from public.analytics_page_views v where v.session_id = p_session_id
    union all
    select e.occurred_at, e.event_name, coalesce(e.search_query, e.surface, e.page_path), null, e.odoo_template_id, e.quantity, e.value, null
      from public.analytics_events e where e.session_id = p_session_id
    order by 1 limit 500),
  cart as (
    select c.id, c.status, c.current_item_count, c.observed_cart_value, c.checkout_started_at, c.converted_at
      from private.analytics_cart_status c where c.last_session_id = p_session_id or c.session_id = p_session_id)
  select jsonb_build_object(
    'session', (select to_jsonb(s) - 'geo_attempted_at' from s),
    'identity', (select private.analytics_identity(user_id) from s),
    'timeline', (select coalesce(jsonb_agg(to_jsonb(tl) order by at), '[]'::jsonb) from tl),
    'carts', (select coalesce(jsonb_agg(to_jsonb(cart)), '[]'::jsonb) from cart))
  into res;
  if res -> 'session' is null or res -> 'session' = 'null'::jsonb then return null; end if;
  return res;
end;
$$;

create or replace function public.admin_analytics_customer_journey(p_user_id uuid, p_limit integer default 300)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  -- Person-level view: need-to-know roles only (not the analytics-only role).
  perform private.analytics_require(array['owner', 'admin', 'support']);
  with sess as (select * from public.analytics_sessions where user_id = p_user_id order by started_at desc limit 25),
  tl as (
    select * from (
      select v.started_at as at, 'page_view' as kind, v.path as label, v.engaged_seconds as engaged, null::integer as template_id,
             null::integer as qty, null::numeric as value, v.session_id
        from public.analytics_page_views v where v.session_id in (select id from sess)
      union all
      select e.occurred_at, e.event_name, coalesce(e.search_query, e.surface, e.page_path), null, e.odoo_template_id, e.quantity, e.value, e.session_id
        from public.analytics_events e where e.session_id in (select id from sess)) u
    order by at desc limit least(p_limit, 500)),
  orders as (
    select count(*) as n, coalesce(sum(value), 0) as revenue, min(occurred_at) as first_at, max(occurred_at) as last_at
      from public.analytics_events where user_id = p_user_id and event_name = 'purchase')
  select jsonb_build_object(
    'identity', private.analytics_identity(p_user_id),
    'sessions', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'started_at', started_at, 'device_type', device_type,
                  'city', city, 'source_channel', source_channel, 'page_view_count', page_view_count,
                  'engaged_seconds', engaged_seconds) order by started_at desc), '[]'::jsonb) from sess),
    'timeline', (select coalesce(jsonb_agg(to_jsonb(tl) order by at), '[]'::jsonb) from tl),
    'orders', (select to_jsonb(orders) from orders))
  into res;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Deterministic insights. Every rule has a fixed threshold (below) — no model-written claims. An
-- insight is only emitted when the data clears its minimum sample size. The client formats the
-- sentence from `code` + `params` (and resolves product names live from Odoo).
--   product_high_views_low_adds : >= 50 view sessions and <= 2% of them added the product
--   mobile_checkout_gap         : >= 100 sessions on both mobile and desktop and mobile's purchase
--                                 rate < 60% of desktop's (desktop rate > 0)
--   zero_result_search          : a query with >= 5 searches, ALL returning 0 results
--   abandoned_value             : >= 3 abandoned carts in the period
--   source_growth               : channel with >= 30 sessions now and >= +25% vs the previous period
--                                 of equal length (previous >= 10 sessions)
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_insights(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  out jsonb := '[]'::jsonb;
  r record;
  v_prev_start timestamptz := p_start - (p_end - p_start);
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);

  for r in
    select (x ->> 'odoo_template_id')::int as t, (x ->> 'view_sessions')::int as vs, (x ->> 'add_sessions')::int as adds
      from jsonb_array_elements(public.admin_analytics_products(p_start, p_end, p_filters, 300)) x
     where (x ->> 'view_sessions')::int >= 50 and (x ->> 'add_sessions')::numeric <= 0.02 * (x ->> 'view_sessions')::numeric
     order by (x ->> 'view_sessions')::int desc limit 3
  loop
    out := out || jsonb_build_object('code', 'product_high_views_low_adds', 'severity', 'warning',
      'params', jsonb_build_object('odoo_template_id', r.t, 'view_sessions', r.vs, 'add_sessions', r.adds));
  end loop;

  for r in
    with d as (select device_type, count(*) as sessions, count(*) filter (where has_purchase) as purchases
                 from private.analytics_facts(p_start, p_end, p_filters) where device_type in ('mobile', 'desktop') group by 1)
    select m.sessions as ms, m.purchases as mp, dk.sessions as ds, dk.purchases as dp
      from d m, d dk where m.device_type = 'mobile' and dk.device_type = 'desktop'
       and m.sessions >= 100 and dk.sessions >= 100 and dk.purchases > 0
       and (m.purchases::numeric / m.sessions) < 0.6 * (dk.purchases::numeric / dk.sessions)
  loop
    out := out || jsonb_build_object('code', 'mobile_checkout_gap', 'severity', 'warning',
      'params', jsonb_build_object('mobile_sessions', r.ms, 'mobile_purchases', r.mp, 'desktop_sessions', r.ds, 'desktop_purchases', r.dp));
  end loop;

  for r in
    select x ->> 'display' as q, (x ->> 'searches')::int as n
      from jsonb_array_elements(public.admin_analytics_searches(p_start, p_end, p_filters, 200) -> 'queries') x
     where (x ->> 'searches')::int >= 5 and (x ->> 'zero_results')::int = (x ->> 'searches')::int
     order by (x ->> 'searches')::int desc limit 3
  loop
    out := out || jsonb_build_object('code', 'zero_result_search', 'severity', 'warning',
      'params', jsonb_build_object('query', r.q, 'searches', r.n));
  end loop;

  for r in
    select (k ->> 'abandoned')::int as n, (k ->> 'abandoned_value')::numeric as v
      from (select public.admin_analytics_carts_summary(p_start, p_end, p_filters) -> 'kpis' as k) z
     where (k ->> 'abandoned')::int >= 3
  loop
    out := out || jsonb_build_object('code', 'abandoned_value', 'severity', 'info',
      'params', jsonb_build_object('carts', r.n, 'value', r.v));
  end loop;

  for r in
    with cur as (select source_channel, count(*) as n from private.analytics_sessions_in(p_start, p_end, p_filters) group by 1),
         prev as (select source_channel, count(*) as n from private.analytics_sessions_in(v_prev_start, p_start, p_filters) group by 1)
    select cur.source_channel as ch, cur.n as current_n, prev.n as previous_n,
           round(((cur.n - prev.n)::numeric / prev.n) * 100) as change_pct
      from cur join prev using (source_channel)
     where cur.n >= 30 and prev.n >= 10 and cur.n >= prev.n * 1.25 order by cur.n desc limit 2
  loop
    out := out || jsonb_build_object('code', 'source_growth', 'severity', 'positive',
      'params', jsonb_build_object('channel', r.ch, 'current', r.current_n, 'previous', r.previous_n, 'change_pct', r.change_pct));
  end loop;

  return out;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Collection health + maintenance
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_health()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  select jsonb_build_object(
    'first_tracked_at', min(started_at) filter (where not is_test),
    'last_session_at', max(last_activity_at) filter (where not is_test),
    'sessions_total', count(*) filter (where not is_test),
    'sessions_24h', count(*) filter (where not is_test and started_at >= now() - interval '24 hours'),
    'geo_resolved_pct', round(100.0 * count(*) filter (where not is_test and country_code is not null) / nullif(count(*) filter (where not is_test), 0), 1),
    'test_sessions', count(*) filter (where is_test),
    'internal_sessions', count(*) filter (where is_internal and not is_test))
  into res from public.analytics_sessions;
  return res;
end;
$$;

create or replace function public.admin_analytics_set_internal_visitor(
  p_visitor uuid, p_internal boolean, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.analytics_require(array['owner', 'admin']);
  if p_internal then
    insert into public.analytics_internal_visitors (visitor_id, note, created_by)
    values (p_visitor, left(p_note, 200), auth.uid()) on conflict (visitor_id) do nothing;
  else
    delete from public.analytics_internal_visitors where visitor_id = p_visitor;
  end if;
  update public.analytics_sessions set is_internal = p_internal where visitor_id = p_visitor;
end;
$$;

create or replace function public.admin_analytics_purge_test_data()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare n_s integer; n_c integer; n_o integer;
begin
  perform private.analytics_require(array['owner', 'admin']);
  delete from public.analytics_order_items where is_test; get diagnostics n_o = row_count;
  delete from public.analytics_carts where is_test; get diagnostics n_c = row_count;
  delete from public.analytics_sessions where is_test; get diagnostics n_s = row_count;   -- cascades page views + events
  return jsonb_build_object('sessions', n_s, 'carts', n_c, 'order_items', n_o);
end;
$$;

-- Retention: NOT scheduled and never run automatically — the business retention rule (suggested
-- 12-18 months for raw events) is a decision for the owner. Owner-only, explicit call.
create or replace function public.admin_analytics_purge_before(p_before timestamptz)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare n_s integer; n_c integer;
begin
  perform private.analytics_require(array['owner']);
  if p_before > now() - interval '30 days' then
    raise exception 'analytics: refusing to purge data newer than 30 days';
  end if;
  delete from public.analytics_carts where last_activity_at < p_before; get diagnostics n_c = row_count;
  delete from public.analytics_sessions where started_at < p_before; get diagnostics n_s = row_count;
  delete from public.analytics_order_items where occurred_at < p_before;
  return jsonb_build_object('sessions', n_s, 'carts', n_c);
end;
$$;

do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname in (
       'admin_analytics_products', 'admin_analytics_product_detail', 'admin_analytics_carts_summary',
       'admin_analytics_abandoned_carts', 'admin_analytics_cart_detail', 'admin_analytics_cart_pairs',
       'admin_analytics_searches', 'admin_analytics_search_detail', 'admin_analytics_recommendations',
       'admin_analytics_session_journey', 'admin_analytics_customer_journey', 'admin_analytics_insights',
       'admin_analytics_health', 'admin_analytics_set_internal_visitor', 'admin_analytics_purge_test_data',
       'admin_analytics_purge_before')
  loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
end $$;

-- ===== 20260929090000_last_owner_protection.sql =====
-- Prevents demoting, disabling, or deleting the final remaining owner account — a real invariant
-- enforced at the database layer (not just hidden in the Admin Users UI), so it holds even against
-- a bug in a future Edge Function or a direct table write. Applies to every caller, including
-- service-role — this is a business invariant, not an RLS/permission concern (service-role writes
-- must still respect it; only "promoting a new owner" is ever safe to allow unconditionally).
--
-- Additive: no existing column/trigger is touched. See Documentations MD/delite-auth-security.md.

create or replace function private.prevent_last_owner_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  remaining_owners integer;
begin
  if TG_OP = 'DELETE' then
    if old.admin_role = 'owner' then
      select count(*) into remaining_owners from public.profiles where admin_role = 'owner' and id <> old.id;
      if remaining_owners = 0 then
        raise exception 'Cannot remove the last remaining owner account';
      end if;
    end if;
    return old;
  end if;

  -- UPDATE: only guard a row that IS currently an owner and is being demoted away from it, or
  -- disabled (is_admin flipped false while admin_role stays owner would be a contradictory state,
  -- so also guard that combination).
  if old.admin_role = 'owner' and (new.admin_role is distinct from 'owner' or new.is_admin = false) then
    select count(*) into remaining_owners from public.profiles where admin_role = 'owner' and id <> old.id;
    if remaining_owners = 0 then
      raise exception 'Cannot demote or disable the last remaining owner account';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_prevent_last_owner_removal on public.profiles;
create trigger profiles_prevent_last_owner_removal
before update or delete on public.profiles
for each row execute function private.prevent_last_owner_change();

-- ===== 20260929090100_create_payment_attempts.sql =====
-- Payment lifecycle — see Documentations MD/delite-payments.md. A dedicated payment_attempts
-- table (not overloading `orders`) because a checkout attempt and a placed order are different
-- things: a payment can be created/failed/expired without ever becoming an order, and — critically
-- — for ONLINE payments the Odoo sale.order is not created until payment is verified (see the
-- payment-verify/razorpay-webhook Edge Functions), so `orders` cannot be the row a Razorpay order
-- id is attached to at creation time.
--
-- No card/payment credentials are ever stored here — only provider order/payment ids, amount, and
-- a safe failure reason.

create type public.payment_status as enum ('created', 'pending', 'authorized', 'paid', 'failed', 'expired', 'refunded');
create type public.payment_method as enum ('online', 'cod');

create table public.payment_attempts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users (id) on delete set null,
  -- Set once the resulting order actually exists (online: after payment verified; cod: immediately
  -- by create-order, for a consistent join even though cod orders don't really need this row —
  -- cod still gets a payment_attempts row so Admin has ONE place to read payment state, see #47).
  order_id uuid references public.orders (id) on delete set null,
  razorpay_order_id text unique,
  razorpay_payment_id text unique,
  odoo_sale_order_id integer,
  amount numeric(12, 2) not null,
  currency text not null default 'INR',
  status public.payment_status not null default 'created',
  payment_method public.payment_method not null default 'online',
  failure_code text,
  failure_reason_safe text,
  -- Server-validated cart lines + shipping details captured at attempt-creation time (already
  -- re-priced against live Odoo — see payment-create's reuse of create-order's validation step).
  -- The webhook/verify finalize step reads FROM HERE, never from a fresh client request — a
  -- webhook retry or a delayed client callback can't be tricked into ordering something different
  -- than what was actually paid for.
  checkout_snapshot jsonb not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  paid_at timestamptz
);

create index payment_attempts_user_id_idx on public.payment_attempts (user_id);
create index payment_attempts_order_id_idx on public.payment_attempts (order_id);
create index payment_attempts_status_idx on public.payment_attempts (status);

alter table public.payment_attempts enable row level security;

create policy "payment_attempts_select_own"
  on public.payment_attempts for select
  to authenticated
  using ((select auth.uid()) = user_id);

create policy "payment_attempts_select_admin"
  on public.payment_attempts for select
  to authenticated
  using ((select private.is_admin()));

-- No INSERT/UPDATE/DELETE policy for any client role, same pattern as `orders` — every write is
-- the payment-create/payment-verify/razorpay-webhook Edge Functions' service-role client. A
-- forged/self-reported "paid" state is impossible by construction, not just discouraged.

-- `orders` gains explicit, separate payment fields — "paid" and "fulfilled" are different concepts
-- (see #47) and must never be conflated into the existing single `status` text column.
alter table public.orders add column payment_method public.payment_method not null default 'cod';
alter table public.orders add column payment_status public.payment_status not null default 'pending';
alter table public.orders add column payment_attempt_id uuid references public.payment_attempts (id) on delete set null;

create index orders_payment_attempt_id_idx on public.orders (payment_attempt_id);

-- ===== 20260929090200_create_wishlist_items.sql =====
-- Account-backed wishlist for signed-in customers (guest wishlist stays localStorage-only in the
-- frontend — see Documentations MD/delite-auth-security.md). Keyed by real Odoo template id, never
-- a copied price/image/name — the storefront always resolves current product data live via
-- catalogService, same "Odoo-ID-only persistence" rule already used by CMS merchandising.

create table public.wishlist_items (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  odoo_template_id integer not null,
  created_at timestamptz not null default now(),
  unique (user_id, odoo_template_id)
);

create index wishlist_items_user_id_idx on public.wishlist_items (user_id);

alter table public.wishlist_items enable row level security;

create policy "wishlist_items_select_own"
  on public.wishlist_items for select
  to authenticated
  using ((select auth.uid()) = user_id);

create policy "wishlist_items_insert_own"
  on public.wishlist_items for insert
  to authenticated
  with check ((select auth.uid()) = user_id);

create policy "wishlist_items_delete_own"
  on public.wishlist_items for delete
  to authenticated
  using ((select auth.uid()) = user_id);

-- No UPDATE policy — a wishlist item is added or removed, never edited in place.

-- ===== 20260929090300_create_contact_enquiries.sql =====
-- Real backing store for the public Contact form (previously fully decorative — see
-- Documentations MD/delite-contact-and-admin-media.md). No anon INSERT policy exists here on
-- purpose: RLS cannot rate-limit, so public submission goes through the `contact-submit` Edge
-- Function (service-role, rate-limited) instead of a direct client insert — the table itself is
-- unreachable from the browser, same defence-in-depth shape as `orders`/`payment_attempts`.

create type public.contact_enquiry_status as enum ('new', 'in_progress', 'resolved', 'archived');

create table public.contact_enquiries (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users (id) on delete set null,
  name text not null,
  email text not null,
  phone text,
  subject text,
  message text not null,
  status public.contact_enquiry_status not null default 'new',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index contact_enquiries_status_idx on public.contact_enquiries (status, created_at desc);

alter table public.contact_enquiries enable row level security;

create policy "contact_enquiries_select_admin"
  on public.contact_enquiries for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

create policy "contact_enquiries_update_admin"
  on public.contact_enquiries for update
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

-- No INSERT policy for any client role (see header) and no DELETE policy at all — an enquiry is
-- archived via status, never deleted, same "no CRM, don't over-build" restraint as the rest of
-- this admin surface.

-- ===== 20260929090400_create_email_log.sql =====
-- Server-owned transactional email log — see Documentations MD/delite-transactional-email.md.
-- `idempotency_key` is UNIQUE so a retried webhook/order handler can never send (or even attempt
-- to send) the same logical email twice: the caller does an upsert-or-check-first against this
-- table before calling the provider. Never stores email body copies or secrets.

create type public.email_status as enum ('queued', 'sent', 'failed');

create table public.email_log (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users (id) on delete set null,
  order_id uuid references public.orders (id) on delete set null,
  email_type text not null,
  idempotency_key text not null unique,
  provider_message_id text,
  status public.email_status not null default 'queued',
  safe_failure_reason text,
  created_at timestamptz not null default now(),
  sent_at timestamptz
);

create index email_log_order_id_idx on public.email_log (order_id);

alter table public.email_log enable row level security;

create policy "email_log_select_admin"
  on public.email_log for select
  to authenticated
  using ((select private.is_admin()));

-- No INSERT/UPDATE/DELETE policy for any client role — every write is the shared email service's
-- service-role client, same pattern as `orders`/`payment_attempts`.

-- ===== 20260929090500_media_reference_lookup.sql =====
-- Media-delete safety (Documentations MD/delite-admin.md, "Known gaps" — reference checking was
-- flagged as an unfinished follow-up). SECURITY INVOKER (not DEFINER): runs under the calling
-- admin's own RLS, exactly like cms_publish_page() — it can only see what that admin could already
-- see via cms_sections/cms_section_drafts/cms_section_published/cms_promotions directly, so it
-- grants no new read access. A plain jsonb-cast LIKE match is intentionally broad (may
-- over-match a coincidental substring) rather than narrow — a false "still referenced" warning is
-- safe; a false "safe to delete" is not.

create or replace function public.find_media_references(p_storage_path text)
returns table (source text, status text, label text)
language sql
security invoker
set search_path = ''
stable
as $$
  select 'homepage_section'::text as source, 'draft'::text as status, s.section_key as label
  from public.cms_section_drafts d
  join public.cms_sections s on s.id = d.section_id
  where d.content::text like '%' || p_storage_path || '%'

  union all

  select 'homepage_section'::text, 'published'::text, s.section_key
  from public.cms_section_published pub
  join public.cms_sections s on s.id = pub.section_id
  where pub.content::text like '%' || p_storage_path || '%'

  union all

  select 'promotion'::text, pr.status, pr.internal_name
  from public.cms_promotions pr
  where pr.image_storage_path = p_storage_path or pr.mobile_image_storage_path = p_storage_path;
$$;

grant execute on function public.find_media_references(text) to authenticated;

-- ===== 20260929090600_payment_odoo_sync_pending.sql =====
-- If Odoo order creation fails AFTER a payment has already been verified/captured (Razorpay money
-- already collected), the payment must never be reported as failed or lost — see #10. This flag
-- lets the payment-finalize path record "paid, but the Odoo order still needs to be created" as an
-- explicit, Admin-visible operational state instead of silently retrying-and-hoping or (worse)
-- telling the customer their payment failed when it didn't.

alter table public.payment_attempts add column odoo_sync_pending boolean not null default false;

create index payment_attempts_odoo_sync_pending_idx
  on public.payment_attempts (odoo_sync_pending)
  where odoo_sync_pending = true;

-- ===== 20260929091000_analytics_payment_events.sql =====
-- Adds the 4 payment-funnel event names requested for this phase (#13):
-- payment_method_selected / payment_started / payment_success / payment_failed. Purchase remains
-- the authoritative conversion event (server-owned, unchanged) — these are funnel-visibility only.

alter table public.analytics_events drop constraint analytics_events_event_name_check;

alter table public.analytics_events add constraint analytics_events_event_name_check check (event_name in (
  'product_view', 'search_submitted', 'search_result_click', 'search_zero_results',
  'category_view', 'brand_view',
  'add_to_cart', 'remove_from_cart', 'cart_quantity_changed', 'cart_viewed',
  'wishlist_add', 'wishlist_remove',
  'checkout_started', 'checkout_step_viewed', 'checkout_completed', 'checkout_failed', 'purchase',
  'payment_method_selected', 'payment_started', 'payment_success', 'payment_failed',
  'recommendation_impression', 'recommendation_click', 'recommendation_add_to_cart',
  'navigation_click', 'promotion_impression', 'promotion_click',
  'contact_started', 'contact_submitted'));

-- ===== 20260929095000_promotion_image_position.sql =====
-- Per-device focal point/zoom for a promotion's image/mobile image — Hasto-parity image
-- positioning (Documentations MD/delite-admin-editor-parity.md). Stored as jsonb rather than
-- separate x/y/zoom columns since the shape is per-device
-- ({desktop?/tablet?/mobile?: {x,y,zoom}}) and only ever read/written as a whole object by the
-- admin editor and (optionally) the storefront — matches how every other flexible CMS field in
-- this project already lives in a jsonb column rather than being normalized into columns.

alter table public.cms_promotions add column image_position jsonb;
alter table public.cms_promotions add column mobile_image_position jsonb;

-- ===== 20260929100000_payment_cod_idempotency_and_retry_state.sql =====
-- COD duplicate-submit protection + admin Odoo-retry operational state — see
-- Documentations MD/delite-production-operations.md. Mirrors the Razorpay path's existing
-- "atomic claim on a unique column, before the Odoo write" idempotency shape (see
-- _shared/payments/finalize.ts's razorpay_payment_id claim) for COD, keyed instead by a
-- client-generated checkout_attempt_id — a double-submit/network-retry with the same id must
-- resolve to the SAME order, never a second Odoo sale.order.

alter table public.payment_attempts add column checkout_attempt_id uuid unique;

-- Admin-retry bookkeeping (also written by _shared/payments/finalize.ts for the Razorpay path,
-- so both payment methods surface in the same Admin recovery view).
alter table public.payment_attempts add column retry_count integer not null default 0;
alter table public.payment_attempts add column last_retry_at timestamptz;
alter table public.payment_attempts add column last_sync_error_safe text;
-- Claim-lock so two concurrent "Retry" clicks (or a click during an in-flight automatic attempt)
-- can never both call Odoo for the same attempt — see admin-retry-odoo-order-sync.
alter table public.payment_attempts add column syncing_since timestamptz;

alter table public.payment_attempts
  add column odoo_sync_status text not null default 'not_applicable'
  check (odoo_sync_status in ('not_applicable', 'pending', 'syncing', 'synced', 'failed'));

-- Backfill the new richer state from the existing boolean so already-stuck rows show up correctly.
update public.payment_attempts set odoo_sync_status = 'failed' where odoo_sync_pending = true;
update public.payment_attempts set odoo_sync_status = 'synced' where odoo_sync_pending = false and odoo_sale_order_id is not null;

create index payment_attempts_checkout_attempt_id_idx on public.payment_attempts (checkout_attempt_id);

-- Defence in depth: even if two callers both somehow reach the orders-insert step for the same
-- attempt (shouldn't happen given the claim above), the DB itself refuses a second order row.
create unique index orders_payment_attempt_id_unique_idx
  on public.orders (payment_attempt_id)
  where payment_attempt_id is not null;

-- ===== 20260929100100_create_payment_webhook_events.sql =====
-- Honest "last webhook received / recent failure count" for the Admin Integrations page — without
-- this, webhook health can only be guessed at from payment_attempts.updated_at, which doesn't
-- distinguish a webhook-driven update from a payment-verify-driven one. One row per invocation
-- (success or failure), written by razorpay-webhook — see Documentations MD/delite-payments.md.

create table public.payment_webhook_events (
  id uuid primary key default gen_random_uuid(),
  provider text not null default 'razorpay',
  event_type text not null,
  payment_attempt_id uuid references public.payment_attempts (id) on delete set null,
  success boolean not null,
  safe_error text,
  received_at timestamptz not null default now()
);

create index payment_webhook_events_received_at_idx on public.payment_webhook_events (received_at desc);

alter table public.payment_webhook_events enable row level security;

create policy "payment_webhook_events_select_admin"
  on public.payment_webhook_events for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin']::public.admin_role[])));

-- No INSERT/UPDATE/DELETE policy for any client role — every write is razorpay-webhook's
-- service-role client, same defence-in-depth pattern as every other operational table here.

-- ===== 20260929100200_email_log_retry_columns.sql =====
-- Admin-initiated email retry needs its own row (idempotency_key stays unique — see
-- _shared/email/index.ts) with an explicit link back to what it's retrying, so the Admin Email
-- Delivery page can show retry history instead of a retry silently overwriting the original
-- failure record. See Documentations MD/delite-transactional-email.md.

alter table public.email_log add column retry_of uuid references public.email_log (id) on delete set null;
alter table public.email_log add column attempt_number integer not null default 1;

create index email_log_retry_of_idx on public.email_log (retry_of);

-- ===== 20260929100300_reconcile_admin_role_rls.sql =====
-- Reconciles the payment_attempts/email_log/orders/product_reviews SELECT (and product_reviews
-- UPDATE) policies from the legacy private.is_admin() boolean check onto the granular
-- private.has_admin_role(...) system, matching the role matrix used everywhere else new (e.g.
-- contact_enquiries) — owner/admin/support all handle payments, orders, and reviews per
-- Documentations MD/delite-admin.md's role matrix. private.is_admin() itself and profiles' own
-- policies are left untouched (profiles access is an owner/admin-user-management concern, out of
-- scope here — see Documentations MD/delite-production-operations.md, "Known limitations").
--
-- Safety backfill first: admin-bootstrap (see supabase/functions/admin-bootstrap) sets only the
-- legacy `is_admin` boolean, never `admin_role` — without this backfill, switching these policies
-- to has_admin_role() would silently lock out any account bootstrapped that way.
update public.profiles set admin_role = 'admin' where is_admin = true and admin_role is null;

drop policy if exists "payment_attempts_select_admin" on public.payment_attempts;
create policy "payment_attempts_select_admin"
  on public.payment_attempts for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

drop policy if exists "email_log_select_admin" on public.email_log;
create policy "email_log_select_admin"
  on public.email_log for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

drop policy if exists "orders_select_admin" on public.orders;
create policy "orders_select_admin"
  on public.orders for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

drop policy if exists "reviews_select_admin" on public.product_reviews;
create policy "reviews_select_admin"
  on public.product_reviews for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

drop policy if exists "reviews_update_admin" on public.product_reviews;
create policy "reviews_update_admin"
  on public.product_reviews for update
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

-- ===== 20260930090000_admin_payments_and_reviews_reporting.sql =====
-- Server-side reporting for the new Admin Payments and Reviews-history pages — see
-- Documentations MD/delite-production-operations.md. Follows the exact convention already
-- established by the admin_analytics_* functions (20260921100200_analytics_reporting_core.sql):
-- SECURITY DEFINER, search_path pinned empty, an explicit role check as the first statement, one
-- jsonb return value. Reuses private.analytics_require() verbatim for that role check — it's a
-- generic "raise if not one of these admin_role values" helper despite its name, not analytics-
-- specific, so this avoids duplicating the exact same three lines under a second name.
--
-- Both list functions return `{ rows: jsonb[], total: int }` — server-side filtering/sorting/
-- pagination throughout (a single query, total count via `count(*) over()` alongside the already-
-- limited page), never "fetch everything and filter in the browser".

create or replace function public.admin_payments_kpis(p_start timestamptz, p_end timestamptz)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'support']);

  select jsonb_build_object(
    'total_attempts', count(*) filter (where created_at >= p_start and created_at < p_end),
    'paid', count(*) filter (where created_at >= p_start and created_at < p_end and status = 'paid'),
    -- "Pending" groups every non-terminal state (created/pending/authorized) — the operationally
    -- useful "still in flight" bucket, not just the literal 'pending' enum value.
    'pending', count(*) filter (where created_at >= p_start and created_at < p_end and status in ('created', 'pending', 'authorized')),
    'failed', count(*) filter (where created_at >= p_start and created_at < p_end and status in ('failed', 'expired')),
    'refunded', count(*) filter (where created_at >= p_start and created_at < p_end and status = 'refunded'),
    'cod', count(*) filter (where created_at >= p_start and created_at < p_end and payment_method = 'cod')
  )
  into v_result
  from public.payment_attempts;

  -- Deliberately NOT period-scoped — this is a live operational backlog (paid, Odoo order still
  -- missing), not a historical count for the selected range.
  v_result := v_result || jsonb_build_object(
    'paid_awaiting_sync', (select count(*) from public.payment_attempts where odoo_sync_pending = true)
  );

  return v_result;
end;
$$;

revoke execute on function public.admin_payments_kpis(timestamptz, timestamptz) from public, anon;
grant execute on function public.admin_payments_kpis(timestamptz, timestamptz) to authenticated;

create or replace function public.admin_payments_list(
  p_status public.payment_status[] default null,
  p_method public.payment_method default null,
  p_sync_state text default null,
  p_start timestamptz default null,
  p_end timestamptz default null,
  p_search text default null,
  p_sort text default 'newest',
  p_limit int default 50,
  p_offset int default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_rows jsonb;
  v_total int;
begin
  perform private.analytics_require(array['owner', 'admin', 'support']);

  with base as (
    select
      pa.id, pa.created_at, pa.user_id, pa.amount, pa.currency, pa.status, pa.payment_method,
      pa.razorpay_order_id, pa.razorpay_payment_id, pa.odoo_sale_order_id, pa.order_id,
      pa.odoo_sync_pending, pa.odoo_sync_status, pa.retry_count, pa.last_retry_at,
      pa.last_sync_error_safe, pa.failure_reason_safe, pa.paid_at,
      o.odoo_order_name,
      au.email as customer_email, pr.full_name as customer_name,
      el.status as email_status
    from public.payment_attempts pa
    left join public.orders o on o.id = pa.order_id
    left join auth.users au on au.id = pa.user_id
    left join public.profiles pr on pr.id = pa.user_id
    left join lateral (
      select status from public.email_log where order_id = o.id order by created_at desc limit 1
    ) el on true
    where (p_status is null or pa.status = any(p_status))
      and (p_method is null or pa.payment_method = p_method)
      and (p_sync_state is null or p_sync_state = '' or pa.odoo_sync_status = p_sync_state)
      and (p_start is null or pa.created_at >= p_start)
      and (p_end is null or pa.created_at < p_end)
      and (
        p_search is null or p_search = '' or
        pr.full_name ilike '%' || p_search || '%' or
        au.email ilike '%' || p_search || '%' or
        o.odoo_order_name ilike '%' || p_search || '%' or
        pa.razorpay_order_id ilike '%' || p_search || '%' or
        pa.razorpay_payment_id ilike '%' || p_search || '%'
      )
  ),
  numbered as (
    select
      base.*,
      count(*) over () as total_count,
      row_number() over (
        order by
          case when p_sort = 'oldest' then created_at end asc,
          case when p_sort = 'amount_asc' then amount end asc,
          case when p_sort = 'amount_desc' then amount end desc,
          created_at desc
      ) as rn
    from base
  ),
  page as (
    select * from numbered order by rn limit p_limit offset p_offset
  )
  select
    coalesce(jsonb_agg(to_jsonb(page) - 'total_count' - 'rn' order by page.rn), '[]'::jsonb),
    coalesce(max(page.total_count), 0)
  into v_rows, v_total
  from page;

  return jsonb_build_object('rows', v_rows, 'total', v_total);
end;
$$;

revoke execute on function public.admin_payments_list(public.payment_status[], public.payment_method, text, timestamptz, timestamptz, text, text, int, int) from public, anon;
grant execute on function public.admin_payments_list(public.payment_status[], public.payment_method, text, timestamptz, timestamptz, text, text, int, int) to authenticated;

create or replace function public.admin_reviews_query(
  p_status text default null,
  p_rating_min int default null,
  p_rating_max int default null,
  p_start timestamptz default null,
  p_end timestamptz default null,
  p_search text default null,
  p_sort text default 'newest',
  p_limit int default 50,
  p_offset int default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_rows jsonb;
  v_total int;
begin
  perform private.analytics_require(array['owner', 'admin', 'support']);

  with base as (
    select
      r.id, r.odoo_template_id, r.rating, r.title, r.body, r.status, r.created_at, r.user_id,
      au.email as customer_email, pr.full_name as customer_name,
      mod_actor.full_name as moderated_by, mod_log.created_at as moderated_at
    from public.product_reviews r
    left join auth.users au on au.id = r.user_id
    left join public.profiles pr on pr.id = r.user_id
    left join lateral (
      select actor_id, created_at
      from public.admin_activity_log
      where target_type = 'product_review' and target_id = r.id::text and action = 'review.moderated'
      order by created_at desc
      limit 1
    ) mod_log on true
    left join public.profiles mod_actor on mod_actor.id = mod_log.actor_id
    where (p_status is null or p_status = 'all' or r.status = p_status)
      and (p_rating_min is null or r.rating >= p_rating_min)
      and (p_rating_max is null or r.rating <= p_rating_max)
      and (p_start is null or r.created_at >= p_start)
      and (p_end is null or r.created_at < p_end)
      and (
        p_search is null or p_search = '' or
        r.title ilike '%' || p_search || '%' or
        r.body ilike '%' || p_search || '%' or
        pr.full_name ilike '%' || p_search || '%' or
        au.email ilike '%' || p_search || '%'
      )
  ),
  numbered as (
    select
      base.*,
      count(*) over () as total_count,
      row_number() over (
        order by
          case when p_sort = 'oldest' then created_at end asc,
          created_at desc
      ) as rn
    from base
  ),
  page as (
    select * from numbered order by rn limit p_limit offset p_offset
  )
  select
    coalesce(jsonb_agg(to_jsonb(page) - 'total_count' - 'rn' order by page.rn), '[]'::jsonb),
    coalesce(max(page.total_count), 0)
  into v_rows, v_total
  from page;

  return jsonb_build_object('rows', v_rows, 'total', v_total);
end;
$$;

revoke execute on function public.admin_reviews_query(text, int, int, timestamptz, timestamptz, text, text, int, int) from public, anon;
grant execute on function public.admin_reviews_query(text, int, int, timestamptz, timestamptz, text, text, int, int) to authenticated;

-- ===== 20260930100000_admin_mfa_backend_enforcement.sql =====
-- MFA backend hardening — see Documentations MD/delite-auth-security.md. The REQUIRE_ADMIN_MFA
-- policy added previously was enforced only in the frontend route guard (RoleRoute), which is a
-- UX gate, not a real security boundary: a stolen AAL1 token could still call privileged Edge
-- Functions or write directly to RLS-protected tables. This migration makes the policy flag a
-- single Postgres-backed source of truth (replacing the env-var-only mechanism, which RLS could
-- never read) and adds real RLS-level enforcement for the handful of tables still written
-- directly by the client rather than through a service-role Edge Function.
--
-- Off by default (`false`) — zero behavior change until a deliberate manual flip. Never enabled
-- automatically by this migration.

create table private.app_config (
  key text primary key,
  value text not null,
  updated_at timestamptz not null default now()
);

comment on table private.app_config is 'Small server-side config store, e.g. require_admin_mfa. Not exposed via the API (private schema) — read only by SECURITY DEFINER helpers and the service-role Edge Function client. Toggling is a deliberate manual SQL step, not a UI, on purpose.';

insert into private.app_config (key, value) values ('require_admin_mfa', 'false');

-- SECURITY DEFINER so it can read private.app_config regardless of caller; STABLE so it can be
-- used cheaply inside an RLS policy (evaluated once per statement, not once per row, per
-- Postgres's own stable-function RLS optimization).
create or replace function private.admin_mfa_satisfied()
returns boolean
language sql
security definer
set search_path = ''
stable
as $$
  select case
    when (select value from private.app_config where key = 'require_admin_mfa') is distinct from 'true' then true
    else coalesce((select auth.jwt() ->> 'aal'), '') = 'aal2'
  end;
$$;

revoke execute on function private.admin_mfa_satisfied() from public, anon;
grant execute on function private.admin_mfa_satisfied() to authenticated;

-- Additive: AND the existing role check with the MFA check on every policy that lets an admin
-- write DIRECTLY (not through a service-role Edge Function) — cms_section_drafts, cms_media,
-- cms_promotions, product_reviews moderation, contact_enquiries status. Never replaces the role
-- check, never touches any SELECT-only policy, never touches tables already service-role-only
-- (payment_attempts, email_log, orders — those are hardened at the Edge Function layer instead,
-- see the new _shared/auth/requireAdmin.ts helper).

drop policy if exists "cms_section_drafts_write_content" on public.cms_section_drafts;
create policy "cms_section_drafts_write_content" on public.cms_section_drafts for all to authenticated
  using ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()))
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()));

drop policy if exists "cms_media_write_content" on public.cms_media;
create policy "cms_media_write_content" on public.cms_media for all to authenticated
  using ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()))
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()));

drop policy if exists "cms_promotions_write_content" on public.cms_promotions;
create policy "cms_promotions_write_content" on public.cms_promotions for all to authenticated
  using ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()))
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()));

drop policy if exists "reviews_update_admin" on public.product_reviews;
create policy "reviews_update_admin" on public.product_reviews for update to authenticated
  using ((select private.has_admin_role(array['owner','admin','support']::public.admin_role[])) and (select private.admin_mfa_satisfied()))
  with check ((select private.has_admin_role(array['owner','admin','support']::public.admin_role[])) and (select private.admin_mfa_satisfied()));

drop policy if exists "contact_enquiries_update_admin" on public.contact_enquiries;
create policy "contact_enquiries_update_admin" on public.contact_enquiries for update to authenticated
  using ((select private.has_admin_role(array['owner','admin','support']::public.admin_role[])) and (select private.admin_mfa_satisfied()))
  with check ((select private.has_admin_role(array['owner','admin','support']::public.admin_role[])) and (select private.admin_mfa_satisfied()));

-- ===== 20260930130000_narrow_profiles_admin_select.sql =====
-- Narrow the broad profiles_select_admin RLS policy — see Documentations MD/delite-auth-security.md,
-- "2026-09-30 security cleanup pass". Previously scoped to private.is_admin() (true for EVERY admin
-- role — content/merchandising/support/analytics included), letting any admin-role account read
-- every customer's and every other admin's full profiles row directly via PostgREST. Flagged (not
-- fixed) in the prior security-hardening pass; audited and fixed here.
--
-- Audit before changing anything (see the doc for the full trail): grepped every real consumer of
-- public.profiles across src/ and supabase/functions/.
--   - Frontend: only AuthContext.tsx's loadProfile() and Account.tsx, both always .eq('id', userId)
--     for the CALLER's own id — already fully covered by the untouched profiles_select_own policy.
--   - Every admin-* Edge Function (admin-users-manage, admin-system-health, requireAdmin.ts,
--     admin-bootstrap) reads profiles via the SERVICE-ROLE client, which bypasses RLS entirely —
--     never gated by this policy regardless of its scope.
--   - admin_payments_list/admin_reviews_query (and every other admin_analytics_*/has_admin_role/
--     admin_mfa_satisfied SECURITY DEFINER function) are owned by `postgres`, confirmed via
--     pg_roles.rolbypassrls = true — their internal `join public.profiles` also bypasses RLS,
--     regardless of this policy's scope.
-- Conclusion: NOTHING currently deployed depends on the broad grant — it was pure unnecessary
-- excess privilege. Narrowed to owner/admin (the two roles with genuine full-instance purview);
-- Admin Users/Orders/Payments/Reviews/Contact Enquiries are all unaffected by construction (none of
-- their real data paths are RLS-gated on profiles in the first place).
--
-- UPDATE/INSERT/DELETE policies on profiles are untouched (profiles_update_own only, no INSERT/
-- DELETE client policy exists) — this migration is SELECT-only, per explicit instruction not to
-- loosen or touch write policies in this pass.

drop policy if exists "profiles_select_admin" on public.profiles;

create policy "profiles_select_admin" on public.profiles for select to authenticated
  using ((select private.has_admin_role(array['owner','admin']::public.admin_role[])));

-- ===== 20260930150000_customer_mapping_guest_orders_returns.sql =====
-- Odoo-backed customer checkout/account/returns phase — see
-- Documentations MD/odoo-checkout-portal-returns.md for the architecture decision (React/Supabase
-- checkout kept, Odoo extended as backend-of-record for customer/address/order/return data — no
-- Odoo-hosted checkout handoff). Additive only; no existing migration edited.

-- ============================================================================
-- 1. Durable Supabase user <-> Odoo res.partner mapping (spec #2)
-- ============================================================================
-- Nullable, unique when set — one Supabase user maps to at most one Odoo partner, and one Odoo
-- partner is claimed by at most one Supabase user (prevents two different signed-in accounts from
-- silently converging on the same partner later). Never written by the browser — only by the
-- server-side resolution logic in _shared/orders/customerIdentity.ts.
alter table public.profiles add column if not exists odoo_partner_id integer;
create unique index if not exists profiles_odoo_partner_id_key on public.profiles (odoo_partner_id) where odoo_partner_id is not null;

comment on column public.profiles.odoo_partner_id is 'Resolved Odoo res.partner id for this customer — server-resolved only (email-match or created-on-first-order), never client-supplied. See customerIdentity.ts.';

-- ============================================================================
-- 2. Guest checkout support (spec #10-11) — orders.user_id becomes nullable
-- ============================================================================
-- A guest order has no Supabase account at all (anonymous sign-in is disabled on this project's
-- Auth settings and not something this session's tooling can enable — see
-- Documentations MD/odoo-checkout-portal-returns.md). guest_email/guest_name capture enough to
-- send the confirmation email and support a future "claim this order" flow; real commerce identity
-- still lives in Odoo (res.partner), never duplicated here as a second source of truth.
alter table public.orders alter column user_id drop not null;
alter table public.orders add column if not exists guest_email text;
alter table public.orders add column if not exists guest_name text;
alter table public.orders add column if not exists odoo_partner_id integer;

comment on column public.orders.guest_email is 'Set only for orders placed without a signed-in Supabase account (user_id is null). Never used for auth.';
comment on column public.orders.odoo_partner_id is 'The Odoo res.partner this order was placed against — mirrors payment_attempts.checkout_snapshot for convenient querying, Odoo remains authoritative.';

-- Guests can never read the orders RLS-select-own policy governs (no session at all) — the
-- existing `profiles_select_own`-style row check on orders (`auth.uid() = user_id`) already
-- correctly never matches a NULL user_id row for any signed-in customer, so no policy change is
-- needed here. Guest order confirmation is shown from data the server returns directly in the
-- create-order/payment-verify response, never re-fetched via RLS — see Checkout.tsx/
-- OrderConfirmation.tsx.

-- ============================================================================
-- 3. Checkout policy acceptance (spec #35-36)
-- ============================================================================
alter table public.orders add column if not exists policy_version text;
alter table public.orders add column if not exists policy_accepted_at timestamptz;

comment on column public.orders.policy_version is 'The Terms/Returns/Refund policy version string the customer accepted at checkout — see src/lib/policy.ts. Lets policy wording change later without confusing older orders.';

-- ============================================================================
-- 4. Return / exchange requests (spec #40, #45) — a REQUEST record only, never inventory-return
-- truth. Real reverse-transfer/return completion lives in Odoo; this table exists so a customer can
-- submit a request and staff can see/process it, matching the explicit instruction not to fake
-- "Returned"/"Refunded"/"Exchange complete" from Supabase alone.
-- ============================================================================
create type public.return_request_type as enum ('return', 'exchange');
create type public.return_request_status as enum ('requested', 'approved', 'rejected', 'completed');
create type public.return_request_reason as enum ('wrong_item', 'damaged', 'defective', 'does_not_fit', 'no_longer_needed', 'other');

create table public.return_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users(id) on delete set null, -- nullable: a guest's order can still be returned if they're later identified by order id + contact match (future work) — never required for the request table itself to exist
  order_id uuid not null references public.orders(id) on delete cascade,
  odoo_sale_order_id integer not null,
  odoo_partner_id integer not null,
  odoo_variant_id integer not null,
  odoo_picking_id integer, -- the delivering stock.picking this line was fulfilled by, when known — null until resolved server-side
  quantity integer not null check (quantity > 0),
  type public.return_request_type not null,
  reason public.return_request_reason not null,
  note text,
  desired_replacement_variant_id integer, -- exchange only
  status public.return_request_status not null default 'requested',
  odoo_return_picking_id integer, -- set once staff/an operator creates the real Odoo reverse-transfer for this request — see Known issues in the doc for why this pass doesn't create it automatically
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.return_requests is 'A customer-submitted return/exchange REQUEST — status stays "requested" until an operator creates/confirms the real Odoo return; this table is never the source of truth for inventory-return completion. See Documentations MD/odoo-checkout-portal-returns.md.';

create index return_requests_order_id_idx on public.return_requests (order_id);
create index return_requests_user_id_idx on public.return_requests (user_id) where user_id is not null;

alter table public.return_requests enable row level security;

create policy "return_requests_select_own" on public.return_requests for select to authenticated
  using ((select auth.uid()) = user_id);

create policy "return_requests_select_admin" on public.return_requests for select to authenticated
  using ((select private.has_admin_role(array['owner','admin','support']::public.admin_role[])));

-- No client INSERT/UPDATE policy — every write goes through the return-request Edge Function
-- (service-role), which re-validates ownership/eligibility server-side (spec #31/#42) rather than
-- trusting a browser-submitted quantity/eligibility check. `updated_at` is set explicitly by the
-- writing code on each update (no generic trigger convention exists elsewhere in this schema —
-- payment_attempts/orders already follow this same explicit-set pattern).

-- ===== 20261007160000_product_reviews_enrichment.sql =====
-- Review enrichment: reviewer name snapshot, verified-purchase badge, review photos.
-- See Documentations MD/delite-accounts-orders-reviews-admin.md, "Review enrichment".
--
-- reviewer_name is a snapshot taken at submission time (not a live join to profiles), same
-- reasoning as shipping_name/guest_name on orders already in this schema: a later profile name
-- change should never silently rewrite what a past reviewer's name reads as, and profiles isn't
-- publicly readable row-by-row anyway.
--
-- verified_purchase is set ONLY by the submit-review Edge Function after a live Odoo
-- sale.order.line check (never client-supplied) — see supabase/functions/submit-review/index.ts.

alter table public.product_reviews
  add column if not exists reviewer_name text,
  add column if not exists verified_purchase boolean not null default false,
  add column if not exists photo_paths text[] not null default '{}'::text[];

-- Storage bucket for review photos. Public read (approved-review photos are shown to every
-- visitor); insert restricted to the uploader's own folder (first path segment = their own
-- auth.uid()) so one user can never attribute an upload to another; no update policy (photos are
-- immutable once attached to a submitted review); admin delete for moderation cleanup, mirroring
-- marketing-media's existing admin-delete pattern.
insert into storage.buckets (id, name, public)
values ('review-media', 'review-media', true)
on conflict (id) do nothing;

create policy "review_media_read_public" on storage.objects
  for select
  using (bucket_id = 'review-media');

create policy "review_media_insert_own" on storage.objects
  for insert
  with check (
    bucket_id = 'review-media'
    and (select auth.uid())::text = (storage.foldername(name))[1]
  );

create policy "review_media_delete_admin" on storage.objects
  for delete
  using (
    bucket_id = 'review-media'
    and (select private.has_admin_role(array['owner'::admin_role, 'admin'::admin_role, 'support'::admin_role]))
  );

-- ===== 20261007161500_admin_reviews_query_verified_photos.sql =====
-- Surfaces the new verified_purchase/photo_paths columns (see
-- 20261007160000_product_reviews_enrichment.sql) in the admin reviews list/detail drawer, so a
-- moderator can see a verified-purchase badge and attached photos before approving/rejecting.
create or replace function public.admin_reviews_query(
  p_status text default null,
  p_rating_min integer default null,
  p_rating_max integer default null,
  p_start timestamptz default null,
  p_end timestamptz default null,
  p_search text default null,
  p_sort text default 'newest',
  p_limit integer default 50,
  p_offset integer default 0
)
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
declare
  v_rows jsonb;
  v_total int;
begin
  perform private.analytics_require(array['owner', 'admin', 'support']);

  with base as (
    select
      r.id, r.odoo_template_id, r.rating, r.title, r.body, r.status, r.created_at, r.user_id,
      r.verified_purchase, r.photo_paths,
      au.email as customer_email, pr.full_name as customer_name,
      mod_actor.full_name as moderated_by, mod_log.created_at as moderated_at
    from public.product_reviews r
    left join auth.users au on au.id = r.user_id
    left join public.profiles pr on pr.id = r.user_id
    left join lateral (
      select actor_id, created_at
      from public.admin_activity_log
      where target_type = 'product_review' and target_id = r.id::text and action = 'review.moderated'
      order by created_at desc
      limit 1
    ) mod_log on true
    left join public.profiles mod_actor on mod_actor.id = mod_log.actor_id
    where (p_status is null or p_status = 'all' or r.status = p_status)
      and (p_rating_min is null or r.rating >= p_rating_min)
      and (p_rating_max is null or r.rating <= p_rating_max)
      and (p_start is null or r.created_at >= p_start)
      and (p_end is null or r.created_at < p_end)
      and (
        p_search is null or p_search = '' or
        r.title ilike '%' || p_search || '%' or
        r.body ilike '%' || p_search || '%' or
        pr.full_name ilike '%' || p_search || '%' or
        au.email ilike '%' || p_search || '%'
      )
  ),
  numbered as (
    select
      base.*,
      count(*) over () as total_count,
      row_number() over (
        order by
          case when p_sort = 'oldest' then created_at end asc,
          created_at desc
      ) as rn
    from base
  ),
  page as (
    select * from numbered order by rn limit p_limit offset p_offset
  )
  select
    coalesce(jsonb_agg(to_jsonb(page) - 'total_count' - 'rn' order by page.rn), '[]'::jsonb),
    coalesce(max(page.total_count), 0)
  into v_rows, v_total
  from page;

  return jsonb_build_object('rows', v_rows, 'total', v_total);
end;
$function$;

-- ===== 20261013170000_create_product_media_bucket.sql =====
-- Product media cache bucket (Documentations MD/storefront-performance-2026-10.md,
-- "Product image caching"). Public-read, same pattern as marketing-media/review-media, but with
-- NO authenticated-write policy at all: every object here is written exclusively by
-- catalog-media's service-role cache-fill logic (Edge Functions bypass RLS via the service role
-- key), never by a human admin upload or any client-authenticated request. That's a smaller
-- write-attack-surface than marketing-media's admin-role-gated policy, not a weaker one.
--
-- Objects are content-addressed by Odoo's own write_date (see buildStorageMediaPath in
-- _shared/odoo/catalog.ts) so a stale object is never served under a URL a current page
-- references — an Odoo image update naturally produces a new path, not an update-in-place.

insert into storage.buckets (id, name, public)
values ('product-media', 'product-media', true)
on conflict (id) do nothing;

create policy "product_media_read_public" on storage.objects for select
  using (bucket_id = 'product-media');

-- ===== 20261016120000_product_reviews_seed_support.sql =====
-- Seed/demo review support. See Documentations MD/seed-demo-reviews.md.
--
-- 1. rating becomes numeric(2,1) restricted to half-star steps (1, 1.5 ... 5) so a 3.5-star review
--    can be stored. Real customer submissions still send whole numbers (the form is unchanged).
-- 2. user_id becomes nullable: seeded demo reviews have no backing auth.users account. The
--    existing unique (odoo_template_id, user_id) constraint keeps working because NULLs are
--    distinct, and every join to auth.users/profiles in the admin RPCs is already a left join.
-- 3. is_seed flags demo rows so they can be removed in one statement:
--      delete from public.product_reviews where is_seed;

alter table public.product_reviews
  drop constraint if exists product_reviews_rating_check;

alter table public.product_reviews
  alter column rating type numeric(2,1) using rating::numeric(2,1);

alter table public.product_reviews
  add constraint product_reviews_rating_check
  check (rating between 1 and 5 and (rating * 2) = trunc(rating * 2));

alter table public.product_reviews
  alter column user_id drop not null;

alter table public.product_reviews
  add column if not exists is_seed boolean not null default false;

create index if not exists product_reviews_is_seed_idx
  on public.product_reviews (is_seed) where is_seed;

-- ===== 20261022120000_deals_page_cms.sql =====
-- Deals & Offers page: a CMS page ("deals") whose sections the client switches on/off, reorders and
-- edits from Admin → Website → Deals & Offers, using the same draft/publish model as the homepage
-- (cms_pages / cms_sections / cms_section_drafts / cms_section_published). Safe to re-run.
-- See Documentations MD/deals-and-offers-page.md.
--
-- `visible` on each section row IS the feature flag. The storefront also carries the same defaults
-- in code (src/data/dealsSections.ts), so /deals works even before this migration is applied; keep
-- the two in step when adding a section.

do $$
declare
  v_page_id uuid;
  v_section_id uuid;
  v_row record;
begin
  select id into v_page_id from public.cms_pages where slug = 'deals';
  if v_page_id is null then
    insert into public.cms_pages (slug, title) values ('deals', 'Deals & Offers') returning id into v_page_id;
  end if;

  for v_row in
    select * from (values
      -- key,              type,             required, order, visible, content
      ('settings',         'settings',       true,     5,     true,  '{"pageEnabled": true}'::jsonb),
      ('message-strip',    'message-strip',  false,    8,     false, '{}'::jsonb),
      ('hero',             'hero',           false,    10,    true,  '{}'::jsonb),
      ('campaign',         'campaign',       false,    20,    false, '{}'::jsonb),
      ('hot-picks',        'product-rail',   false,    40,    true,  '{}'::jsonb),
      ('offer-category',   'product-rail',   false,    50,    false, '{}'::jsonb),
      ('budget',           'budget',         false,    60,    true,  '{}'::jsonb),
      ('car-offers',       'car-offers',     false,    70,    true,  '{}'::jsonb),
      ('new-arrivals',     'product-rail',   false,    80,    true,  '{}'::jsonb),
      ('top-rated',        'product-rail',   false,    90,    false, '{}'::jsonb),
      ('biggest-savings',  'product-rail',   false,    100,   false, '{}'::jsonb),
      ('combos',           'combos',         false,    110,   false, '{}'::jsonb),
      ('brand-strip',      'brand-strip',    false,    120,   true,  '{}'::jsonb),
      ('whatsapp',         'whatsapp',       false,    130,   false, '{}'::jsonb)
    ) as t(section_key, section_type, is_required, display_order, visible, content)
  loop
    select id into v_section_id from public.cms_sections where page_id = v_page_id and section_key = v_row.section_key;
    if v_section_id is null then
      insert into public.cms_sections (page_id, section_key, section_type, is_required)
        values (v_page_id, v_row.section_key, v_row.section_type, v_row.is_required)
        returning id into v_section_id;

      insert into public.cms_section_drafts (section_id, display_order, visible, content)
        values (v_section_id, v_row.display_order, v_row.visible, v_row.content);
      insert into public.cms_section_published (section_id, display_order, visible, content)
        values (v_section_id, v_row.display_order, v_row.visible, v_row.content);
    end if;
  end loop;
end $$;

-- "Top rated" section: products ranked by their approved reviews' average. Demo reviews
-- (product_reviews.is_seed) are excluded unless the client explicitly opts in, so the default is
-- an honest list of what real customers said. SECURITY INVOKER: the existing RLS policy
-- (approved reviews are publicly readable) is the only access rule — this adds none.
create or replace function public.top_rated_products(
  p_limit integer default 12,
  p_min_reviews integer default 5,
  p_include_seed boolean default false
)
returns table (odoo_template_id integer, avg_rating numeric, review_count integer)
language sql
stable
security invoker
set search_path = ''
as $$
  select r.odoo_template_id,
         round(avg(r.rating)::numeric, 2) as avg_rating,
         count(*)::integer as review_count
  from public.product_reviews r
  where r.status = 'approved'
    and (p_include_seed or not r.is_seed)
  group by r.odoo_template_id
  having count(*) >= greatest(p_min_reviews, 1)
  order by avg(r.rating) desc, count(*) desc
  limit least(greatest(p_limit, 1), 48);
$$;

grant execute on function public.top_rated_products(integer, integer, boolean) to anon, authenticated;

-- ===== 20261022150000_admin_reviews_query_half_stars_and_demo.sql =====
-- Admin reviews list, brought up to date with the review schema changes:
--   * ratings can now be half stars (product_reviews.rating is numeric(2,1), migration 20261016120000),
--     so the rating filters are numeric — the old integer parameters could not express "3.5";
--   * demo/seeded reviews (is_seed) are flagged and filterable (p_source: 'real' | 'demo' | 'all',
--     default 'real' so the moderation queue/history is not drowned by tens of thousands of demo rows);
--   * the row now carries is_seed and reviewer_name (demo reviews have no linked customer account);
--   * the result includes per-status counts for the chosen source plus real/demo totals, for the tab badges;
--   * sort can be newest | oldest | highest | lowest;
--   * search also matches the reviewer name.
-- The old integer-parameter signature is dropped (two overloads would make the RPC call ambiguous).
-- Used by the admin-reviews-list Edge Function. Safe to re-run.

drop function if exists public.admin_reviews_query(text, integer, integer, timestamptz, timestamptz, text, text, integer, integer);

create or replace function public.admin_reviews_query(
  p_status text default null,
  p_rating_min numeric default null,
  p_rating_max numeric default null,
  p_start timestamptz default null,
  p_end timestamptz default null,
  p_search text default null,
  p_sort text default 'newest',
  p_limit integer default 50,
  p_offset integer default 0,
  p_source text default 'real'
)
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
declare
  v_rows jsonb;
  v_total int;
  v_counts jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'support']);

  with base as (
    select
      r.id, r.odoo_template_id, r.rating, r.title, r.body, r.status, r.created_at, r.user_id,
      r.verified_purchase, r.photo_paths, r.is_seed, r.reviewer_name,
      au.email as customer_email, pr.full_name as customer_name,
      mod_actor.full_name as moderated_by, mod_log.created_at as moderated_at
    from public.product_reviews r
    left join auth.users au on au.id = r.user_id
    left join public.profiles pr on pr.id = r.user_id
    left join lateral (
      select actor_id, created_at
      from public.admin_activity_log
      where target_type = 'product_review' and target_id = r.id::text and action = 'review.moderated'
      order by created_at desc
      limit 1
    ) mod_log on true
    left join public.profiles mod_actor on mod_actor.id = mod_log.actor_id
    where (p_status is null or p_status = 'all' or r.status = p_status)
      and (
        p_source = 'all'
        or (p_source = 'demo' and r.is_seed)
        or (p_source is distinct from 'demo' and p_source is distinct from 'all' and not r.is_seed)
      )
      and (p_rating_min is null or r.rating >= p_rating_min)
      and (p_rating_max is null or r.rating <= p_rating_max)
      and (p_start is null or r.created_at >= p_start)
      and (p_end is null or r.created_at < p_end)
      and (
        p_search is null or p_search = '' or
        r.title ilike '%' || p_search || '%' or
        r.body ilike '%' || p_search || '%' or
        r.reviewer_name ilike '%' || p_search || '%' or
        pr.full_name ilike '%' || p_search || '%' or
        au.email ilike '%' || p_search || '%'
      )
  ),
  numbered as (
    select
      base.*,
      count(*) over () as total_count,
      row_number() over (
        order by
          case when p_sort = 'oldest' then created_at end asc,
          case when p_sort = 'highest' then rating end desc,
          case when p_sort = 'lowest' then rating end asc,
          created_at desc
      ) as rn
    from base
  ),
  page as (
    select * from numbered order by rn limit p_limit offset p_offset
  )
  select
    coalesce(jsonb_agg(to_jsonb(page) - 'total_count' - 'rn' order by page.rn), '[]'::jsonb),
    coalesce(max(page.total_count), 0)
  into v_rows, v_total
  from page;

  -- Tab/source badges: status counts for the chosen source (ignoring the other filters), and the
  -- real/demo split over everything.
  select jsonb_build_object(
    'pending',  count(*) filter (where status = 'pending'  and src_ok),
    'approved', count(*) filter (where status = 'approved' and src_ok),
    'rejected', count(*) filter (where status = 'rejected' and src_ok),
    'all',      count(*) filter (where src_ok),
    'real',     count(*) filter (where not is_seed),
    'demo',     count(*) filter (where is_seed)
  )
  into v_counts
  from (
    select
      r.status,
      r.is_seed,
      (
        p_source = 'all'
        or (p_source = 'demo' and r.is_seed)
        or (p_source is distinct from 'demo' and p_source is distinct from 'all' and not r.is_seed)
      ) as src_ok
    from public.product_reviews r
  ) c;

  return jsonb_build_object('rows', v_rows, 'total', v_total, 'counts', v_counts);
end;
$function$;

revoke execute on function public.admin_reviews_query(text, numeric, numeric, timestamptz, timestamptz, text, text, integer, integer, text) from public, anon;
grant execute on function public.admin_reviews_query(text, numeric, numeric, timestamptz, timestamptz, text, text, integer, integer, text) to authenticated;

-- ===== 20261022170000_pdp_trust_strip_section.sql =====
-- The product-page promise strip (under Buy Now) becomes admin-editable: a 'pdp-trust-strip' section on the
-- existing 'site-chrome' CMS page (alongside announcement-bar / navigation / footer). Seeded with the two
-- messages that were hardcoded before, so the page looks the same until an admin changes it. Safe to re-run.

do $$
declare
  v_page_id uuid;
  v_section_id uuid;
  v_content jsonb := jsonb_build_object(
    'items', jsonb_build_array(
      jsonb_build_object('id', 'returns', 'text', '30-day money-back guarantee', 'icon', 'returns'),
      jsonb_build_object('id', 'shipping', 'text', 'Shipping in 2–3 business days', 'icon', 'truck')
    ),
    'intervalMs', 3200,
    'showIcons', true
  );
begin
  select id into v_page_id from public.cms_pages where slug = 'site-chrome';
  if v_page_id is null then
    raise exception 'site-chrome page missing';
  end if;
  if exists (select 1 from public.cms_sections where page_id = v_page_id and section_key = 'pdp-trust-strip') then
    return;
  end if;

  insert into public.cms_sections (page_id, section_key, section_type, is_required)
    values (v_page_id, 'pdp-trust-strip', 'pdp-trust-strip', false)
    returning id into v_section_id;
  insert into public.cms_section_drafts (section_id, display_order, content) values (v_section_id, 40, v_content);
  insert into public.cms_section_published (section_id, display_order, content) values (v_section_id, 40, v_content);
end $$;

-- ===== 20261022180000_homepage_trending_accessories_and_image_banners.sql =====
-- Homepage gets four new admin-controlled sections (they appear in Admin -> Website -> Homepage, where they can be
-- reordered, hidden and edited like the others):
--   trending-accessories  a product rail (products picked in the admin; falls back to the Odoo "trending" category)
--   image-banner-1/2/3    empty landscape image spaces - render nothing until the admin uploads an image
-- Positions: banner 1 under the category strip, trending accessories after Trending, banner 2 between Top Categories
-- (car) and the promo banners, banner 3 between Top Categories (bike) and testimonials. Safe to re-run.

do $$
declare
  v_page_id uuid;
  v_section_id uuid;
  v_row record;
begin
  select id into v_page_id from public.cms_pages where slug = 'homepage';
  if v_page_id is null then
    raise exception 'homepage page missing';
  end if;

  for v_row in
    select * from (values
      ('image-banner-1',       'image-banner',  35),
      ('trending-accessories', 'product-rail',  45),
      ('image-banner-2',       'image-banner',  75),
      ('image-banner-3',       'image-banner',  95)
    ) as t(section_key, section_type, display_order)
  loop
    continue when exists (select 1 from public.cms_sections where page_id = v_page_id and section_key = v_row.section_key);
    insert into public.cms_sections (page_id, section_key, section_type, is_required)
      values (v_page_id, v_row.section_key, v_row.section_type, false)
      returning id into v_section_id;
    insert into public.cms_section_drafts (section_id, display_order, content) values (v_section_id, v_row.display_order, '{}'::jsonb);
    insert into public.cms_section_published (section_id, display_order, content) values (v_section_id, v_row.display_order, '{}'::jsonb);
  end loop;
end $$;

-- ===== 20261022190000_blog_posts.sql =====
-- Blog / info posts, written and published from the admin (Admin -> Website -> Blog).
--
-- Text fields are stored per language as jsonb: { "en": ..., "hi": ..., "gu": ... }. English is required; an empty
-- Hindi/Gujarati entry makes the storefront fall back to English. `body` is a list of simple blocks per language
-- (heading / paragraph / image / gallery / quote) - never raw HTML - so staff cannot break the page layout and the
-- storefront never has to trust markup.
--
-- Visibility: the public sees a post only when status = 'published' AND published_at <= now() (so a future
-- published_at schedules it). Admins (owner / admin / content) see and edit everything, including drafts.
--
-- Also seeds the homepage "Latest from the blog" section (blog-latest) and two DRAFT sample posts so the editor has
-- something to open; the samples are not public until someone publishes them. Safe to re-run.

create table if not exists public.blog_posts (
  id            uuid primary key default gen_random_uuid(),
  slug          text not null unique check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$' and length(slug) <= 120),
  status        text not null default 'draft' check (status in ('draft', 'published')),
  published_at  timestamptz,
  category      text not null default 'Guides' check (length(category) between 1 and 40),
  layout        text not null default 'standard' check (layout in ('standard', 'hero', 'split', 'gallery')),
  cover_image   text check (cover_image is null or length(cover_image) <= 600),
  cover_alt     text check (cover_alt is null or length(cover_alt) <= 200),
  show_products boolean not null default false,
  product_ids   integer[] not null default '{}' check (cardinality(product_ids) <= 8),
  title         jsonb not null default '{}'::jsonb check (coalesce(title ->> 'en', '') <> ''),
  excerpt       jsonb not null default '{}'::jsonb,
  body          jsonb not null default '{}'::jsonb,
  author_name   text check (author_name is null or length(author_name) <= 80),
  created_by    uuid references auth.users (id) on delete set null,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create index if not exists blog_posts_published_idx on public.blog_posts (published_at desc) where status = 'published';

alter table public.blog_posts enable row level security;

drop policy if exists "blog_posts_select_public" on public.blog_posts;
create policy "blog_posts_select_public" on public.blog_posts for select to anon, authenticated
  using (status = 'published' and published_at is not null and published_at <= now());

drop policy if exists "blog_posts_select_admin" on public.blog_posts;
create policy "blog_posts_select_admin" on public.blog_posts for select to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'content']::public.admin_role[])));

drop policy if exists "blog_posts_insert_admin" on public.blog_posts;
create policy "blog_posts_insert_admin" on public.blog_posts for insert to authenticated
  with check ((select private.has_admin_role(array['owner', 'admin', 'content']::public.admin_role[])));

drop policy if exists "blog_posts_update_admin" on public.blog_posts;
create policy "blog_posts_update_admin" on public.blog_posts for update to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'content']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner', 'admin', 'content']::public.admin_role[])));

drop policy if exists "blog_posts_delete_admin" on public.blog_posts;
create policy "blog_posts_delete_admin" on public.blog_posts for delete to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'content']::public.admin_role[])));

-- Homepage "Latest from the blog" section (listed in Admin -> Website -> Homepage like the others).
do $$
declare
  v_page_id uuid;
  v_section_id uuid;
begin
  select id into v_page_id from public.cms_pages where slug = 'homepage';
  if v_page_id is null then
    raise exception 'homepage page missing';
  end if;
  if not exists (select 1 from public.cms_sections where page_id = v_page_id and section_key = 'blog-latest') then
    insert into public.cms_sections (page_id, section_key, section_type, is_required)
      values (v_page_id, 'blog-latest', 'blog-latest', false)
      returning id into v_section_id;
    insert into public.cms_section_drafts (section_id, display_order, content) values (v_section_id, 99, '{}'::jsonb);
    insert into public.cms_section_published (section_id, display_order, content) values (v_section_id, 99, '{}'::jsonb);
  end if;
end $$;

-- Two draft sample posts (English only; Hindi/Gujarati fall back to English until someone adds them).
insert into public.blog_posts (slug, status, category, layout, show_products, title, excerpt, body, author_name)
values
  (
    'how-to-choose-the-right-seat-covers',
    'draft', 'Guides', 'standard', false,
    '{"en": "How to choose the right seat covers for your car"}'::jsonb,
    '{"en": "Leather, fabric or vegan leather? A quick guide to picking seat covers that fit well, last long and suit your budget."}'::jsonb,
    '{"en": [
      {"type": "paragraph", "text": "Seat covers protect your original upholstery, keep the cabin cooler or warmer and make an older car feel new. The right pair depends on your climate, your budget and how you use the car."},
      {"type": "heading", "text": "1. Pick the material"},
      {"type": "paragraph", "text": "Fabric covers breathe well and suit hot weather. Vegan leather looks premium and wipes clean. Genuine leather feels the best but costs more and needs care."},
      {"type": "heading", "text": "2. Insist on a model-specific fit"},
      {"type": "paragraph", "text": "Universal covers slip and wrinkle. Covers made for your exact model follow the seat shape, leave the airbag seams free and stay in place."},
      {"type": "quote", "text": "A good seat cover should look like it came from the factory.", "by": "Delite Auto Accessories"},
      {"type": "heading", "text": "3. Get it fitted properly"},
      {"type": "paragraph", "text": "Fitting takes about an hour at our Ahmedabad store. A neat installation matters as much as the cover itself."}
    ]}'::jsonb,
    'Delite Auto'
  ),
  (
    'five-care-tips-to-keep-your-car-new',
    'draft', 'Care tips', 'standard', false,
    '{"en": "5 simple care tips to keep your car looking new"}'::jsonb,
    '{"en": "Small habits that protect paint, interior and electronics, especially through the Indian summer and monsoon."}'::jsonb,
    '{"en": [
      {"type": "paragraph", "text": "You do not need a lot of time or money to keep a car looking good. These five habits make the biggest difference."},
      {"type": "heading", "text": "Wash in the shade"},
      {"type": "paragraph", "text": "Washing under direct sun leaves water spots. Park in the shade and use a microfibre cloth to dry."},
      {"type": "heading", "text": "Protect the dashboard"},
      {"type": "paragraph", "text": "A dashboard mat and a sunshade reduce cracking and fading from heat."},
      {"type": "heading", "text": "Use floor mats that fit"},
      {"type": "paragraph", "text": "Custom mats catch mud and water in the monsoon and are easy to rinse."}
    ]}'::jsonb,
    'Delite Auto'
  )
on conflict (slug) do nothing;

