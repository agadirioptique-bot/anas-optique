-- OPTICOR — « Monture seule » : a frame sold over the counter, without client nor paper slip
-- (SPEC §5.3, §6, §8; decided 2026-12-12).
--
-- * orders.kind: 'glasses' (the usual order) or 'frame_sale'. A frame sale has no client, no
--   prescription, no lens; booklet 'V' with an automatic number per store (CNT-V-00001);
--   delivered and paid in full when it is recorded; stock leaves the store like any sale.
-- * create_frame_sale(payload) writes it in one transaction.
-- * order_overview / search_global: a frame sale has no client (left join).
-- * KPIs: frame sales count everywhere except the workshop times (never in the workshop).

-- ---------------------------------------------------------------------------
-- 1. Order kind, client optional for a frame sale, booklet V reserved
-- ---------------------------------------------------------------------------
create type public.order_kind as enum ('glasses', 'frame_sale');

alter table public.orders add column kind public.order_kind not null default 'glasses';
alter table public.orders alter column client_id drop not null;
alter table public.orders add constraint orders_client_required check (client_id is not null or kind = 'frame_sale');

-- Booklet V = frame sales only (their numbers are given by create_frame_sale); a paper booklet
-- typed in Nouvelle commande may not use it.
create function private.orders_booklet_v()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (new.kind = 'frame_sale') <> (new.booklet = 'V') then
    raise exception 'OPTICOR:INVALID_INPUT';
  end if;
  return new;
end;
$$;

create trigger orders_booklet_v
  before insert on public.orders
  for each row execute function private.orders_booklet_v();

-- ---------------------------------------------------------------------------
-- 2. create_frame_sale(payload) → { order_id, display_number }
-- payload: { store_id, items: [{category_id, qty}], total, method_id }
--   exactly one frame (qty 1), other items = contact lenses / accessories (qty > 0);
--   total ≥ items at today's sale price; paid in full with method_id.
-- ---------------------------------------------------------------------------
create function public.create_frame_sale(payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_store_id uuid := (payload ->> 'store_id')::uuid;
  v_items jsonb := coalesce(payload -> 'items', '[]'::jsonb);
  v_total numeric(12,2) := (payload ->> 'total')::numeric;
  v_method uuid := (payload ->> 'method_id')::uuid;
  v_items_price numeric(12,2) := 0;
  v_frames int := 0;
  v_item jsonb;
  v_category record;
  v_slip int;
  v_order_id uuid;
  v_display text;
begin
  perform private.require_store_access(v_store_id);
  if v_total is null or v_total < 0 or jsonb_typeof(v_items) <> 'array' or jsonb_array_length(v_items) = 0
     or v_method is null then
    raise exception 'OPTICOR:INVALID_INPUT';
  end if;
  perform private.check_list_item(v_method, 'payment_methods');

  -- Items: active categories, price = today's sale price; exactly one frame, qty 1.
  for v_item in select value from jsonb_array_elements(v_items) loop
    select c.sale_price, t.is_frame into v_category
      from public.product_categories c
      join public.product_types t on t.id = c.product_type_id
     where c.id = (v_item ->> 'category_id')::uuid and not c.is_archived and not t.is_archived;
    if not found or coalesce((v_item ->> 'qty')::int, 0) <= 0 then
      raise exception 'OPTICOR:INVALID_INPUT';
    end if;
    if v_category.is_frame then
      if (v_item ->> 'qty')::int <> 1 then
        raise exception 'OPTICOR:FRAME_RULE';
      end if;
      v_frames := v_frames + 1;
    end if;
    v_items_price := v_items_price + v_category.sale_price * (v_item ->> 'qty')::int;
  end loop;
  if v_frames <> 1 then
    raise exception 'OPTICOR:FRAME_RULE';
  end if;
  if (select count(distinct value ->> 'category_id') from jsonb_array_elements(v_items)) <> jsonb_array_length(v_items) then
    raise exception 'OPTICOR:INVALID_INPUT';
  end if;
  if v_total < v_items_price then
    raise exception 'OPTICOR:TOTAL_BELOW_ITEMS';
  end if;

  -- Next number in this store's booklet V (one sale at a time per store).
  perform pg_advisory_xact_lock(hashtextextended('opticor:frame_sale:' || v_store_id::text, 0));
  select coalesce(max(slip_number), 0) + 1 into v_slip
    from public.orders
   where store_id = v_store_id and booklet = 'V';

  insert into public.orders (
    store_id, client_id, booklet, slip_number, kind, status,
    subtotal, discount_amount, discount_source, frame_revenue, client_own_frame, delivered_at
  ) values (
    v_store_id, null, 'V', v_slip, 'frame_sale', 'delivered',
    v_total, 0, 'none', v_total, false, now()
  )
  returning id into v_order_id;

  -- Items + stock (sorted so concurrent sales lock in the same order).
  for v_item in
    select value from jsonb_array_elements(v_items) order by value ->> 'category_id'
  loop
    insert into public.order_items (order_id, category_id, qty, unit_price)
    select v_order_id, c.id, (v_item ->> 'qty')::int, c.sale_price
      from public.product_categories c
     where c.id = (v_item ->> 'category_id')::uuid;
    perform private.move_stock(
      v_store_id, (v_item ->> 'category_id')::uuid, -((v_item ->> 'qty')::int), 'sale', 'orders', v_order_id
    );
  end loop;

  if v_total > 0 then
    perform private.add_order_payment(v_order_id, v_total, v_method, 'balance');
  end if;

  insert into public.order_status_history (order_id, from_status, to_status)
  values (v_order_id, null, 'delivered');

  select display_number into v_display from public.order_numbers where order_id = v_order_id;
  return jsonb_build_object('order_id', v_order_id, 'display_number', v_display);
end;
$$;

revoke execute on function public.create_frame_sale(jsonb) from public, anon;
grant execute on function public.create_frame_sale(jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 3. Views and search: a frame sale has no client.
-- ---------------------------------------------------------------------------
create or replace view public.order_overview
with (security_invoker = true)
as
select
  o.id,
  o.store_id,
  s.name as store_name,
  s.prefix as store_prefix,
  public.format_order_number(
    s.prefix, o.booklet, o.slip_number,
    coalesce((select (a.value ->> 'digits')::int from public.app_settings a where a.key = 'slip_number_padding'), 5)
  ) as display_number,
  o.slip_number,
  o.booklet,
  o.status,
  o.client_id,
  c.full_name as client_name,
  c.phone_e164 as client_phone,
  c.has_whatsapp as client_has_whatsapp,
  c.is_loyal as client_is_loyal,
  o.subtotal,
  o.discount_amount,
  o.total,
  p.paid::numeric(12,2) as paid,
  (o.total - p.paid)::numeric(12,2) as balance,
  o.client_own_frame,
  (
    select pc.name
      from public.order_items i
      join public.product_categories pc on pc.id = i.category_id
      join public.product_types t on t.id = pc.product_type_id
     where i.order_id = o.id and t.is_frame
     limit 1
  ) as frame_name,
  o.re_sph, o.re_cyl, o.re_axis, o.re_add, o.le_sph, o.le_cyl, o.le_axis, o.le_add,
  o.created_at,
  o.delivered_at,
  o.cancelled_at,
  coalesce(
    (select max(h.changed_at) from public.order_status_history h where h.order_id = o.id and h.to_status = o.status),
    o.created_at
  ) as status_since,
  o.kind
from public.orders o
left join public.clients c on c.id = o.client_id
left join public.stores s on s.id = o.store_id
cross join lateral (
  select coalesce(sum(pay.amount), 0) as paid from public.payments pay where pay.order_id = o.id
) p;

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
        select o.id, n.display_number, c.full_name as client_name, o.status, o.created_at, o.kind
          from public.orders o
          join public.order_numbers n on n.order_id = o.id
          join public.stores s on s.id = o.store_id
          left join public.clients c on c.id = o.client_id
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

-- ---------------------------------------------------------------------------
-- 4. KPIs (base: 20261120160418_kpi_kept_on_cancelled.sql): frame sales never go through the
--    workshop, so they stay out of the workshop times (in_store, to_delivered).
-- ---------------------------------------------------------------------------
create or replace function public.kpi_summary(p_from date, p_to date, p_store_id uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_start timestamptz := private.day_start(p_from);
  v_end timestamptz := private.day_start(p_to + 1);
  v_result jsonb;
begin
  perform private.require_super_admin();
  perform private.check_kpi_range(p_from, p_to);

  with
  o as (
    select o.id, o.client_id, o.status, o.total, o.discount_amount, o.created_at, o.delivered_at, o.source, o.kind
      from public.orders o
     where o.created_at >= v_start and o.created_at < v_end
       and (p_store_id is null or o.store_id = p_store_id)
  ),
  live as (select * from o where status <> 'cancelled'),
  -- Paid and not refunded on the period's cancelled orders: the shop keeps it.
  kept as (
    select coalesce(sum(p.amount), 0)::numeric(12,2) as amount
      from public.payments p
     where p.order_id in (select id from o where status = 'cancelled')
  ),
  paid as (
    select p.order_id, sum(p.amount) as paid
      from public.payments p
     where p.order_id in (select id from live where status <> 'delivered')
     group by p.order_id
  ),
  served as (
    select distinct l.client_id from live l
  ),
  served_stats as (
    select s.client_id, c.is_loyal,
           (select count(*) from public.orders d where d.client_id = s.client_id and d.status = 'delivered') as delivered
      from served s
      join public.clients c on c.id = s.client_id
  ),
  in_store as (
    select l.id, l.created_at, min(h.changed_at) as at
      from live l
      join public.order_status_history h on h.order_id = l.id and h.to_status = 'in_store'
     where l.source = 'app' and l.kind = 'glasses'
     group by l.id, l.created_at
  ),
  ch as (
    select c.amount, c.status
      from public.charges c
      join public.charge_locations loc on loc.id = c.location_id
     where not c.is_deleted
       and (p_store_id is null or loc.store_id = p_store_id)
  )
  select jsonb_build_object(
    'revenue', ((select coalesce(sum(total), 0) from live) + (select amount from kept))::numeric(12,2),
    'sales', (select coalesce(sum(total), 0)::numeric(12,2) from live),
    'kept_on_cancelled', (select amount from kept),
    'orders', (select count(*) from live),
    'created', (select count(*) from o),
    'cancelled', (select count(*) from o where status = 'cancelled'),
    'cancellation_rate', (select round(count(*) filter (where status = 'cancelled')::numeric / nullif(count(*), 0), 4) from o),
    'avg_basket', (select round(sum(total) / nullif(count(*), 0), 2) from live),
    'discounts', (select coalesce(sum(discount_amount), 0)::numeric(12,2) from live),
    'balance_to_collect', (
      select coalesce(sum(l.total - coalesce(p.paid, 0)), 0)::numeric(12,2)
        from live l left join paid p on p.order_id = l.id
       where l.status <> 'delivered'
    ),
    'collected', (
      select coalesce(sum(p.amount), 0)::numeric(12,2)
        from public.payments p
        join public.orders po on po.id = p.order_id
       where p.received_at >= v_start and p.received_at < v_end
         and (p_store_id is null or po.store_id = p_store_id)
    ),
    'charges', (
      select coalesce(sum(c.amount), 0)::numeric(12,2)
        from public.charges c
        join public.charge_locations loc on loc.id = c.location_id
       where c.status = 'approved' and not c.is_deleted
         and c.charge_date between p_from and p_to
         and (p_store_id is null or loc.store_id = p_store_id)
    ),
    'damaged_frames', (
      select coalesce(-sum(m.qty_delta), 0)
        from public.stock_movements m
        join public.product_categories pc on pc.id = m.category_id
        join public.product_types t on t.id = pc.product_type_id
       where m.kind = 'damage' and t.is_frame
         and m.created_at >= v_start and m.created_at < v_end
         and (p_store_id is null or m.store_id = p_store_id)
    ),
    'owed_to_suppliers', (
      select coalesce(sum(b.remaining), 0)::numeric(12,2)
        from public.purchase_balances b
        join public.purchases pu on pu.id = b.purchase_id
       where p_store_id is null or pu.receive_store_id = p_store_id
    ),
    'served_clients', (select count(*) from served_stats),
    'loyal_clients', (select count(*) from served_stats where is_loyal),
    'repeat_rate', (select round(count(*) filter (where delivered >= 2)::numeric / nullif(count(*), 0), 4) from served_stats),
    'workshop_days_in_store', (select round(avg(extract(epoch from at - created_at) / 86400)::numeric, 1) from in_store),
    'workshop_days_delivered', (
      select round(avg(extract(epoch from delivered_at - created_at) / 86400)::numeric, 1)
        from live where status = 'delivered' and source = 'app' and kind = 'glasses'
    ),
    'pending_charges_count', (select count(*) from ch where status = 'pending'),
    'pending_charges_amount', (select coalesce(sum(amount), 0)::numeric(12,2) from ch where status = 'pending')
  ) into v_result;

  v_result := v_result || jsonb_build_object(
    'net', ((v_result ->> 'revenue')::numeric - (v_result ->> 'charges')::numeric)::numeric(12,2)
  );
  return v_result;
end;
$$;

create or replace function public.kpi_breakdown(p_from date, p_to date, p_store_id uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_start timestamptz := private.day_start(p_from);
  v_end timestamptz := private.day_start(p_to + 1);
  v_threshold int := coalesce((select (value ->> 'orders')::int from public.app_settings where key = 'loyalty_threshold'), 5);
  v_result jsonb;
begin
  perform private.require_super_admin();
  perform private.check_kpi_range(p_from, p_to);

  with
  live as (
    select o.*
      from public.orders o
     where o.created_at >= v_start and o.created_at < v_end
       and o.status <> 'cancelled'
       and (p_store_id is null or o.store_id = p_store_id)
  ),
  store_rows as (
    select
      s.id, s.name, s.kind,
      ((select coalesce(sum(l.total), 0) from live l where l.store_id = s.id)
        + (select coalesce(sum(p.amount), 0)
             from public.payments p join public.orders c on c.id = p.order_id
            where c.store_id = s.id and c.status = 'cancelled'
              and c.created_at >= v_start and c.created_at < v_end))::numeric(12,2) as revenue,
      (select count(*) from live l where l.store_id = s.id) as orders,
      (select coalesce(sum(p.amount), 0)
         from public.payments p join public.orders po on po.id = p.order_id
        where po.store_id = s.id and p.received_at >= v_start and p.received_at < v_end)::numeric(12,2) as collected,
      (select coalesce(sum(c.amount), 0)
         from public.charges c join public.charge_locations loc on loc.id = c.location_id
        where loc.store_id = s.id and c.status = 'approved' and not c.is_deleted
          and c.charge_date between p_from and p_to)::numeric(12,2) as charges
    from public.stores s
    where (p_store_id is null and s.is_active) or s.id = p_store_id
  ),
  served as (
    select distinct l.client_id from live l
  ),
  segments as (
    select
      case
        when c.is_loyal then 'loyal'
        when (select count(*) from public.orders x where x.client_id = c.id and x.status <> 'cancelled') <= 1 then 'new'
        else 'regular'
      end as segment
    from served s join public.clients c on c.id = s.client_id
  ),
  lead as (
    select
      l.store_id,
      extract(epoch from (
        select min(h.changed_at) from public.order_status_history h where h.order_id = l.id and h.to_status = 'in_store'
      ) - l.created_at) / 86400 as to_in_store,
      extract(epoch from l.delivered_at - l.created_at) / 86400 as to_delivered
    from live l
    where l.source = 'app' and l.kind = 'glasses'
  )
  select jsonb_build_object(
    'stores', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'store_id', id, 'name', name, 'kind', kind, 'revenue', revenue, 'orders', orders,
        'collected', collected, 'charges', charges, 'net', (revenue - charges)::numeric(12,2)
      ) order by kind desc, name), '[]'::jsonb)
      from store_rows
    ),
    'general_charges', (
      select case when p_store_id is null then coalesce(sum(c.amount), 0)::numeric(12,2) end
        from public.charges c join public.charge_locations loc on loc.id = c.location_id
       where loc.store_id is null and c.status = 'approved' and not c.is_deleted
         and c.charge_date between p_from and p_to
    ),
    'frame_categories', (
      select coalesce(jsonb_agg(r order by r.revenue desc, r.name), '[]'::jsonb)
      from (
        select pc.name, sum(i.qty)::int as count, sum(i.qty * i.unit_price)::numeric(12,2) as revenue
          from live l
          join public.order_items i on i.order_id = l.id
          join public.product_categories pc on pc.id = i.category_id
          join public.product_types t on t.id = pc.product_type_id
         where t.is_frame
         group by pc.name
         order by revenue desc, pc.name
         limit 10
      ) r
    ),
    'own_frames', (select count(*) from live where client_own_frame),
    'treatments', (
      select coalesce(jsonb_agg(r order by r.count desc, r.label_fr), '[]'::jsonb)
      from (
        select it.label_fr, it.label_en, count(*)::int as count
          from live l
          join public.order_treatments ot on ot.order_id = l.id
          join public.settings_list_items it on it.id = ot.treatment_id
         group by it.label_fr, it.label_en
         order by count desc, it.label_fr
         limit 10
      ) r
    ),
    'lens_types', (
      select coalesce(jsonb_agg(r order by r.count desc, r.label_fr), '[]'::jsonb)
      from (
        select it.label_fr, it.label_en, count(*)::int as count
          from live l
          join public.settings_list_items it on it.id = l.lens_type_id
         group by it.label_fr, it.label_en
         order by count desc, it.label_fr
         limit 10
      ) r
    ),
    'segments', (
      select jsonb_build_object(
        'new', count(*) filter (where segment = 'new'),
        'regular', count(*) filter (where segment = 'regular'),
        'loyal', count(*) filter (where segment = 'loyal')
      ) from segments
    ),
    'loyalty_threshold', v_threshold,
    'heatmap', (
      select coalesce(jsonb_agg(r order by r.dow, r.hour), '[]'::jsonb)
      from (
        select extract(isodow from l.created_at at time zone 'Africa/Casablanca')::int as dow,
               extract(hour from l.created_at at time zone 'Africa/Casablanca')::int as hour,
               count(*)::int as orders
          from live l
         where l.source = 'app'
         group by 1, 2
      ) r
    ),
    'lead_times', (
      select coalesce(jsonb_agg(r order by r.name), '[]'::jsonb)
      from (
        select s.name,
               round(avg(ld.to_in_store)::numeric, 1) as to_in_store,
               round(avg(ld.to_delivered)::numeric, 1) as to_delivered,
               count(ld.to_in_store)::int as measured
          from lead ld join public.stores s on s.id = ld.store_id
         group by s.name
        having count(ld.to_in_store) > 0 or count(ld.to_delivered) > 0
      ) r
    )
  ) into v_result;
  return v_result;
end;
$$;
