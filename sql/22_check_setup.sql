-- =====================================================================
-- 22 · Setup check: what is different from the original setup?
-- READ ONLY. It changes nothing, and you can run it as often as you like.
--
-- sql/10_history.sql resets every transaction, but not the setup. Run
-- this BEFORE sql/10 to find setup changes left over from testing.
--
-- It compares everything staff can edit on the website with the
-- original values from sql/02 and sql/11:
--   * Settings
--   * Items (name, price, cost, lead time, supplier, review days, active)
--   * BOM quantities
--   * Suppliers (contact details, lead time, payment terms, active)
-- The website cannot change locations, reason codes or the Build Your
-- Own Board rules, so those are not checked.
--
-- How to read the result:
--   SUMMARY = how many differences there are. 0 means the setup matches.
--   CHECK   = a difference. Change it back on the page named in
--             "where_to_fix", unless your team changed it on purpose.
--   INFO    = good to know. Usually nothing to fix.
-- =====================================================================

with

-- ============ the original values ============
o_settings (setting_key, setting_name, setting_value) as (
  values
    ('ordering_cost',     'Ordering cost per PO',                 25),
    ('holding_rate',      'Annual holding cost rate',             0.25),
    ('service_level_z',   'Service level z-score',                1.65),
    ('tax_rate',          'Sales tax rate',                       0.0725),
    ('assembly_fee',      'Custom build assembly fee',            10),
    ('usage_window_days', 'Days of history used for average usage', 90),
    ('mrp_horizon_days',  'MRP planning horizon',                 30)
),
o_suppliers (supplier, contact, email, phone, lead_days, terms_days) as (
  values
    ('Timberline Deck Works',  'Hank Sorensen',   'orders@timberlinedeckworks.example', '801-555-0121', 21, 30),
    ('Ridgeline Truck Co.',    'Maria Castillo',  'sales@ridgelinetruck.example',       '801-555-0134', 14, 30),
    ('Urethane Labs',          'Devon Park',      'devon@urethanelabs.example',         '385-555-0147', 10, 45),
    ('Precision Spin Supply',  'Alice Nakamura',  'alice@precisionspin.example',        '801-555-0158',  7, 15),
    ('GripLine Accessories',   'Tyler Jensen',    'tyler@gripline.example',             '435-555-0163',  5, 30),
    ('Beehive Packaging',      'Ruth Olsen',      'ruth@beehivepackaging.example',      '801-555-0172',  3, 15)
),
o_items (sku, item_name, supplier, lead_days, cost, price) as (
  values
    ('WBC-1001', 'Street Deck 8.0"',                    'Timberline Deck Works', 21, 22.00,  60.00),
    ('WBC-1002', 'Street Deck 8.5"',                    'Timberline Deck Works', 21, 24.00,  65.00),
    ('WBC-1003', 'Cruiser Deck',                        'Timberline Deck Works', 21, 28.00,  70.00),
    ('WBC-1004', 'Longboard Deck',                      'Timberline Deck Works', 21, 45.00, 110.00),
    ('WBC-1005', 'Mini Deck 7.5"',                      'Timberline Deck Works', 21, 18.00,  45.00),
    ('WBC-1101', 'Standard Trucks (pair)',              'Ridgeline Truck Co.',   14, 20.00,  50.00),
    ('WBC-1102', 'Longboard Trucks (pair)',             'Ridgeline Truck Co.',   14, 30.00,  70.00),
    ('WBC-1201', 'Street Wheels 52mm (set of 4)',       'Urethane Labs',         10, 14.00,  35.00),
    ('WBC-1202', 'Soft Cruiser Wheels 60mm (set of 4)', 'Urethane Labs',         10, 16.00,  40.00),
    ('WBC-1203', 'Longboard Wheels 70mm (set of 4)',    'Urethane Labs',         10, 22.00,  55.00),
    ('WBC-1301', 'ABEC-7 Bearings (set of 8)',          'Precision Spin Supply',  7,  6.00,  18.00),
    ('WBC-1302', 'Ceramic Bearings (set of 8)',         'Precision Spin Supply',  7, 20.00,  50.00),
    ('WBC-1401', 'Hardware Kit 1"',                     'Precision Spin Supply',  7,  1.50,   5.00),
    ('WBC-1402', 'Hardware Kit 1.25"',                  'Precision Spin Supply',  7,  1.75,   5.00),
    ('WBC-1501', 'Grip Tape Sheet',                     'GripLine Accessories',   5,  3.00,  10.00),
    ('WBC-1502', 'Longboard Grip Tape',                 'GripLine Accessories',   5,  5.00,  15.00),
    ('WBC-1601', 'Riser Pads (pair)',                   'GripLine Accessories',   5,  2.00,   8.00),
    ('WBC-1602', 'Helmet',                              'GripLine Accessories',   5, 18.00,  45.00),
    ('WBC-1603', 'Skate Tool',                          'GripLine Accessories',   5,  5.00,  15.00),
    ('WBC-1701', 'Shipping Box',                        'Beehive Packaging',      3,  2.50,   3.00),
    -- boards have no supplier, lead time or typed-in cost
    ('WBC-2001', 'Street Complete 8.0"',                null, null, null, 140.00),
    ('WBC-2002', 'Pro Complete 8.5"',                   null, null, null, 180.00),
    ('WBC-2003', 'Cruiser Complete',                    null, null, null, 150.00),
    ('WBC-2004', 'Longboard Complete',                  null, null, null, 220.00),
    ('WBC-2005', 'Beginner Starter Kit',                null, null, null, 150.00),
    ('WBC-3000', 'Custom Board',                        null, null, null, null)
),
-- Every BOM quantity is originally 1.
o_bom (board, part) as (
  values
    ('WBC-2001', 'WBC-1001'), ('WBC-2001', 'WBC-1101'), ('WBC-2001', 'WBC-1201'), ('WBC-2001', 'WBC-1301'),
    ('WBC-2001', 'WBC-1501'), ('WBC-2001', 'WBC-1401'), ('WBC-2001', 'WBC-1701'),
    ('WBC-2002', 'WBC-1002'), ('WBC-2002', 'WBC-1101'), ('WBC-2002', 'WBC-1201'), ('WBC-2002', 'WBC-1302'),
    ('WBC-2002', 'WBC-1501'), ('WBC-2002', 'WBC-1401'), ('WBC-2002', 'WBC-1701'),
    ('WBC-2003', 'WBC-1003'), ('WBC-2003', 'WBC-1101'), ('WBC-2003', 'WBC-1202'), ('WBC-2003', 'WBC-1301'),
    ('WBC-2003', 'WBC-1501'), ('WBC-2003', 'WBC-1402'), ('WBC-2003', 'WBC-1601'), ('WBC-2003', 'WBC-1701'),
    ('WBC-2004', 'WBC-1004'), ('WBC-2004', 'WBC-1102'), ('WBC-2004', 'WBC-1203'), ('WBC-2004', 'WBC-1301'),
    ('WBC-2004', 'WBC-1502'), ('WBC-2004', 'WBC-1402'), ('WBC-2004', 'WBC-1601'), ('WBC-2004', 'WBC-1701'),
    ('WBC-2005', 'WBC-1005'), ('WBC-2005', 'WBC-1101'), ('WBC-2005', 'WBC-1202'), ('WBC-2005', 'WBC-1301'),
    ('WBC-2005', 'WBC-1501'), ('WBC-2005', 'WBC-1401'), ('WBC-2005', 'WBC-1602'), ('WBC-2005', 'WBC-1701')
),

-- ============ the values in the database now ============
n_items as (
  select i.*, s.name as supplier
  from public.items i
  left join public.suppliers s on s.id = i.supplier_id
),

-- ============ both lists in the same shape: page, thing, field, value ============
-- (trim_scale drops extra zeros, so 22.00 and 22 count as the same number.)
original_list (page, thing, field, val) as (
  select 'Settings', setting_key, 'Value', cast(trim_scale(setting_value) as text) from o_settings
  union all select 'Suppliers', supplier, 'Contact', contact from o_suppliers
  union all select 'Suppliers', supplier, 'Email', email from o_suppliers
  union all select 'Suppliers', supplier, 'Phone', phone from o_suppliers
  union all select 'Suppliers', supplier, 'Lead time (days)', cast(lead_days as text) from o_suppliers
  union all select 'Suppliers', supplier, 'Payment terms (days)', cast(terms_days as text) from o_suppliers
  union all select 'Suppliers', supplier, 'Active', 'Yes' from o_suppliers
  union all select 'Items & BOMs', sku, 'Name', item_name from o_items
  union all select 'Items & BOMs', sku, 'Supplier', supplier from o_items
  union all select 'Items & BOMs', sku, 'Lead time (days)', cast(lead_days as text) from o_items
  union all select 'Items & BOMs', sku, 'Quoted cost', cast(trim_scale(cost) as text) from o_items
  union all select 'Items & BOMs', sku, 'Price', cast(trim_scale(price) as text) from o_items
  union all select 'Items & BOMs', sku, 'Review every (days)', '30' from o_items
  union all select 'Items & BOMs', sku, 'Active', 'Yes' from o_items
  union all select 'Items & BOMs', board || ' BOM: ' || part, 'Quantity', '1' from o_bom
),
now_list (page, thing, field, val) as (
  select 'Settings', key, 'Value', cast(trim_scale(value) as text) from public.settings
  union all select 'Suppliers', name, 'Contact', contact_name from public.suppliers
  union all select 'Suppliers', name, 'Email', email from public.suppliers
  union all select 'Suppliers', name, 'Phone', phone from public.suppliers
  union all select 'Suppliers', name, 'Lead time (days)', cast(quoted_lead_time_days as text) from public.suppliers
  union all select 'Suppliers', name, 'Payment terms (days)', cast(payment_terms_days as text) from public.suppliers
  union all select 'Suppliers', name, 'Active', case when is_active then 'Yes' else 'No' end from public.suppliers
  union all select 'Items & BOMs', sku, 'Name', name from n_items
  union all select 'Items & BOMs', sku, 'Supplier', supplier from n_items
  union all select 'Items & BOMs', sku, 'Lead time (days)', cast(lead_time_days as text) from n_items
  union all select 'Items & BOMs', sku, 'Quoted cost', cast(trim_scale(standard_cost) as text) from n_items
  union all select 'Items & BOMs', sku, 'Price', cast(trim_scale(price) as text) from n_items
  union all select 'Items & BOMs', sku, 'Review every (days)', cast(review_interval_days as text) from n_items
  union all select 'Items & BOMs', sku, 'Active', case when is_active then 'Yes' else 'No' end from n_items
  union all
  select 'Items & BOMs', p.sku || ' BOM: ' || c.sku, 'Quantity', cast(trim_scale(b.qty) as text)
  from public.bom_lines b
  join public.items p on p.id = b.parent_item_id
  join public.items c on c.id = b.component_item_id
),

-- ============ the differences ============
differences (status, where_to_fix, thing, field, original_value, value_now) as (
  -- 1. The same thing, but a value has changed.
  select 'CHECK', o.page, o.thing, o.field, coalesce(o.val, '(blank)'), coalesce(n.val, '(blank)')
  from original_list o
  join now_list n on n.page = o.page and n.thing = o.thing and n.field = o.field
  where coalesce(o.val, '(blank)') <> coalesce(n.val, '(blank)')

  union all
  -- 2. Something original is gone (a renamed supplier shows here and in 3).
  select distinct 'CHECK', o.page, o.thing, 'Missing or renamed', 'In the original setup', 'Not found'
  from original_list o
  where not exists (select 1 from now_list n where n.page = o.page and n.thing = o.thing)

  union all
  -- 3. Something was added. If it is already inactive, it is only INFO.
  select distinct
    case when exists (select 1 from now_list a
                      where a.page = n.page and a.thing = n.thing and a.field = 'Active' and a.val = 'No')
         then 'INFO' else 'CHECK' end,
    n.page, n.thing, 'Added or renamed', 'Not in the original setup',
    case when exists (select 1 from now_list a
                      where a.page = n.page and a.thing = n.thing and a.field = 'Active' and a.val = 'No')
         then 'Inactive, so it can stay' else 'In the system now' end
  from now_list n
  where not exists (select 1 from original_list o where o.page = n.page and o.thing = n.thing)
),

report (sort_order, status, where_to_fix, thing, field, original_value, value_now) as (
  select 0, 'SUMMARY', '', 'Differences to check', '', '0', cast(count(*) as text)
  from differences where status = 'CHECK'

  union all
  select case when d.status = 'CHECK' then 1 else 2 end,
         d.status, d.where_to_fix, coalesce(s.setting_name, d.thing), d.field, d.original_value, d.value_now
  from differences d
  left join o_settings s on d.where_to_fix = 'Settings' and s.setting_key = d.thing

  union all
  select 3, 'INFO', 'Due for Review', 'Items marked as reviewed', '', '0', cast(count(*) as text)
  from public.items where last_reviewed_at is not null

  union all
  select 3, 'INFO', '', 'Customer accounts made on the sign-up page', '', '0', cast(count(*) as text)
  from public.customers where customer_no like 'P-%'
)

select status, where_to_fix, thing, field, original_value, value_now
from report
order by sort_order, where_to_fix, thing, field;
