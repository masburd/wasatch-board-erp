-- =====================================================================
-- 20 · Each custom board belongs to its own order
-- Run after 19_portal_one_cart.sql. Safe to re-run.
--
-- Every custom board shares one SKU (WBC-3000, as SPEC.md asks). Until
-- now that meant, once a board was in stock, any custom order at that
-- store could take it, and a build that was scrapped left its order
-- waiting forever. This file ties each board to its own order:
--
--   1. open_order_lines: a custom board line is "ready" only when ITS OWN
--      production order finished with a good board. A scrapped build
--      shows as "remake".
--   2. remake_custom_build: staff click Remake; a new planned production
--      order is made with the same parts, for the same order line.
--   3. fulfill_sales_order: a custom line only ships once its own build
--      is done, and its cost of goods sold is THAT build's cost (the
--      parts it used), not the average of all custom boards. Every other
--      item still uses weighted average cost.
--   4. wbc_post_movement: when a board leaves stock at its own cost, the
--      average of the custom boards still in stock is worked out again,
--      so stock value stays equal to the ledger.
--   5. cancel_sales_order: cancelling an order also cancels its custom
--      builds that have not started.
--   6. portal_my_orders: the customer sees the latest build, including
--      "being rebuilt".
-- =====================================================================

-- ---------------------------------------------------------------------
-- 4. wbc_post_movement (same as sql/04, plus one new case).
-- p_reaverage on a stock OUT (p_qty < 0) takes the units out at
-- p_unit_cost and re-averages what is left:
--   (qty on hand x avg - qty out x cost out) / qty left
-- Only custom boards use this; everything else is unchanged.
-- ---------------------------------------------------------------------
create or replace function public.wbc_post_movement(
  p_item_id      bigint,
  p_location_id  bigint,
  p_qty          numeric,
  p_unit_cost    numeric,
  p_type         text,
  p_reason_code  text default null,
  p_source_type  text default null,
  p_source_id    bigint default null,
  p_note         text default null,
  p_occurred_at  timestamptz default now(),
  p_reaverage    boolean default false
)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_avg    numeric;
  v_total  numeric;
  v_cost   numeric;
  v_id     bigint;
begin
  if p_qty is null or p_qty = 0 then
    raise exception 'Quantity cannot be zero';
  end if;

  -- Lock the item so two receipts at the same moment cannot both re-average.
  select avg_cost into v_avg from items where id = p_item_id for update;
  if not found then
    raise exception 'Item % not found', p_item_id;
  end if;

  v_cost := coalesce(p_unit_cost, v_avg);

  if p_reaverage then
    select coalesce(sum(qty_on_hand), 0) into v_total
    from inventory_levels where item_id = p_item_id;   -- company-wide, all locations

    if p_qty > 0 then
      -- Stock in: blend the new cost into the average.
      if v_total <= 0 then
        v_avg := v_cost;
      else
        v_avg := (v_total * v_avg + p_qty * v_cost) / (v_total + p_qty);
      end if;
      update items set avg_cost = round(v_avg, 4) where id = p_item_id;
    elsif v_total + p_qty > 0 then
      -- Stock out at its own cost: re-average what is left.
      v_avg := greatest(0, (v_total * v_avg + p_qty * v_cost) / (v_total + p_qty));
      update items set avg_cost = round(v_avg, 4) where id = p_item_id;
    end if;
  end if;

  insert into inventory_movements
    (occurred_at, item_id, location_id, qty_change, unit_cost, movement_type,
     reason_code, source_type, source_id, note, created_by)
  values
    (coalesce(p_occurred_at, now()), p_item_id, p_location_id, p_qty, v_cost, p_type,
     p_reason_code, p_source_type, p_source_id, p_note, auth.uid())
  returning id into v_id;

  return v_id;
end;
$$;

revoke execute on function public.wbc_post_movement(bigint, bigint, numeric, numeric, text, text, text, bigint, text, timestamptz, boolean)
  from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- custom_line_builds: one row per custom board order line, summing up
-- the production orders made for it (the first build plus any remakes).
--   build_state  ready    = a build finished with a good board
--                building = a build is planned or in progress
--                remake   = every build so far was scrapped (or cancelled)
--   board_cost   = cost of the parts in the good build (its own cost)
-- ---------------------------------------------------------------------
create or replace view public.custom_line_builds
with (security_invoker = true) as
select
  l.id as line_id,
  l.order_id,
  count(p.id)                                                          as attempts,
  max(p.id)                                                            as latest_build_id,
  case
    when bool_or(p.status = 'completed' and p.qty_good > 0)  then 'ready'
    when bool_or(p.status in ('planned', 'in_progress'))     then 'building'
    else 'remake'
  end                                                                  as build_state,
  bool_or(p.status = 'completed' and p.qty_good = 0)                   as had_scrap,
  (select round(sum(c.qty_issued * c.unit_cost) / g.qty_started, 4)
   from production_orders g
   join production_order_components c on c.production_order_id = g.id
   where g.sales_order_line_id = l.id and g.status = 'completed' and g.qty_good > 0
   group by g.id order by g.id desc limit 1)                           as board_cost
from sales_order_lines l
join items i on i.id = l.item_id and i.item_type = 'custom'
left join production_orders p on p.sales_order_line_id = l.id
group by l.id, l.order_id;

-- ---------------------------------------------------------------------
-- 1. open_order_lines (same as sql/08, plus custom boards and two new
--    columns at the end: build_state and latest_build_id).
--   ready    = enough in stock at the order's location          -> today
--              (custom board: its own build is done and the board is there)
--   transfer = enough in the company, but at another location    -> tomorrow
--   on_order = a part with an open PO                             -> that PO's expected date
--   reorder  = a part with no open PO                             -> today + supplier lead time
--   build    = a board that must be assembled                     -> tomorrow, plus the longest
--              lead time among components the warehouse is short of
--   remake   = a custom board whose build was scrapped           -> tomorrow, once remade
-- A line that is not "ready" is a BACKORDER.
-- ---------------------------------------------------------------------
create or replace view public.open_order_lines
with (security_invoker = true) as
select
  l.id as line_id,
  l.order_id,
  o.customer_id,
  c.name as customer_name,
  o.location_id,
  o.requested_date,
  l.item_id,
  l.qty - l.qty_fulfilled       as qty_open,
  coalesce(here.qty_on_hand, 0) as on_hand_here,
  coalesce(everywhere.qty, 0)   as on_hand_all,
  case
    when i.item_type = 'custom' then
      case
        when cb.build_state = 'ready' and coalesce(here.qty_on_hand, 0) >= l.qty - l.qty_fulfilled then 'ready'
        when cb.build_state = 'ready'    then 'transfer'
        when cb.build_state = 'building' then 'build'
        else 'remake'
      end
    when coalesce(here.qty_on_hand, 0) >= l.qty - l.qty_fulfilled then 'ready'
    when coalesce(everywhere.qty, 0)   >= l.qty - l.qty_fulfilled then 'transfer'
    when i.item_type = 'part' and po.next_po_date is not null     then 'on_order'
    when i.item_type = 'part'                                     then 'reorder'
    else 'build'
  end as availability,
  case
    when i.item_type = 'custom' then
      case
        when cb.build_state = 'ready' and coalesce(here.qty_on_hand, 0) >= l.qty - l.qty_fulfilled
          then public.wbc_today()
        else public.wbc_today() + 1
      end
    when coalesce(here.qty_on_hand, 0) >= l.qty - l.qty_fulfilled then public.wbc_today()
    when coalesce(everywhere.qty, 0)   >= l.qty - l.qty_fulfilled then public.wbc_today() + 1
    when i.item_type = 'part' and po.next_po_date is not null
      then greatest(po.next_po_date, public.wbc_today())
    when i.item_type = 'part'
      then public.wbc_today() + coalesce(i.lead_time_days, 0)
    else public.wbc_today() + 1 + coalesce(comp.longest_lead, 0)
  end as est_available_date,
  cb.build_state,
  cb.latest_build_id
from public.sales_order_lines l
join public.sales_orders o on o.id = l.order_id
join public.customers c on c.id = o.customer_id
join public.items i on i.id = l.item_id
left join public.custom_line_builds cb on cb.line_id = l.id
left join public.inventory_levels here
  on here.item_id = l.item_id and here.location_id = o.location_id
left join lateral (
  select sum(x.qty_on_hand) as qty
  from public.inventory_levels x
  where x.item_id = l.item_id
) everywhere on true
left join lateral (
  select min(p.expected_date) as next_po_date
  from public.po_line_status s
  join public.purchase_orders p on p.id = s.po_id
  where s.item_id = l.item_id and s.qty_open > 0
) po on true
left join lateral (
  select max(ci.lead_time_days) as longest_lead
  from public.bom_lines b
  join public.items ci on ci.id = b.component_item_id
  left join public.inventory_levels w
    on w.item_id = ci.id
   and w.location_id = (select id from public.locations where type = 'warehouse' order by id limit 1)
  where b.parent_item_id = l.item_id
    and coalesce(w.qty_on_hand, 0) < b.qty * (l.qty - l.qty_fulfilled)
) comp on true
where o.status = 'placed' and l.qty > l.qty_fulfilled;

-- ---------------------------------------------------------------------
-- 2. remake_custom_build: a custom board's build was scrapped, so make
-- a new planned production order with the same parts for the same order
-- line. Staff then issue and complete it as usual.
-- Returns the new production order id.
-- ---------------------------------------------------------------------
create or replace function public.remake_custom_build(p_line_id bigint)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_line      record;
  v_old       production_orders%rowtype;
  v_store     text;
  v_new_id    bigint;
begin
  if not is_staff() then
    raise exception 'Only staff can remake a custom board';
  end if;

  select l.id, l.order_id, l.qty, l.qty_fulfilled, o.status, o.location_id
  into v_line
  from sales_order_lines l
  join sales_orders o on o.id = l.order_id
  join items i on i.id = l.item_id and i.item_type = 'custom'
  where l.id = p_line_id
  for update of o;
  if not found then
    raise exception 'Custom board order line not found';
  end if;
  if v_line.status <> 'placed' or v_line.qty_fulfilled >= v_line.qty then
    raise exception 'This custom board is no longer waiting, so it cannot be remade';
  end if;
  if exists (select 1 from production_orders
             where sales_order_line_id = p_line_id
               and (status in ('planned', 'in_progress') or (status = 'completed' and qty_good > 0))) then
    raise exception 'This custom board already has a build that is planned, in progress or finished';
  end if;

  -- Copy the parts from the most recent build for this line.
  select * into v_old from production_orders
  where sales_order_line_id = p_line_id order by id desc limit 1;
  if not found then
    raise exception 'There is no earlier build to copy the parts from';
  end if;
  select code into v_store from locations where id = v_line.location_id;

  insert into production_orders
    (item_id, location_id, status, qty_started, sales_order_line_id, destination_location_id, note, created_by)
  values
    (v_old.item_id, v_old.location_id, 'planned', 1, p_line_id, v_line.location_id,
     'Remake for SO-' || lpad(v_line.order_id::text, 5, '0') || ' (MO-' || lpad(v_old.id::text, 5, '0')
       || ' was scrapped), pickup at ' || v_store,
     auth.uid())
  returning id into v_new_id;

  -- Same parts, one board's worth each (the issue step prices them).
  insert into production_order_components (production_order_id, item_id, qty_issued)
  select v_new_id, c.item_id, c.qty_issued / v_old.qty_started
  from production_order_components c
  where c.production_order_id = v_old.id;

  return v_new_id;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. fulfill_sales_order (same as sql/08, except custom boards):
-- a custom board line ships only when its own build finished with a
-- good board, and its cost is that build's cost.
-- ---------------------------------------------------------------------
create or replace function public.fulfill_sales_order(p_order_id bigint)
returns numeric
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status    text;
  v_location  bigint;
  v_line      record;
  v_avail     numeric;
  v_ship      numeric;
  v_cost      numeric;
  v_custom    boolean;
  v_total     numeric := 0;
begin
  if not is_staff() then
    raise exception 'Only staff can fulfil sales orders';
  end if;

  select status, location_id into v_status, v_location
  from sales_orders where id = p_order_id for update;
  if not found then
    raise exception 'Sales order not found';
  end if;
  if v_status <> 'placed' then
    raise exception 'Only an order with status Order Placed can be fulfilled';
  end if;

  for v_line in
    select l.id, l.item_id, l.qty, l.qty_fulfilled, (i.item_type = 'custom') as is_custom
    from sales_order_lines l
    join items i on i.id = l.item_id
    where l.order_id = p_order_id and l.qty > l.qty_fulfilled
    order by l.id
  loop
    v_avail := null;
    select qty_on_hand into v_avail
    from inventory_levels
    where item_id = v_line.item_id and location_id = v_location
    for update;

    v_ship := least(v_line.qty - v_line.qty_fulfilled, floor(coalesce(v_avail, 0)));
    v_custom := v_line.is_custom;

    if v_custom then
      -- Only this order's own finished board, at its own cost.
      select board_cost into v_cost from custom_line_builds where line_id = v_line.id and build_state = 'ready';
      if v_cost is null then
        v_ship := 0;
      end if;
    else
      select avg_cost into v_cost from items where id = v_line.item_id;
    end if;

    if v_ship > 0 then
      -- If a line is shipped in two parts at two costs, keep the blended cost.
      update sales_order_lines
      set unit_cost = round((qty_fulfilled * coalesce(unit_cost, 0) + v_ship * v_cost)
                            / (qty_fulfilled + v_ship), 4),
          qty_fulfilled = qty_fulfilled + v_ship
      where id = v_line.id;

      perform wbc_post_movement(
        v_line.item_id, v_location, -v_ship, v_cost,
        'sale', null, 'sales_order', p_order_id,
        'SO-' || lpad(p_order_id::text, 5, '0'), now(), v_custom);

      v_total := v_total + v_ship;
    end if;
  end loop;

  if v_total = 0 then
    raise exception 'Nothing on this order is ready at this location yet';
  end if;

  if not exists (select 1 from sales_order_lines
                 where order_id = p_order_id and qty > qty_fulfilled) then
    update sales_orders set status = 'fulfilled', fulfilled_at = now() where id = p_order_id;
  end if;

  return v_total;
end;
$$;

-- ---------------------------------------------------------------------
-- 5. cancel_sales_order (same as sql/08, plus custom builds):
-- custom builds that have not started are cancelled with the order.
-- A build already in progress is left for the workshop to finish.
-- ---------------------------------------------------------------------
create or replace function public.cancel_sales_order(p_order_id bigint)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
begin
  if not is_staff() then
    raise exception 'Only staff can cancel sales orders';
  end if;
  select status into v_status from sales_orders where id = p_order_id for update;
  if not found then
    raise exception 'Sales order not found';
  end if;
  if v_status <> 'placed' then
    raise exception 'Only an order with status Order Placed can be cancelled';
  end if;

  -- Planned custom builds for the lines being dropped are cancelled.
  update production_orders p
  set status = 'cancelled'
  from sales_order_lines l
  where l.id = p.sales_order_line_id and l.order_id = p_order_id
    and l.qty_fulfilled = 0 and p.status = 'planned';

  if exists (select 1 from sales_order_lines where order_id = p_order_id and qty_fulfilled > 0) then
    -- The unshipped lines are deleted, so unhook any build from them first.
    update production_orders p
    set sales_order_line_id = null
    from sales_order_lines l
    where l.id = p.sales_order_line_id and l.order_id = p_order_id and l.qty_fulfilled = 0;

    delete from sales_order_lines where order_id = p_order_id and qty_fulfilled = 0;
    update sales_order_lines set qty = qty_fulfilled where order_id = p_order_id;
    update sales_orders
    set status = 'fulfilled', fulfilled_at = now(),
        note = concat_ws(' · ', note, 'Unshipped items cancelled')
    where id = p_order_id;
    return 'fulfilled';
  end if;

  update sales_orders set status = 'cancelled' where id = p_order_id;
  return 'cancelled';
end;
$$;

-- ---------------------------------------------------------------------
-- 6. portal_my_orders (same as sql/14, except the custom board shows its
-- LATEST build): build_status is planned / in_progress / completed /
-- cancelled, or 'scrapped' (waiting for a remake) or 'rebuilding'
-- (a remake is planned or in progress).
-- ---------------------------------------------------------------------
create or replace function public.portal_my_orders()
returns table (
  order_id        bigint,
  order_date      timestamptz,
  status          text,
  location_code   text,
  location_name   text,
  requested_date  date,
  net             numeric,
  tax             numeric,
  total           numeric,
  order_lines     jsonb
)
language sql
stable
security definer
set search_path = public
as $$
  select
    o.order_id, o.order_date, o.status, l.code, l.name, o.requested_date, o.net, o.tax, o.total,
    (select jsonb_agg(jsonb_build_object(
        'sku', i.sku, 'name', i.name, 'qty', t.qty, 'qty_fulfilled', t.qty_fulfilled,
        'unit_price', t.unit_price, 'line_net', t.line_net,
        'availability', ol.availability, 'est_available_date', ol.est_available_date,
        'build_status', (select case
                                  when po.status = 'completed' and po.qty_good = 0 then 'scrapped'
                                  when po.status in ('planned', 'in_progress') and cb.attempts > 1 then 'rebuilding'
                                  else po.status
                                end
                         from production_orders po
                         where po.id = cb.latest_build_id),
        'build_parts',  (select string_agg(ci.name, ', ' order by ci.sku)
                         from production_order_components pc
                         join items ci on ci.id = pc.item_id
                         where pc.production_order_id = cb.latest_build_id)
      ) order by t.line_id)
     from sales_line_totals t
     join items i on i.id = t.item_id
     left join open_order_lines ol on ol.line_id = t.line_id
     left join custom_line_builds cb on cb.line_id = t.line_id
     where t.order_id = o.order_id)
  from sales_order_totals o
  join locations l on l.id = o.location_id
  where o.customer_id = (select c.id from customers c where c.auth_user_id = auth.uid())
  order by o.order_id desc
  limit 50;
$$;

revoke execute on function public.remake_custom_build(bigint) from public, anon;
grant  execute on function public.remake_custom_build(bigint) to authenticated;
grant select on public.custom_line_builds to authenticated;

-- Result shown after running: every custom board order line and the state
-- of its build (ready / building / remake).
select 'SO-' || lpad(order_id::text, 5, '0') as sales_order, attempts, build_state, had_scrap, board_cost
from custom_line_builds
order by order_id;
