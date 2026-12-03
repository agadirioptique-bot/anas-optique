-- OPTICOR — Excel history without invented dates (SPEC §12, decided 2026-12-03).
--
-- The optician's sheet dates only 90 of its 2279 lines. A history order now keeps the date
-- written in the sheet, or no date at all (no estimate any more). Only history orders may lack a
-- date: an app order, its payments and its status history always have one.
-- Undated orders stay out of every date-range KPI by themselves (null never falls in a range);
-- the screens show « Date inconnue ».

-- ---------------------------------------------------------------------------
-- 1. Orders
-- ---------------------------------------------------------------------------
alter table public.orders alter column created_at drop not null;
alter table public.orders add constraint orders_created_at_known
  check (created_at is not null or source = 'legacy');

alter table public.orders drop constraint orders_delivered;
alter table public.orders add constraint orders_delivered
  check (status <> 'delivered' or delivered_at is not null or source = 'legacy');

-- ---------------------------------------------------------------------------
-- 2. Payments and status history of an undated history order have no date either.
-- ---------------------------------------------------------------------------
alter table public.payments alter column received_at drop not null;
alter table public.order_status_history alter column changed_at drop not null;

-- tg_argv[0] = the date column of the table.
create function private.require_known_date()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if to_jsonb(new) ->> tg_argv[0] is null
     and not exists (select 1 from public.orders o where o.id = new.order_id and o.source = 'legacy') then
    raise exception 'OPTICOR:INVALID_INPUT' using detail = tg_table_name || '.' || tg_argv[0] || ' is required';
  end if;
  return new;
end;
$$;

create trigger payments_require_known_date
  before insert or update of received_at on public.payments
  for each row execute function private.require_known_date('received_at');

create trigger order_status_history_require_known_date
  before insert or update of changed_at on public.order_status_history
  for each row execute function private.require_known_date('changed_at');

-- ---------------------------------------------------------------------------
-- 3. Loyalty: a client who reached the threshold on an undated order is loyal « since » an
--    unknown date. A client who is not loyal still has no date.
-- ---------------------------------------------------------------------------
alter table public.clients drop constraint clients_loyal_since;
alter table public.clients add constraint clients_loyal_since
  check (loyal_since is null or is_loyal);

-- ---------------------------------------------------------------------------
-- 4. kpi_activity: undated orders have no day in the calendar (same function, one more filter).
-- ---------------------------------------------------------------------------
create or replace function public.kpi_activity(p_store_id uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_today date := public.business_date(now());
  v_monday date := date_trunc('week', v_today::timestamp)::date;
  v_result jsonb;
begin
  perform private.require_super_admin();

  with
  days as (
    select public.business_date(o.created_at) as d,
           count(*)::int as n,
           bool_or(o.source = 'legacy') as legacy
      from public.orders o
     where o.status <> 'cancelled'
       and o.created_at is not null
       and (p_store_id is null or o.store_id = p_store_id)
     group by 1
  ),
  ref_years as (
    select extract(year from d)::int as y, sum(n) as total
      from days
     where d < make_date(extract(year from v_today)::int, 1, 1)
     group by 1
    having count(distinct extract(month from d)) >= 10
  ),
  -- Every day of the reference years: a day without orders counts as 0.
  cal as (
    select g::date as d,
           ry.y,
           ry.total::numeric / (make_date(ry.y + 1, 1, 1) - make_date(ry.y, 1, 1)) as year_per_day,
           coalesce(dd.n, 0) as n
      from ref_years ry
      cross join lateral generate_series(make_date(ry.y, 1, 1)::timestamp, make_date(ry.y, 12, 31)::timestamp, interval '1 day') g
      left join days dd on dd.d = g::date
  ),
  months as (
    select k, avg(idx) as idx
      from (
        select y, extract(month from d)::int as k, avg(n) / max(year_per_day) as idx
          from cal
         group by y, 2
      ) m
     group by k
  ),
  weeks as (
    select k, avg(idx) as idx
      from (
        select y, least(extract(week from d)::int, 52) as k, avg(n) / max(year_per_day) as idx
          from cal
         group by y, 2
      ) w
     group by k
  ),
  months_lvl as (
    select k, idx,
           case
             when percent_rank() over (order by idx) <= 0.25 and idx < 1 then 'calm'
             when percent_rank() over (order by idx desc) <= 0.25 and idx > 1 then 'busy'
             else 'normal'
           end as level
      from months
  ),
  weeks_lvl as (
    select k, idx,
           case
             when percent_rank() over (order by idx) <= 0.25 and idx < 1 then 'calm'
             when percent_rank() over (order by idx desc) <= 0.25 and idx > 1 then 'busy'
             else 'normal'
           end as level
      from weeks
  ),
  upcoming as (
    select g::date as start, least(extract(week from g)::int, 52) as k
      from generate_series(v_monday::timestamp, v_monday::timestamp + interval '51 weeks', interval '1 week') g
  )
  select jsonb_build_object(
    'today', v_today,
    'days', (
      select coalesce(jsonb_agg(jsonb_build_object('d', d, 'n', n, 'legacy', legacy) order by d), '[]'::jsonb)
        from days
    ),
    'years', (select coalesce(jsonb_agg(y order by y), '[]'::jsonb) from ref_years),
    'months', (
      select coalesce(jsonb_agg(jsonb_build_object('month', k, 'index', round(idx, 2), 'level', level) order by k), '[]'::jsonb)
        from months_lvl
    ),
    'weeks', (
      select coalesce(jsonb_agg(jsonb_build_object('week', k, 'index', round(idx, 2), 'level', level) order by k), '[]'::jsonb)
        from weeks_lvl
    ),
    'upcoming', (
      select coalesce(jsonb_agg(jsonb_build_object('start', u.start, 'week', u.k, 'index', round(w.idx, 2), 'level', w.level) order by u.start), '[]'::jsonb)
        from upcoming u
        join weeks_lvl w on w.k = u.k
    )
  ) into v_result;
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. search_global: undated orders after the dated ones (same function, nulls last).
-- ---------------------------------------------------------------------------
create or replace function public.search_global(q text)
returns jsonb
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  v_q text := btrim(coalesce(q, ''));
  v_match text[];
  v_digits text := regexp_replace(v_q, '[^0-9]', '', 'g');
  v_phone text;
  v_clients jsonb;
  v_orders jsonb := '[]'::jsonb;
begin
  if length(v_q) < 2 then
    return jsonb_build_object('clients', '[]'::jsonb, 'orders', '[]'::jsonb);
  end if;

  -- Phones are stored +212XXXXXXXXX; "06 12 34 56 78" → "612345678".
  v_phone := case
               when v_digits like '212%' then substr(v_digits, 4)
               when v_digits like '0%' then substr(v_digits, 2)
               else v_digits
             end;

  select coalesce(jsonb_agg(r order by r.score desc, r.full_name), '[]'::jsonb)
    into v_clients
    from (
      select c.id, c.full_name, c.phone_e164, c.is_loyal,
             extensions.similarity(c.full_name, v_q) as score
        from public.clients c
       where c.full_name ilike '%' || v_q || '%'
          or extensions.similarity(c.full_name, v_q) > 0.3
          or (length(v_phone) >= 4 and c.phone_e164 like '%' || v_phone || '%')
       order by score desc, c.full_name
       limit 10
    ) r;

  v_match := regexp_match(v_q, '^(?:([A-Za-z]{2,5})[- ]?)?(?:([A-Za-z]{1,2})[- ])?0*([0-9]{1,9})$');
  if v_match is not null then
    select coalesce(jsonb_agg(r order by r.created_at desc nulls last), '[]'::jsonb)
      into v_orders
      from (
        select o.id, n.display_number, c.full_name as client_name, o.status, o.created_at
          from public.orders o
          join public.order_numbers n on n.order_id = o.id
          join public.stores s on s.id = o.store_id
          join public.clients c on c.id = o.client_id
         where o.slip_number = v_match[3]::int
           and (v_match[1] is null or s.prefix = upper(v_match[1]))
           and (v_match[2] is null or o.booklet = upper(v_match[2]))
         order by o.created_at desc nulls last
         limit 10
      ) r;
  end if;

  return jsonb_build_object('clients', v_clients, 'orders', v_orders);
end;
$$;
