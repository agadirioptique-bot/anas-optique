-- OPTICOR — one-off, after 20261201160411_qa_fixes_2026_12_01: alerts that were already stale
-- before the auto-read triggers existed are marked read the same way (SPEC §6 Triggers).
-- Data only (read_at), nothing deleted.

-- « Commande en retard » whose order has left that status (or no longer exists).
update public.notifications n
   set read_at = now()
 where n.kind = 'order_stuck'
   and n.read_at is null
   and not exists (
     select 1
       from public.orders o
      where o.id::text = n.params ->> 'order_id'
        and o.status::text = n.params ->> 'status'
   );

-- « Stock bas » with no threshold any more, or a level back above the minimum.
update public.notifications n
   set read_at = now()
 where n.kind = 'low_stock'
   and n.read_at is null
   and not exists (
     select 1
       from public.category_thresholds t
      where t.store_id::text = n.params ->> 'store_id'
        and t.category_id::text = n.params ->> 'category_id'
        and private.stock_qty(t.store_id, t.category_id) <= t.low_stock_min
   );
