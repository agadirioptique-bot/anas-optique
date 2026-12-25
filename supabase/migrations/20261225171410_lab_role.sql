-- OPTICOR — « Laboratoire » accounts (SPEC §3, §6, §7, §10; decided 2026-12-25).
--
-- * New role `lab`: the person in charge of the lab. Sees the orders sent to the lab, without client
--   nor money, and sends a finished pair back to its store. Nothing else: denied by default.
-- * lab_orders() is its only way to read orders (RLS filters rows, not columns, so the lab has no
--   select on orders at all); lab_send_order() its only write.
-- * A secretary can no longer mark an order « Préparée »: the lab or a super admin does.
-- * Notifications: lab_order_received, order_ready, lab_order_cancelled.
--
-- The new enum value can't be used as a literal in the transaction that adds it, so every check
-- below compares role::text.

alter type public.app_role add value if not exists 'lab';

-- ---------------------------------------------------------------------------
-- 1. Profiles: one lab, so a lab account has no store (auth_store_id() stays null and no
--    "own store" policy ever matches).
-- ---------------------------------------------------------------------------
create or replace function public.profiles_check_store()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.role::text in ('super_admin', 'lab') then
    new.store_id := null;
  elsif not exists (
    select 1 from public.stores s
     where s.id = new.store_id and s.kind = 'store' and s.is_active
  ) then
    raise exception 'OPTICOR:SECRETARY_STORE_INVALID';
  end if;
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- 2. Denied by default: "any active user" now means super admin or secretary.
-- ---------------------------------------------------------------------------
create function public.is_store_staff()
returns boolean
language sql
stable
set search_path = ''
as $$
  select coalesce(public.auth_role() in ('super_admin', 'secretary'), false);
$$;
revoke execute on function public.is_store_staff() from public, anon;
grant execute on function public.is_store_staff() to authenticated;

-- Used by require_store_access and by every RPC open to both shop roles.
create or replace function private.require_role()
returns text
language plpgsql
stable
set search_path = ''
as $$
declare
  v_role text := public.auth_role();
begin
  if v_role is null or v_role not in ('super_admin', 'secretary') then
    raise exception 'OPTICOR:FORBIDDEN';
  end if;
  return v_role;
end;
$$;

create function private.require_lab()
returns void
language plpgsql
stable
set search_path = ''
as $$
begin
  if coalesce(public.auth_role() in ('super_admin', 'lab'), false) is false then
    raise exception 'OPTICOR:FORBIDDEN';
  end if;
end;
$$;

alter policy clients_select on public.clients using ((select public.is_store_staff()));
alter policy clients_insert on public.clients with check ((select public.is_store_staff()));
alter policy clients_update on public.clients
  using ((select public.is_store_staff())) with check ((select public.is_store_staff()));

-- Sale prices.
alter policy product_types_select on public.product_types using ((select public.is_store_staff()));
alter policy product_categories_select on public.product_categories using ((select public.is_store_staff()));

-- Imported history and its deactivated store: shop roles only.
alter policy orders_select on public.orders
  using (
    (select public.is_super_admin())
    or store_id = (select public.auth_store_id())
    or (source = 'legacy' and (select public.is_store_staff()))
  );
alter policy stores_select on public.stores
  using (
    (select public.is_super_admin())
    or (is_active and (select public.auth_role()) is not null)
    or (
      (select public.is_store_staff())
      and exists (select 1 from public.orders o where o.store_id = stores.id and o.source = 'legacy')
    )
  );

-- ---------------------------------------------------------------------------
-- 3. The lab's orders: to do (in_workshop) and sent back in the last 30 days.
--    No client, no phone, no amount.
-- ---------------------------------------------------------------------------
create function public.lab_orders()
returns table (
  id uuid,
  display_number text,
  store_name text,
  status public.order_status,
  created_at timestamptz,
  status_since timestamptz,
  sent_at timestamptz,
  re_sph numeric, re_cyl numeric, re_axis int, re_add numeric,
  le_sph numeric, le_cyl numeric, le_axis int, le_add numeric,
  ep_re numeric, ep_le numeric, fitting_height numeric,
  lens_type jsonb,
  treatments jsonb,
  lens_details text,
  client_own_frame boolean,
  frame_name text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
begin
  perform private.require_lab();
  return query
    with sent as (
      select h.order_id, max(h.changed_at) as at
        from public.order_status_history h
       where h.to_status = 'prepared' and h.changed_at >= now() - interval '30 days'
       group by h.order_id
    )
    select o.id,
           n.display_number::text,
           s.name,
           o.status,
           o.created_at,
           coalesce(
             (select max(h.changed_at) from public.order_status_history h where h.order_id = o.id and h.to_status = o.status),
             o.created_at
           ),
           case when o.status = 'in_workshop' then null else sent.at end,
           o.re_sph::numeric, o.re_cyl::numeric, o.re_axis::int, o.re_add::numeric,
           o.le_sph::numeric, o.le_cyl::numeric, o.le_axis::int, o.le_add::numeric,
           o.ep_re::numeric, o.ep_le::numeric, o.fitting_height::numeric,
           (select jsonb_build_object('label_fr', l.label_fr, 'label_en', l.label_en)
              from public.settings_list_items l where l.id = o.lens_type_id),
           coalesce((
             select jsonb_agg(jsonb_build_object('label_fr', l.label_fr, 'label_en', l.label_en) order by l.sort)
               from public.order_treatments ot
               join public.settings_list_items l on l.id = ot.treatment_id
              where ot.order_id = o.id
           ), '[]'::jsonb),
           o.lens_details,
           o.client_own_frame,
           (select pc.name
              from public.order_items i
              join public.product_categories pc on pc.id = i.category_id
              join public.product_types t on t.id = pc.product_type_id
             where i.order_id = o.id and t.is_frame
             limit 1)
      from public.orders o
      join public.order_numbers n on n.order_id = o.id
      join public.stores s on s.id = o.store_id
      left join sent on sent.order_id = o.id
     where o.source = 'app'
       and (o.status = 'in_workshop' or (o.status in ('prepared', 'in_store', 'delivered') and sent.at is not null))
     order by o.created_at
     limit 1000;
end;
$$;

-- « Prête — envoyer à la succursale »: in_workshop → prepared. The store then confirms the arrival.
create function public.lab_send_order(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders;
begin
  perform private.require_lab();
  v_order := private.lock_order(p_order_id);
  if v_order.status <> 'in_workshop' then
    raise exception 'OPTICOR:INVALID_STATUS_CHANGE';
  end if;
  perform private.set_order_status(v_order, 'prepared');
end;
$$;

revoke execute on function public.lab_orders() from public, anon;
revoke execute on function public.lab_send_order(uuid) from public, anon;
grant execute on function public.lab_orders() to authenticated;
grant execute on function public.lab_send_order(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 4. Status moves: only the lab (lab_send_order) or a super admin marks a pair ready.
-- ---------------------------------------------------------------------------
create or replace function public.change_order_status(p_order_id uuid, p_to_status public.order_status)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_steps public.order_status[] := array['confirmed', 'in_workshop', 'prepared', 'in_store', 'delivered']::public.order_status[];
  v_order public.orders := private.lock_order(p_order_id);
  v_role text := private.require_store_access(v_order.store_id);
  v_from int := array_position(v_steps, v_order.status);
  v_to int := array_position(v_steps, p_to_status);
begin
  if v_from is null or v_to is null then
    raise exception 'OPTICOR:INVALID_STATUS_CHANGE';
  end if;

  if v_to = v_from + 1 then
    if p_to_status = 'prepared' and v_role <> 'super_admin' then
      raise exception 'OPTICOR:FORBIDDEN';
    end if;
    if p_to_status = 'delivered' and private.order_balance(p_order_id) > 0 then
      raise exception 'OPTICOR:BALANCE_DUE';
    end if;
  elsif v_to = v_from - 1 then
    if v_role <> 'super_admin' then
      raise exception 'OPTICOR:FORBIDDEN';
    end if;
    if v_order.status = 'delivered' then
      raise exception 'OPTICOR:INVALID_STATUS_CHANGE';
    end if;
  else
    raise exception 'OPTICOR:INVALID_STATUS_CHANGE';
  end if;

  perform private.set_order_status(v_order, p_to_status);
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. Notifications. Never to the person who made the change.
-- ---------------------------------------------------------------------------
create function private.lab_user_ids()
returns uuid[]
language sql
stable
set search_path = ''
as $$
  select coalesce(array_agg(id), '{}') from public.profiles where role::text = 'lab' and is_active;
$$;

create function private.orders_notify_lab()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_params jsonb;
begin
  if old.status <> 'in_workshop' and new.status <> 'in_workshop' then
    return null;
  end if;

  select jsonb_build_object(
           'order_id', new.id,
           'display_number', n.display_number,
           'store_name', s.name,
           'by', (select p.full_name from public.profiles p where p.id = auth.uid())
         )
    into v_params
    from public.order_numbers n
    join public.stores s on s.id = new.store_id
   where n.order_id = new.id;

  if new.status = 'in_workshop' then
    perform private.notify_users(
      array_remove(private.lab_user_ids(), auth.uid()),
      'lab_order_received', 'lab_order_received', v_params, '/workshop');
    return null;
  end if;

  -- Left the lab: its "to do" alert is done.
  update public.notifications
     set read_at = now()
   where user_id = any (private.lab_user_ids())
     and read_at is null
     and kind = 'lab_order_received'
     and params ->> 'order_id' = new.id::text;

  if new.status = 'prepared' then
    perform private.notify_users(
      array_remove(private.super_admin_ids() || private.store_user_ids(new.store_id), auth.uid()),
      'order_ready', 'order_ready', v_params, '/orders/' || new.id);
  elsif new.status = 'cancelled' then
    perform private.notify_users(
      array_remove(private.lab_user_ids(), auth.uid()),
      'lab_order_cancelled', 'lab_order_cancelled', v_params, '/workshop');
  end if;
  return null;
end;
$$;

create trigger orders_notify_lab
  after update of status on public.orders
  for each row
  when (old.status is distinct from new.status)
  execute function private.orders_notify_lab();

revoke execute on function private.require_lab() from public, anon, authenticated;
revoke execute on function private.lab_user_ids() from public, anon, authenticated;
revoke execute on function private.orders_notify_lab() from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6. Permission matrix (Settings › Roles, read only)
-- ---------------------------------------------------------------------------
insert into public.role_permissions (role, permission)
values
  ('lab', 'page.workshop'),
  ('lab', 'page.notifications'),
  ('lab', 'order.send_to_store'),
  ('super_admin', 'order.send_to_store')
on conflict (role, permission) do nothing;
