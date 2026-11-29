-- =====================================================================
-- 19 · One cart for the customer shop
-- Run after 14_portal.sql. Safe to re-run.
--
-- Before: shop items went through the cart, but a custom board was
-- ordered on its own (its own order, its own total).
-- Now: a custom board is added to the same cart, and the whole cart is
-- placed as ONE sales order by portal_checkout:
--   * shop items become normal order lines (as before), and
--   * each custom board becomes one "Custom Board" (WBC-3000) line with
--     its own planned production order and parts list (as before).
-- It is one database function, so either everything is saved or nothing.
--
-- The older functions portal_place_order and portal_place_custom_order
-- are left in place untouched; the shop page no longer calls them.
-- =====================================================================

-- ---------------------------------------------------------------------
-- wbc_add_custom_build: adds one custom board to an existing order.
-- Internal helper (the browser cannot call it). It does what
-- portal_place_custom_order always did, minus creating the order:
--   1. Checks every choice against the build_options rules.
--   2. Adds the box, hardware and riser pads from build_auto_adds.
--   3. Price = the parts' prices added up + the assembly fee setting.
--   4. Adds one WBC-3000 "Custom Board" line at that price.
--   5. Creates a planned production order at the warehouse with this
--      build's own parts, to be received at the pickup store.
-- Returns the new order line id.
-- ---------------------------------------------------------------------
create or replace function public.wbc_add_custom_build(
  p_order_id     bigint,
  p_location_id  bigint,
  p_deck_id      bigint,
  p_trucks_id    bigint,
  p_wheels_id    bigint,
  p_bearings_id  bigint,
  p_grip_id      bigint
)
returns bigint
language plpgsql
set search_path = public
as $$
declare
  v_custom     bigint;
  v_warehouse  bigint;
  v_fee        numeric;
  v_parts      bigint[];
  v_price      numeric;
  v_line_id    bigint;
  v_job_id     bigint;
  v_store      text;
begin
  select code into v_store from locations where id = p_location_id and type = 'store';
  if v_store is null then
    raise exception 'Choose a store to pick up from';
  end if;

  -- The compatibility rules: each choice must be allowed for this deck.
  if not exists (select 1 from build_options where deck_item_id = p_deck_id) then
    raise exception 'Choose a deck for every custom board';
  end if;
  if not exists (select 1 from build_options where deck_item_id = p_deck_id and slot = 'trucks'   and item_id = p_trucks_id)
  or not exists (select 1 from build_options where deck_item_id = p_deck_id and slot = 'wheels'   and item_id = p_wheels_id)
  or not exists (select 1 from build_options where deck_item_id = p_deck_id and slot = 'bearings' and item_id = p_bearings_id)
  or not exists (select 1 from build_options where deck_item_id = p_deck_id and slot = 'grip'     and item_id = p_grip_id) then
    raise exception 'Those parts do not fit that deck';
  end if;

  -- The full parts list: the five choices plus the automatic extras.
  select array[p_deck_id, p_trucks_id, p_wheels_id, p_bearings_id, p_grip_id]
         || coalesce(array_agg(a.item_id), '{}')
  into v_parts
  from build_auto_adds a
  where a.deck_item_id = p_deck_id and a.wheel_item_id = p_wheels_id;

  select coalesce(value, 0) into v_fee from settings where key = 'assembly_fee';
  select sum(i.price) + coalesce(v_fee, 0) into v_price from items i where i.id = any (v_parts);

  select id into v_custom from items where item_type = 'custom' order by id limit 1;
  select id into v_warehouse from locations where type = 'warehouse' order by id limit 1;
  if v_custom is null or v_warehouse is null then
    raise exception 'Custom builds are not set up';
  end if;

  insert into sales_order_lines (order_id, item_id, qty, unit_price)
  values (p_order_id, v_custom, 1, v_price)
  returning id into v_line_id;

  insert into production_orders
    (item_id, location_id, status, qty_started, sales_order_line_id, destination_location_id, note, created_by)
  values
    (v_custom, v_warehouse, 'planned', 1, v_line_id, p_location_id,
     'Custom build for SO-' || lpad(p_order_id::text, 5, '0') || ', pickup at ' || v_store, auth.uid())
  returning id into v_job_id;

  insert into production_order_components (production_order_id, item_id, qty_issued)
  select v_job_id, part_id, 1 from unnest(v_parts) as part_id;

  return v_line_id;
end;
$$;

-- ---------------------------------------------------------------------
-- portal_checkout: places the customer's whole cart as one order.
-- p_lines  looks like [{"item_id": 3, "qty": 1}, ...]           (shop items)
-- p_builds looks like [{"deck_id": 1, "trucks_id": 4, "wheels_id": 7,
--                       "bearings_id": 10, "grip_id": 12}, ...] (custom boards)
-- The order is "placed": no stock moves until staff fulfil it.
-- Prices are read from the items table, never from the browser.
-- Returns the order id.
-- ---------------------------------------------------------------------
create or replace function public.portal_checkout(
  p_location_id     bigint,
  p_lines           jsonb,
  p_builds          jsonb,
  p_requested_date  date default null,
  p_note            text default null
)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_customer  bigint;
  v_order_id  bigint;
  v_tax       numeric;
  v_line      record;
  v_build     record;
  v_price     numeric;
  v_count     integer := 0;
begin
  select id into v_customer from customers where auth_user_id = auth.uid();
  if v_customer is null then
    raise exception 'Finish setting up your customer account first';
  end if;
  if not exists (select 1 from locations where id = p_location_id and type = 'store') then
    raise exception 'Choose a store to pick up from';
  end if;
  if p_requested_date is not null and p_requested_date < wbc_today() then
    raise exception 'The pickup date cannot be in the past';
  end if;
  if jsonb_array_length(coalesce(p_builds, '[]'::jsonb)) > 5 then
    raise exception 'Up to 5 custom boards per order, please';
  end if;
  select value into v_tax from settings where key = 'tax_rate';

  insert into sales_orders
    (customer_id, location_id, channel, status, requested_date, discount_pct, tax_rate, note, created_by)
  values
    (v_customer, p_location_id, 'portal', 'placed', p_requested_date, 0, v_tax,
     nullif(trim(p_note), ''), auth.uid())
  returning id into v_order_id;

  -- Shop items (same rules as portal_place_order).
  for v_line in
    select x.item_id, sum(x.qty) as qty
    from jsonb_to_recordset(coalesce(p_lines, '[]'::jsonb)) as x (item_id bigint, qty numeric)
    group by x.item_id
  loop
    if v_line.qty is null or v_line.qty <= 0 or v_line.qty <> trunc(v_line.qty) or v_line.qty > 99 then
      raise exception 'Every line needs a whole quantity between 1 and 99';
    end if;
    select price into v_price from items
    where id = v_line.item_id and item_type in ('part', 'complete') and is_active;
    if not found or v_price is null then
      raise exception 'One of the items is not for sale';
    end if;
    insert into sales_order_lines (order_id, item_id, qty, unit_price)
    values (v_order_id, v_line.item_id, v_line.qty, v_price);
    v_count := v_count + 1;
  end loop;

  -- Custom boards: one line and one production order each.
  for v_build in
    select * from jsonb_to_recordset(coalesce(p_builds, '[]'::jsonb))
      as b (deck_id bigint, trucks_id bigint, wheels_id bigint, bearings_id bigint, grip_id bigint)
  loop
    perform wbc_add_custom_build(v_order_id, p_location_id, v_build.deck_id, v_build.trucks_id,
                                 v_build.wheels_id, v_build.bearings_id, v_build.grip_id);
    v_count := v_count + 1;
  end loop;

  if v_count = 0 then
    raise exception 'Your cart is empty';
  end if;
  return v_order_id;
end;
$$;

-- The helper is for database functions only; customers call portal_checkout.
revoke execute on function public.wbc_add_custom_build(bigint, bigint, bigint, bigint, bigint, bigint, bigint)
  from public, anon, authenticated;
revoke execute on function public.portal_checkout(bigint, jsonb, jsonb, date, text) from public, anon;
grant  execute on function public.portal_checkout(bigint, jsonb, jsonb, date, text) to authenticated;

-- Result shown after running: the two new functions.
select routine_name, security_type
from information_schema.routines
where routine_schema = 'public' and routine_name in ('portal_checkout', 'wbc_add_custom_build')
order by routine_name;
