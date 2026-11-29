-- =====================================================================
-- 21 · Rework uses a spare part; a scrapped custom board is remade
-- Run after 20_custom_board_tracking.sql. Safe to re-run.
--
-- How the workshop works:
--   * REWORK = the board had a problem and was fixed. Fixing it takes a
--     new part from stock: a bad bearing is swapped for a new bearing,
--     a cracked deck for a new deck, and so on. Each scrap reason now
--     says which kind of part it replaces (reason_codes.replaces_category).
--     On completion, every reworked board takes one more of that part
--     from warehouse stock, and its cost is added to the job, so the
--     board's cost includes the fix.
--   * SCRAP = the whole board was thrown away. For a custom board that a
--     customer is waiting for, completing the job now plans the
--     replacement build straight away (same parts, same order), so the
--     workshop sees it at once and the store does nothing.
-- =====================================================================

-- Which kind of part each reason replaces when the board is reworked.
alter table public.reason_codes add column if not exists replaces_category text;

update public.reason_codes set replaces_category = 'deck'     where code = 'cracked_deck';
update public.reason_codes set replaces_category = 'hardware' where code = 'stripped_hardware';
update public.reason_codes set replaces_category = 'bearings' where code = 'bad_bearing';
update public.reason_codes set replaces_category = 'grip'     where code = 'grip_misapplied';

-- ---------------------------------------------------------------------
-- complete_production_order (same as sql/09, plus steps 2 and 5):
--   1. records the scrap and rework rows,
--   2. NEW: for each reworked board, issues one more of the replaced part
--      (the job's own part in that category) at its average cost, and
--      adds it to the job's parts list,
--   3. receives the good boards into stock at
--      cost of all parts issued / boards started, and re-averages,
--   4. stamps the finish time and sets the order to completed,
--   5. NEW: a custom board with no good board left is remade at once.
-- Returns the number of good boards received.
-- ---------------------------------------------------------------------
create or replace function public.complete_production_order(
  p_order_id     bigint,
  p_events       jsonb default '[]'::jsonb,
  p_finished_at  timestamptz default null
)
returns numeric
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order     production_orders%rowtype;
  v_finish    timestamptz := coalesce(p_finished_at, now());
  v_event     record;
  v_scrapped  numeric := 0;
  v_reworked  numeric := 0;
  v_good      numeric;
  v_total     numeric;
  v_unit      numeric;
  v_part      record;
  v_extra     numeric;
  v_cost      numeric;
  v_spare     numeric;
begin
  if not is_staff() then
    raise exception 'Only staff can complete production orders';
  end if;

  select * into v_order from production_orders where id = p_order_id for update;
  if not found then
    raise exception 'Production order not found';
  end if;
  if v_order.status <> 'in_progress' then
    raise exception 'Only a production order that is in progress can be completed';
  end if;
  if v_finish > now() + interval '5 minutes' then
    raise exception 'The finish time cannot be in the future';
  end if;
  -- The screen's time box only has minutes, so compare to the minute.
  if v_finish < date_trunc('minute', v_order.started_at) then
    raise exception 'The finish time cannot be before the start time';
  end if;
  v_finish := greatest(v_finish, v_order.started_at);

  for v_event in
    select x.reason_code, x.disposition, sum(x.qty) as qty
    from jsonb_to_recordset(coalesce(p_events, '[]'::jsonb))
           as x (reason_code text, qty numeric, disposition text)
    group by x.reason_code, x.disposition
  loop
    if v_event.qty is null or v_event.qty <= 0 or v_event.qty <> trunc(v_event.qty) then
      raise exception 'Every scrap or rework line needs a whole quantity above zero';
    end if;
    if v_event.disposition is null or v_event.disposition not in ('scrap', 'rework') then
      raise exception 'Each line must be marked scrap or rework';
    end if;
    if not exists (select 1 from reason_codes
                   where code = v_event.reason_code and kind = 'scrap' and is_active) then
      raise exception 'Choose a reason code for every scrap or rework line';
    end if;

    insert into production_scrap (production_order_id, qty, reason_code, disposition)
    values (p_order_id, v_event.qty, v_event.reason_code, v_event.disposition);

    if v_event.disposition = 'scrap' then
      v_scrapped := v_scrapped + v_event.qty;
    else
      v_reworked := v_reworked + v_event.qty;

      -- The fix: take a new part of the replaced kind from warehouse stock.
      select c.id, c.item_id, c.qty_issued, c.unit_cost, i.name
      into v_part
      from production_order_components c
      join items i on i.id = c.item_id
      join reason_codes r on r.code = v_event.reason_code
      where c.production_order_id = p_order_id and i.category = r.replaces_category
      order by c.id
      limit 1;

      if found then
        -- One board's worth of that part per reworked board.
        v_extra := v_event.qty * round(v_part.qty_issued / v_order.qty_started);
        select avg_cost into v_cost from items where id = v_part.item_id;
        select qty_on_hand into v_spare from inventory_levels
        where item_id = v_part.item_id and location_id = v_order.location_id;
        if coalesce(v_spare, 0) < v_extra then
          raise exception 'Not enough spare % in the warehouse to rework % board(s) (need %, have %). Receive more, or mark the board scrapped.',
            v_part.name, v_event.qty, v_extra, coalesce(v_spare, 0);
        end if;

        perform wbc_post_movement(
          v_part.item_id, v_order.location_id, -v_extra, v_cost,
          'production_issue', null, 'production_order', p_order_id,
          'MO-' || lpad(p_order_id::text, 5, '0') || ' rework', v_finish);

        -- Add it to the job's parts, keeping the blended cost per unit.
        update production_order_components
        set unit_cost  = round((qty_issued * unit_cost + v_extra * v_cost) / (qty_issued + v_extra), 4),
            qty_issued = qty_issued + v_extra
        where id = v_part.id;
      end if;
    end if;
  end loop;

  v_good := v_order.qty_started - v_scrapped;
  if v_good < 0 then
    raise exception 'Scrapped (%) is more than the % boards started', v_scrapped, v_order.qty_started;
  end if;
  if v_reworked > v_good then
    raise exception 'Reworked (%) is more than the % good boards', v_reworked, v_good;
  end if;

  -- Roll the cost up from the parts that were issued (now including any rework parts).
  select coalesce(sum(qty_issued * unit_cost), 0) into v_total
  from production_order_components where production_order_id = p_order_id;
  v_unit := round(v_total / v_order.qty_started, 4);

  if v_good > 0 then
    perform wbc_post_movement(
      v_order.item_id, coalesce(v_order.destination_location_id, v_order.location_id),
      v_good, v_unit,
      'production_receipt', null, 'production_order', p_order_id,
      'MO-' || lpad(p_order_id::text, 5, '0'), v_finish, true);
  end if;

  update production_orders
  set status = 'completed', finished_at = v_finish,
      qty_good = v_good, qty_scrapped = v_scrapped, qty_reworked = v_reworked
  where id = p_order_id;

  -- A customer's custom board was scrapped: plan its replacement now.
  if v_good = 0 and v_order.sales_order_line_id is not null
     and exists (select 1 from sales_order_lines l
                 join sales_orders o on o.id = l.order_id
                 where l.id = v_order.sales_order_line_id
                   and o.status = 'placed' and l.qty > l.qty_fulfilled) then
    perform remake_custom_build(v_order.sales_order_line_id);
  end if;

  return v_good;
end;
$$;

-- Result shown after running: each scrap reason and the part it replaces on rework.
select code, label, replaces_category from reason_codes where kind = 'scrap' order by code;
