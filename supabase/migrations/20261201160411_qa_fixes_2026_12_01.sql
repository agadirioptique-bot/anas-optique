-- OPTICOR — fixes from the QA pass of 2026-12-01 (SPEC §6, §8, §10, §11).
-- 1. Late-order alert: `since` is never null (the order's creation when no history row).
-- 2. Notifications clear themselves: « Commande en retard » when the order leaves that step,
--    « Stock bas » when the level goes back above the minimum or the threshold goes away.
-- 3. Discounts in the order history: order_discount_events(order) reads them from audit_log.
-- 4. Cancelling a delivered order: the caller says whether the products came back
--    (p_return_stock); before delivery they always go back to stock.
-- 5. New order: a lens type is required when the order has a frame (shop's or client's own).
-- 6. Client file: « Total dépensé » = money really paid (refunds deducted, cancelled orders
--    included), plus what the client still owes; the history store is not counted in « stores ».

-- ---------------------------------------------------------------------------
-- 1. Stuck orders: params.since = when the order entered its step (never null).
-- ---------------------------------------------------------------------------
create or replace function public.notify_stuck_orders()
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_days jsonb := coalesce(private.setting('stuck_order_days'), '{}'::jsonb);
  v_order record;
  v_count int := 0;
begin
  for v_order in
    select o.id, o.store_id, o.status, n.display_number, coalesce(h.since, o.created_at) as since
      from public.orders o
      join public.order_numbers n on n.order_id = o.id
      cross join lateral (
        select max(changed_at) as since
          from public.order_status_history
         where order_id = o.id and to_status = o.status
      ) h
     where o.status in ('confirmed', 'in_workshop', 'prepared', 'in_store')
       and v_days ? o.status::text
       and coalesce(h.since, o.created_at) < now() - make_interval(days => (v_days ->> o.status::text)::int)
  loop
    perform private.notify_users(
      private.super_admin_ids() || private.store_user_ids(v_order.store_id),
      'order_stuck',
      'order_stuck',
      jsonb_build_object(
        'order_id', v_order.id, 'display_number', v_order.display_number,
        'status', v_order.status, 'since', v_order.since
      ),
      '/orders/' || v_order.id,
      'order_stuck:' || v_order.id || ':' || v_order.status
    );
    v_count := v_count + 1;
  end loop;
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. create_order: same as before + lens type required with a frame (OPTICOR:LENS_TYPE_REQUIRED).
-- ---------------------------------------------------------------------------
create or replace function public.create_order(payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_store_id uuid := (payload ->> 'store_id')::uuid;
  v_booklet text := upper(coalesce(payload ->> 'booklet', ''));
  v_slip int := (payload ->> 'slip_number')::int;
  v_client_id uuid := (payload ->> 'client_id')::uuid;
  v_new_client jsonb := payload -> 'new_client';
  v_own_frame boolean := coalesce((payload ->> 'client_own_frame')::boolean, false);
  v_subtotal numeric(12,2) := (payload ->> 'subtotal')::numeric;
  v_items jsonb := coalesce(payload -> 'items', '[]'::jsonb);
  v_deposit numeric(12,2) := coalesce((payload -> 'deposit' ->> 'amount')::numeric, 0);
  v_deposit_method uuid := (payload -> 'deposit' ->> 'method_id')::uuid;
  v_frame_revenue numeric(12,2) := 0;
  v_has_frame boolean := v_own_frame;
  v_discount numeric(12,2) := 0;
  v_discount_source public.discount_source := 'none';
  v_client public.clients;
  v_existing record;
  v_item jsonb;
  v_category record;
  v_field record;
  v_order_id uuid;
  v_display text;
begin
  perform private.require_store_access(v_store_id);
  if v_slip is null or v_slip <= 0 or v_subtotal is null or v_subtotal < 0
     or jsonb_typeof(v_items) <> 'array' then
    raise exception 'OPTICOR:INVALID_INPUT';
  end if;

  -- Same paper slip already used in this store.
  select o.id, o.created_at, c.full_name, n.display_number
    into v_existing
    from public.orders o
    join public.clients c on c.id = o.client_id
    join public.order_numbers n on n.order_id = o.id
   where o.store_id = v_store_id and o.booklet = v_booklet and o.slip_number = v_slip;
  if found then
    perform private.notify_users(
      private.super_admin_ids(),
      'duplicate_slip_blocked',
      'duplicate_slip_blocked',
      jsonb_build_object('order_id', v_existing.id, 'display_number', v_existing.display_number, 'attempted_by', auth.uid()),
      '/orders/' || v_existing.id
    );
    return jsonb_build_object(
      'error', 'DUPLICATE_SLIP',
      'existing', jsonb_build_object(
        'order_id', v_existing.id, 'display', v_existing.display_number,
        'client', v_existing.full_name, 'date', v_existing.created_at
      )
    );
  end if;

  -- Client: existing, or created in the same transaction.
  if v_client_id is null then
    if v_new_client is null then
      raise exception 'OPTICOR:INVALID_INPUT';
    end if;
    begin
      insert into public.clients (full_name, phone_e164, has_whatsapp, first_store_id)
      values (
        btrim(v_new_client ->> 'full_name'),
        v_new_client ->> 'phone_e164',
        coalesce((v_new_client ->> 'has_whatsapp')::boolean, true),
        v_store_id
      )
      returning id into v_client_id;
    exception
      when unique_violation then raise exception 'OPTICOR:PHONE_EXISTS';
      when check_violation or not_null_violation then raise exception 'OPTICOR:INVALID_INPUT';
    end;
  end if;
  select * into v_client from public.clients where id = v_client_id for update;
  if not found then
    raise exception 'OPTICOR:NOT_FOUND';
  end if;

  -- Required fields (Settings › Custom fields). The photo is uploaded after the order exists.
  for v_field in
    select key, is_builtin from public.custom_fields
     where visibility = 'required' and key <> 'prescription_photo'
  loop
    if nullif(btrim(coalesce(
         case when v_field.is_builtin
              then payload ->> (case v_field.key when 'vision_type' then 'vision_type_id' else v_field.key end)
              else payload -> 'custom_values' ->> v_field.key
         end, '')), '') is null then
      raise exception 'OPTICOR:REQUIRED_FIELD_MISSING';
    end if;
  end loop;

  perform private.check_list_item((payload ->> 'lens_type_id')::uuid, 'lens_types');
  perform private.check_list_item((payload ->> 'vision_type_id')::uuid, 'vision_types');

  -- Items: active categories, price snapshot = current sale price.
  for v_item in select value from jsonb_array_elements(v_items) loop
    select c.sale_price, t.is_frame into v_category
      from public.product_categories c
      join public.product_types t on t.id = c.product_type_id
     where c.id = (v_item ->> 'category_id')::uuid and not c.is_archived and not t.is_archived;
    if not found or coalesce((v_item ->> 'qty')::int, 0) <= 0 then
      raise exception 'OPTICOR:INVALID_INPUT';
    end if;
    v_frame_revenue := v_frame_revenue + v_category.sale_price * (v_item ->> 'qty')::int;
    v_has_frame := v_has_frame or v_category.is_frame;
  end loop;

  -- Glasses (a frame, the shop's or the client's own) need a lens type for the workshop.
  if v_has_frame and nullif(payload ->> 'lens_type_id', '') is null then
    raise exception 'OPTICOR:LENS_TYPE_REQUIRED';
  end if;

  if v_subtotal < v_frame_revenue then
    raise exception 'OPTICOR:TOTAL_BELOW_ITEMS';
  end if;

  -- Pre-approved client discount, consumed by this order.
  if coalesce((payload ->> 'apply_client_discount')::boolean, false) then
    if v_client.pending_discount_type is null then
      raise exception 'OPTICOR:NO_PENDING_DISCOUNT';
    end if;
    v_discount := case v_client.pending_discount_type
                    when 'percent' then round(v_subtotal * v_client.pending_discount_value / 100, 2)
                    else v_client.pending_discount_value
                  end;
    v_discount_source := 'client_pending';
    if v_subtotal - v_discount < v_frame_revenue then
      raise exception 'OPTICOR:DISCOUNT_TOO_HIGH';
    end if;
    update public.clients
       set pending_discount_type = null, pending_discount_value = null,
           pending_discount_note = null, pending_discount_set_by = null
     where id = v_client_id;
  end if;

  if v_deposit < 0 or v_deposit > v_subtotal - v_discount then
    raise exception 'OPTICOR:AMOUNT_TOO_HIGH';
  end if;

  begin
    insert into public.orders (
      store_id, client_id, booklet, slip_number,
      re_sph, re_cyl, re_axis, re_add, le_sph, le_cyl, le_axis, le_add,
      ep_re, ep_le, fitting_height, vision_type_id, doctor_name, prescription_date, custom_values,
      lens_type_id, lens_details,
      subtotal, discount_amount, discount_source, frame_revenue, client_own_frame
    ) values (
      v_store_id, v_client_id, v_booklet, v_slip,
      (payload ->> 're_sph')::numeric, (payload ->> 're_cyl')::numeric, (payload ->> 're_axis')::int, (payload ->> 're_add')::numeric,
      (payload ->> 'le_sph')::numeric, (payload ->> 'le_cyl')::numeric, (payload ->> 'le_axis')::int, (payload ->> 'le_add')::numeric,
      (payload ->> 'ep_re')::numeric, (payload ->> 'ep_le')::numeric, (payload ->> 'fitting_height')::numeric,
      (payload ->> 'vision_type_id')::uuid, nullif(btrim(payload ->> 'doctor_name'), ''), (payload ->> 'prescription_date')::date,
      coalesce(payload -> 'custom_values', '{}'::jsonb),
      (payload ->> 'lens_type_id')::uuid, nullif(btrim(payload ->> 'lens_details'), ''),
      v_subtotal, v_discount, v_discount_source, v_frame_revenue, v_own_frame
    )
    returning id into v_order_id;
  exception
    when unique_violation then raise exception 'OPTICOR:DUPLICATE_SLIP';
    when check_violation then raise exception 'OPTICOR:INVALID_PRESCRIPTION';
  end;

  -- Items + stock (sorted so concurrent orders lock in the same order).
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

  insert into public.order_treatments (order_id, treatment_id)
  select distinct v_order_id, i.id
    from jsonb_array_elements_text(coalesce(payload -> 'treatment_ids', '[]'::jsonb)) as t(id)
    join public.settings_list_items i on i.id = t.id::uuid and i.list_key = 'treatments' and not i.is_archived;

  if v_deposit > 0 then
    perform private.add_order_payment(v_order_id, v_deposit, v_deposit_method, 'deposit');
  end if;

  insert into public.order_status_history (order_id, from_status, to_status)
  values (v_order_id, null, 'confirmed');

  update public.clients set first_store_id = v_store_id where id = v_client_id and first_store_id is null;

  select display_number into v_display from public.order_numbers where order_id = v_order_id;
  return jsonb_build_object('order_id', v_order_id, 'display_number', v_display);
end;
$$;

-- ---------------------------------------------------------------------------
-- 2a. « Commande en retard » is read once the order leaves that step (or is cancelled).
-- ---------------------------------------------------------------------------
create function private.orders_clear_stuck_notifications()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.notifications
     set read_at = now()
   where kind = 'order_stuck'
     and read_at is null
     and dedupe_key = 'order_stuck:' || old.id || ':' || old.status;
  return null;
end;
$$;

create trigger orders_clear_stuck_notifications
  after update of status on public.orders
  for each row
  when (old.status is distinct from new.status)
  execute function private.orders_clear_stuck_notifications();

-- ---------------------------------------------------------------------------
-- 2b. « Stock bas » is read once the level is back above the minimum, or when
-- there is no threshold any more (same rule as the alert and the Stock page).
-- ---------------------------------------------------------------------------
create function private.clear_low_stock_notifications(p_store_id uuid, p_category_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_min int;
begin
  select low_stock_min into v_min
    from public.category_thresholds
   where store_id = p_store_id and category_id = p_category_id;
  if v_min is not null and private.stock_qty(p_store_id, p_category_id) <= v_min then
    return;
  end if;
  update public.notifications
     set read_at = now()
   where kind = 'low_stock'
     and read_at is null
     and params ->> 'store_id' = p_store_id::text
     and params ->> 'category_id' = p_category_id::text;
end;
$$;

create function private.stock_movements_clear_low_stock()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.clear_low_stock_notifications(new.store_id, new.category_id);
  return null;
end;
$$;

create trigger stock_movements_clear_low_stock
  after insert on public.stock_movements
  for each row
  when (new.qty_delta > 0)
  execute function private.stock_movements_clear_low_stock();

create function private.category_thresholds_clear_low_stock()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.clear_low_stock_notifications(old.store_id, old.category_id);
  return null;
end;
$$;

create trigger category_thresholds_clear_low_stock
  after update or delete on public.category_thresholds
  for each row
  execute function private.category_thresholds_clear_low_stock();

revoke execute on function private.orders_clear_stuck_notifications() from public, anon, authenticated;
revoke execute on function private.clear_low_stock_notifications(uuid, uuid) from public, anon, authenticated;
revoke execute on function private.stock_movements_clear_low_stock() from public, anon, authenticated;
revoke execute on function private.category_thresholds_clear_low_stock() from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. Discounts of one order, for its history: who, when, how much (summed in SQL).
-- Read from audit_log (orders are audited); the caller only gets discount lines of
-- an order of her store — never the rest of the audit log. History orders have none.
-- ---------------------------------------------------------------------------
create function public.order_discount_events(p_order_id uuid)
returns table (amount numeric, discount_source public.discount_source, applied_by uuid, applied_at timestamptz)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_store_id uuid;
  v_source public.order_source;
begin
  select o.store_id, o.source into v_store_id, v_source from public.orders o where o.id = p_order_id;
  if not found then
    raise exception 'OPTICOR:NOT_FOUND';
  end if;
  if v_source = 'legacy' then
    perform private.require_role();
    return;
  end if;
  perform private.require_store_access(v_store_id);
  return query
    select (coalesce((a.new ->> 'discount_amount')::numeric, 0) - coalesce((a.old ->> 'discount_amount')::numeric, 0))::numeric(12,2),
           (a.new ->> 'discount_source')::public.discount_source,
           a.actor,
           a.at
      from public.audit_log a
     where a.table_name = 'orders'
       and a.row_id = p_order_id
       and a.action in ('insert', 'update')
       and coalesce((a.new ->> 'discount_amount')::numeric, 0) <> coalesce((a.old ->> 'discount_amount')::numeric, 0)
     order by a.at;
end;
$$;

revoke execute on function public.order_discount_events(uuid) from public, anon;
grant execute on function public.order_discount_events(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 4. Cancel (super admin): any status except cancelled, delivered included.
-- Products go back to stock — for a delivered order only when p_return_stock
-- (the client brought them back). Optional refund ≤ paid as a negative payment.
-- ---------------------------------------------------------------------------
-- The old 5-argument version is parked in `private` (not exposed, no grant) rather than
-- dropped: the DEV migration tool refuses DROP statements.
alter function public.cancel_order(uuid, uuid, text, numeric, uuid) set schema private;
alter function private.cancel_order(uuid, uuid, text, numeric, uuid) rename to cancel_order_before_20261201;
revoke execute on function private.cancel_order_before_20261201(uuid, uuid, text, numeric, uuid) from public, anon, authenticated;

create function public.cancel_order(
  p_order_id uuid,
  p_reason_id uuid,
  p_note text default null,
  p_refund_amount numeric default 0,
  p_refund_method_id uuid default null,
  p_return_stock boolean default true
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders;
  v_item record;
  v_refund numeric(12,2) := coalesce(p_refund_amount, 0);
begin
  perform private.require_super_admin();
  v_order := private.lock_order(p_order_id);
  if v_order.status = 'cancelled' then
    raise exception 'OPTICOR:INVALID_STATUS_CHANGE';
  end if;
  if p_reason_id is null then
    raise exception 'OPTICOR:INVALID_INPUT';
  end if;
  perform private.check_list_item(p_reason_id, 'cancel_reasons');

  if v_refund < 0 then
    raise exception 'OPTICOR:INVALID_INPUT';
  end if;
  if v_refund > 0 then
    if v_refund > coalesce((select sum(amount) from public.payments where order_id = p_order_id), 0) then
      raise exception 'OPTICOR:AMOUNT_TOO_HIGH';
    end if;
    perform private.add_order_payment(p_order_id, -v_refund, p_refund_method_id, 'refund');
  end if;

  -- Before delivery the products are still in the shop; once delivered, only if they came back.
  if v_order.status <> 'delivered' or coalesce(p_return_stock, true) then
    for v_item in select category_id, qty from public.order_items where order_id = p_order_id loop
      perform private.move_stock(v_order.store_id, v_item.category_id, v_item.qty, 'sale_cancel', 'orders', p_order_id);
    end loop;
  end if;

  update public.orders
     set status = 'cancelled', cancelled_at = now(), cancelled_by = auth.uid(),
         cancel_reason_id = p_reason_id, cancel_note = nullif(btrim(p_note), '')
   where id = p_order_id;
  insert into public.order_status_history (order_id, from_status, to_status)
  values (p_order_id, v_order.status, 'cancelled');
end;
$$;

revoke execute on function public.cancel_order(uuid, uuid, text, numeric, uuid, boolean) from public, anon;
grant execute on function public.cancel_order(uuid, uuid, text, numeric, uuid, boolean) to authenticated;

-- ---------------------------------------------------------------------------
-- 6. Client file stats. Secretaries still get counts only (`spent` / `owed` null).
-- spent = payments − refunds of every order (money kept on a cancelled order included);
-- owed = what is still due on open orders; stores = shops of app orders (not the history).
-- ---------------------------------------------------------------------------
create or replace function public.client_order_stats(p_client_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_role text := private.require_role();
  v_spent numeric(12,2);
  v_owed numeric(12,2);
begin
  if v_role = 'super_admin' then
    select coalesce(sum(p.amount), 0) into v_spent
      from public.payments p
      join public.orders o on o.id = p.order_id
     where o.client_id = p_client_id;
    select coalesce(sum(o.total - coalesce(paid.amount, 0)), 0) into v_owed
      from public.orders o
      left join lateral (select sum(p.amount) as amount from public.payments p where p.order_id = o.id) paid on true
     where o.client_id = p_client_id and o.status <> 'cancelled';
  end if;
  return (
    select jsonb_build_object(
      'orders', count(*) filter (where status <> 'cancelled'),
      'delivered', count(*) filter (where status = 'delivered'),
      'stores', count(distinct store_id) filter (where status <> 'cancelled' and source = 'app'),
      'first_order_at', min(created_at) filter (where status <> 'cancelled'),
      'last_order_at', max(created_at) filter (where status <> 'cancelled'),
      'spent', v_spent,
      'owed', v_owed
    )
    from public.orders
    where client_id = p_client_id
  );
end;
$$;
