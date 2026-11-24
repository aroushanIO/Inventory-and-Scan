-- Café Orders · Supabase setup, part 2 of 2: stock (inventory), online orders from customers, admin.
-- Run 01_orders.sql first. Safe to run again: it never deletes data.
--
-- How stock works
--   on hand = everything received or corrected (cafe.stock_moves)
--           − ingredients used by orders since stock tracking started (cafe.order_constituents, cancelled orders left out)
--   Recipe amounts are converted to the material's stock unit (oz → lb, fl oz → ml…). When that isn't possible
--   (lettuce used in oz, bought by the head) set materials.recipe_per_base on the admin page.
--
-- Who can call what
--   public.cafe_public(payload)  no key        customers: menu, place an order, check its status
--   public.cafe_api(payload)     read key      menu, orders, order, usage, stock, materials
--                                write key     + createOrder, updateStatus, barcode, receive        (staff devices)
--                                admin key     + inventory, moves, count, adjust, setMaterial, barcodes, unlinkBarcode,
--                                                setMenuItem, setSettings
--   public.cafe_stock(key)       read key      GET link: what's on hand

/* ───────────── changes to existing tables ───────────── */

alter table cafe.settings add column if not exists stock_since timestamptz;
alter table cafe.settings add column if not exists online_orders boolean not null default true;
alter table cafe.settings add column if not exists online_types text[] not null default array['Pickup','Dine-in'];
update cafe.settings set stock_since = coalesce(stock_since, now()) where id = 1;

alter table cafe.orders add column if not exists phone text not null default '';
alter table cafe.orders add column if not exists track_token text;

alter table cafe.api_keys drop constraint if exists api_keys_scope_check;
alter table cafe.api_keys add constraint api_keys_scope_check check (scope in ('read','write','admin'));

alter table cafe.materials add column if not exists reorder_at numeric;        -- optional: reorder when on hand ≤ this (stock unit)
alter table cafe.materials add column if not exists recipe_per_base numeric;   -- optional: recipe units in one stock unit, e.g. 16 (oz per head)

/* ───────────── new tables ───────────── */

-- A scanned barcode on a supplier's pack → which material, and how much one pack adds
create table if not exists cafe.material_barcodes (
  code        text primary key,
  material_id text not null references cafe.materials (material_id) on update cascade on delete cascade,
  pack_qty    numeric not null check (pack_qty > 0),      -- in the material's stock unit
  label       text not null default '',
  created_at  timestamptz not null default now()
);

-- Every change to stock that isn't an order: deliveries, stock counts, waste
create table if not exists cafe.stock_moves (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  material_id text not null references cafe.materials (material_id) on update cascade on delete cascade,
  qty         numeric not null,                            -- stock unit; + in, − out
  kind        text not null check (kind in ('receive','count','adjust','waste')),
  packs       numeric,
  barcode     text,
  note        text not null default '',
  source      text not null default '',
  client_ref  text unique                                  -- sender's id, so a retry is never counted twice
);
create index if not exists stock_moves_material_idx on cafe.stock_moves (material_id);
create index if not exists stock_moves_created_idx on cafe.stock_moves (created_at desc);
create index if not exists order_constituents_material_idx on cafe.order_constituents (material_id);

alter table cafe.material_barcodes enable row level security;
alter table cafe.stock_moves enable row level security;

/* ───────────── units ───────────── */

create or replace function cafe.unit_norm(u text) returns text
language sql immutable as $$
  select case regexp_replace(lower(btrim(coalesce(u, ''))), '[.\s]+', ' ', 'g')
    when 'fl oz' then 'fl oz' when 'floz' then 'fl oz' when 'fluid oz' then 'fl oz' when 'fl ounce' then 'fl oz'
    when 'ounce' then 'oz' when 'ounces' then 'oz'
    when 'lbs' then 'lb' when 'pound' then 'lb' when 'pounds' then 'lb'
    when 'gram' then 'g' when 'grams' then 'g' when 'gr' then 'g'
    when 'kilogram' then 'kg' when 'kgs' then 'kg'
    when 'liter' then 'l' when 'litre' then 'l' when 'liters' then 'l' when 'ltr' then 'l'
    when 'milliliter' then 'ml' when 'millilitre' then 'ml' when 'mls' then 'ml'
    when 'gallon' then 'gal' when 'gallons' then 'gal' when 'pint' then 'pt' when 'pints' then 'pt'
    when 'quart' then 'qt' when 'quarts' then 'qt' when 'cups' then 'cup'
    when 'pcs' then 'piece' when 'pc' then 'piece' when 'pieces' then 'piece' when 'ea' then 'piece' when 'each' then 'piece'
    when 'ct' then 'count'
    else regexp_replace(regexp_replace(lower(btrim(coalesce(u, ''))), '[.\s]+', ' ', 'g'), 's$', '') end
$$;

-- grams or millilitres in one unit; null = not a weight/volume unit
create or replace function cafe.unit_size(u text, OUT dim text, OUT size numeric)
language sql immutable as $$
  select case n when 'oz' then 'mass' when 'lb' then 'mass' when 'g' then 'mass' when 'kg' then 'mass'
                when 'fl oz' then 'vol' when 'ml' then 'vol' when 'l' then 'vol' when 'gal' then 'vol'
                when 'pt' then 'vol' when 'qt' then 'vol' when 'cup' then 'vol' end,
         case n when 'oz' then 28.349523 when 'lb' then 453.59237 when 'g' then 1 when 'kg' then 1000
                when 'fl oz' then 29.573530 when 'ml' then 1 when 'l' then 1000 when 'gal' then 3785.4118
                when 'pt' then 473.17647 when 'qt' then 946.35295 when 'cup' then 236.58824 end
  from (select cafe.unit_norm(u) n) x
$$;

-- recipe amount → stock unit. Null when it can't be converted (and no recipe_per_base is set).
create or replace function cafe.to_stock_unit(q numeric, recipe_unit text, stock_unit text, per_base numeric)
returns numeric language sql immutable as $$
  select case
    when q is null then null
    when cafe.unit_norm(recipe_unit) = cafe.unit_norm(stock_unit) then q
    when a.dim is not null and a.dim = b.dim then q * a.size / b.size
    when per_base is not null and per_base > 0 then q / per_base
    else null end
  from cafe.unit_size(recipe_unit) a, cafe.unit_size(stock_unit) b
$$;

/* ───────────── stock ───────────── */

-- One row per material: what's on hand, what came in and went out in a period, and whether to reorder.
create or replace function cafe.stock_rows(p_from timestamptz, p_to timestamptz)
returns table (material_id text, name text, category text, unit text, pack_size text, pack_qty numeric, supplier text,
               lead_time_days numeric, reorder_at numeric, recipe_per_base numeric,
               on_hand numeric, received numeric, used numeric, adjusted numeric, daily_use numeric,
               days_left numeric, unconverted integer, tracked boolean, status text, last_received timestamptz)
language sql stable set search_path = '' as $$
  with s as (select coalesce(stock_since, '-infinity'::timestamptz) since from cafe.settings where id = 1),
  use as (
    select c.material_id, o.created_at,
           cafe.to_stock_unit(c.total_usage, c.unit, m.base_unit, m.recipe_per_base) q
    from cafe.order_constituents c
    join cafe.orders o on o.id = c.order_id and o.status <> 'Cancelled'
    join cafe.materials m on m.material_id = c.material_id
    cross join s where o.created_at >= s.since
  ),
  u as (
    select material_id,
           sum(q) filter (where q is not null) used_all,
           sum(q) filter (where q is not null and created_at >= p_from and created_at < p_to) used_period,
           sum(q) filter (where q is not null and created_at >= now() - interval '14 days') used_14,
           count(*) filter (where q is null)::integer unconverted
    from use group by material_id
  ),
  mv as (
    select material_id, sum(qty) total,
           sum(qty) filter (where kind = 'receive' and created_at >= p_from and created_at < p_to) received_period,
           sum(qty) filter (where kind <> 'receive' and created_at >= p_from and created_at < p_to) adjusted_period,
           max(created_at) filter (where kind = 'receive') last_received
    from cafe.stock_moves group by material_id
  ),
  days as (select greatest(1, least(14, extract(epoch from now() - s.since) / 86400.0)) d from s)
  select m.material_id, m.name, m.category, m.base_unit, m.pack_size, m.pack_qty, m.supplier, m.lead_time_days,
         m.reorder_at, m.recipe_per_base,
         round(coalesce(mv.total, 0) - coalesce(u.used_all, 0), 3) on_hand,
         round(coalesce(mv.received_period, 0), 3), round(coalesce(u.used_period, 0), 3), round(coalesce(mv.adjusted_period, 0), 3),
         round(coalesce(u.used_14, 0) / days.d, 4) daily_use,
         case when mv.material_id is not null and coalesce(u.used_14, 0) > 0 then round((coalesce(mv.total, 0) - coalesce(u.used_all, 0)) / (u.used_14 / days.d), 1) end days_left,
         coalesce(u.unconverted, 0),
         (mv.material_id is not null) tracked,
         case
           when mv.material_id is null and u.material_id is null then 'not tracked'
           when mv.material_id is null then 'not counted'
           when coalesce(mv.total, 0) - coalesce(u.used_all, 0) <= 0 then 'out'
           when m.reorder_at is not null and coalesce(mv.total, 0) - coalesce(u.used_all, 0) <= m.reorder_at then 'reorder'
           when coalesce(u.used_14, 0) > 0
                and (coalesce(mv.total, 0) - coalesce(u.used_all, 0)) / (u.used_14 / days.d) <= coalesce(m.lead_time_days, 2) + 2 then 'reorder'
           else 'ok' end status,
         mv.last_received
  from cafe.materials m
  cross join days
  left join u on u.material_id = m.material_id
  left join mv on mv.material_id = m.material_id
$$;

create or replace function cafe.stock_json(p_from text, p_to text, p_all boolean) returns jsonb
language plpgsql stable set search_path = '' as $$
declare
  f timestamptz := coalesce(cafe.bound(p_from, false), cafe.today_start() - interval '6 days');
  t timestamptz := coalesce(cafe.bound(p_to, true), now() + interval '1 day');
begin
  return jsonb_build_object('ok', true, 'from', f, 'to', t,
    'since', (select stock_since from cafe.settings where id = 1),
    'materials', coalesce((select jsonb_agg(jsonb_build_object(
        'materialId', r.material_id, 'name', r.name, 'category', r.category, 'unit', r.unit,
        'packSize', r.pack_size, 'packQty', r.pack_qty, 'supplier', r.supplier, 'leadTimeDays', r.lead_time_days,
        'reorderAt', r.reorder_at, 'recipePerBase', r.recipe_per_base,
        'onHand', r.on_hand, 'received', r.received, 'used', r.used, 'adjusted', r.adjusted,
        'dailyUse', r.daily_use, 'daysLeft', r.days_left, 'unconverted', r.unconverted,
        'tracked', r.tracked, 'status', r.status, 'lastReceived', r.last_received)
        order by case r.status when 'out' then 0 when 'reorder' then 1 when 'not counted' then 2 when 'ok' then 3 else 4 end,
                 r.category, r.name)
      from cafe.stock_rows(f, t) r
      where coalesce(p_all, false) or r.status <> 'not tracked' or r.received <> 0), '[]'::jsonb));
exception when others then
  return cafe.err(sqlerrm);
end $$;

create or replace function cafe.materials_json() returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('ok', true, 'materials', coalesce(jsonb_agg(jsonb_build_object(
      'materialId', m.material_id, 'name', m.name, 'category', m.category, 'unit', m.base_unit,
      'packSize', m.pack_size, 'packQty', m.pack_qty, 'supplier', m.supplier,
      'barcodes', (select count(*) from cafe.material_barcodes b where b.material_id = m.material_id))
    order by m.category, m.name), '[]'::jsonb))
  from cafe.materials m
$$;

create or replace function cafe.on_hand(p_material text) returns numeric
language sql stable set search_path = '' as $$
  select r.on_hand from cafe.stock_rows(now(), now()) r where r.material_id = p_material
$$;

create or replace function cafe.barcode_json(p_code text) returns jsonb
language sql stable set search_path = '' as $$
  select coalesce((select jsonb_build_object('ok', true, 'found', true, 'code', b.code, 'materialId', b.material_id,
        'packQty', b.pack_qty, 'label', b.label, 'name', m.name, 'unit', m.base_unit, 'packSize', m.pack_size,
        'category', m.category, 'onHand', cafe.on_hand(b.material_id))
      from cafe.material_barcodes b join cafe.materials m on m.material_id = b.material_id
      where b.code = btrim(coalesce(p_code, ''))),
    jsonb_build_object('ok', true, 'found', false, 'code', btrim(coalesce(p_code, ''))))
$$;

-- Deliveries. lines: [{materialId, packs, packQty, qty?, barcode?, label?, ref?}]
-- qty (stock unit) = qty if given, else packs × packQty. A barcode not linked yet is linked to the material.
create or replace function cafe.receive(p jsonb, p_source text) returns jsonb
language plpgsql set search_path = '' as $$
declare
  l jsonb; m cafe.materials; v_qty numeric; v_packs numeric; v_pack numeric; v_code text; v_ref text;
  done jsonb := '[]'::jsonb; dup integer := 0;
begin
  if jsonb_typeof(p -> 'lines') is distinct from 'array' or jsonb_array_length(p -> 'lines') = 0 then
    return cafe.err('Nothing to receive');
  end if;
  if jsonb_array_length(p -> 'lines') > 200 then return cafe.err('Too many lines (max 200)'); end if;
  for l in select value from jsonb_array_elements(p -> 'lines') loop
    select * into m from cafe.materials where material_id = l ->> 'materialId';
    if not found then return cafe.err('Unknown material ' || coalesce(l ->> 'materialId', '')); end if;
    begin
      v_packs := nullif(l ->> 'packs', '')::numeric;
      v_pack := coalesce(nullif(l ->> 'packQty', '')::numeric, m.pack_qty);
      v_qty := coalesce(nullif(l ->> 'qty', '')::numeric, v_packs * v_pack);
    exception when others then return cafe.err('Amounts for ' || m.name || ' must be numbers'); end;
    if v_qty is null or v_qty <= 0 or v_qty > 1000000 then return cafe.err('Enter how much ' || m.name || ' came in'); end if;
    v_code := nullif(btrim(coalesce(l ->> 'barcode', '')), '');
    v_ref := nullif(left(btrim(coalesce(l ->> 'ref', '')), 100), '');
    if v_code is not null and v_pack is not null and v_pack > 0 then
      insert into cafe.material_barcodes (code, material_id, pack_qty, label)
      values (v_code, m.material_id, v_pack, left(coalesce(l ->> 'label', ''), 120))
      on conflict (code) do nothing;
    end if;
    begin
      insert into cafe.stock_moves (material_id, qty, kind, packs, barcode, note, source, client_ref)
      values (m.material_id, round(v_qty, 4), 'receive', v_packs, v_code, left(coalesce(p ->> 'note', ''), 300), p_source, v_ref);
    exception when unique_violation then dup := dup + 1; continue;
    end;
    done := done || jsonb_build_object('materialId', m.material_id, 'name', m.name, 'qty', round(v_qty, 4), 'unit', m.base_unit);
  end loop;
  return jsonb_build_object('ok', true, 'received', done, 'duplicates', dup,
    'onHand', coalesce((select jsonb_object_agg(x ->> 'materialId', cafe.on_hand(x ->> 'materialId')) from jsonb_array_elements(done) x), '{}'::jsonb));
end $$;

/* ───────────── admin ───────────── */

create or replace function cafe.admin_action(a text, p jsonb, p_source text) returns jsonb
language plpgsql set search_path = '' as $$
declare m cafe.materials; v numeric; cur numeric; r jsonb;
begin
  if a = 'inventory' then
    return cafe.stock_json(p ->> 'from', p ->> 'to', true);
  elsif a = 'moves' then
    return jsonb_build_object('ok', true, 'moves', coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'at', s.created_at, 'materialId', s.material_id, 'name', mm.name, 'unit', mm.base_unit,
        'qty', s.qty, 'kind', s.kind, 'packs', s.packs, 'barcode', s.barcode, 'note', s.note, 'source', s.source) order by s.created_at desc)
      from (select * from cafe.stock_moves x
            where (p ->> 'materialId') is null or x.material_id = p ->> 'materialId'
            order by x.created_at desc limit least(greatest(coalesce((p ->> 'limit')::integer, 100), 1), 1000)) s
      join cafe.materials mm on mm.material_id = s.material_id), '[]'::jsonb));
  elsif a in ('count', 'adjust') then
    select * into m from cafe.materials where material_id = p ->> 'materialId';
    if not found then return cafe.err('Unknown material'); end if;
    begin v := (p ->> case when a = 'count' then 'counted' else 'qty' end)::numeric;
    exception when others then return cafe.err('Enter a number'); end;
    if v is null then return cafe.err('Enter a number'); end if;
    if a = 'count' then
      if v < 0 then return cafe.err('A count can''t be below zero'); end if;
      cur := coalesce(cafe.on_hand(m.material_id), 0);
      insert into cafe.stock_moves (material_id, qty, kind, note, source)
      values (m.material_id, round(v - cur, 4), 'count', left(coalesce(p ->> 'note', 'Stock count'), 300), p_source);
    else
      if v = 0 then return cafe.err('Enter a non-zero amount'); end if;
      insert into cafe.stock_moves (material_id, qty, kind, note, source)
      values (m.material_id, round(v, 4), case when p ->> 'kind' = 'waste' then 'waste' else 'adjust' end,
              left(coalesce(p ->> 'note', ''), 300), p_source);
    end if;
    return jsonb_build_object('ok', true, 'materialId', m.material_id, 'onHand', cafe.on_hand(m.material_id));
  elsif a = 'setMaterial' then
    update cafe.materials set
      reorder_at = case when p ? 'reorderAt' then nullif(p ->> 'reorderAt', '')::numeric else reorder_at end,
      recipe_per_base = case when p ? 'recipePerBase' then nullif(p ->> 'recipePerBase', '')::numeric else recipe_per_base end,
      pack_qty = case when p ? 'packQty' and nullif(p ->> 'packQty', '') is not null then (p ->> 'packQty')::numeric else pack_qty end
    where material_id = p ->> 'materialId' returning * into m;
    if not found then return cafe.err('Unknown material'); end if;
    return jsonb_build_object('ok', true, 'materialId', m.material_id);
  elsif a = 'barcodes' then
    return jsonb_build_object('ok', true, 'barcodes', coalesce((select jsonb_agg(jsonb_build_object(
        'code', b.code, 'materialId', b.material_id, 'name', mm.name, 'packQty', b.pack_qty, 'unit', mm.base_unit,
        'label', b.label, 'createdAt', b.created_at) order by mm.name)
      from cafe.material_barcodes b join cafe.materials mm on mm.material_id = b.material_id), '[]'::jsonb));
  elsif a = 'unlinkBarcode' then
    delete from cafe.material_barcodes where code = p ->> 'code';
    return jsonb_build_object('ok', true);
  elsif a = 'setMenuItem' then
    update cafe.menu_items set available = coalesce((p ->> 'available')::boolean, available)
    where lower(item) = lower(coalesce(p ->> 'item', ''));
    if not found then return cafe.err('Not on the menu'); end if;
    return jsonb_build_object('ok', true);
  elsif a = 'setSettings' then
    update cafe.settings set
      online_orders = coalesce((p ->> 'onlineOrders')::boolean, online_orders),
      shop_name = coalesce(nullif(left(btrim(p ->> 'shopName'), 60), ''), shop_name)
    where id = 1;
    return jsonb_build_object('ok', true);
  end if;
  return cafe.err('Unknown action "' || a || '"');
exception when others then
  return cafe.err(sqlerrm);
end $$;

/* ───────────── the API for staff, admin and teammates ───────────── */

create or replace function public.cafe_api(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  k cafe.api_keys; a text := coalesce(payload ->> 'action', '');
  h text := cafe.hash_key(payload ->> 'key'); lvl integer;
begin
  select * into k from cafe.api_keys where key_hash = h and active;
  if not found then return cafe.err('Missing or wrong API key'); end if;
  update cafe.api_keys set last_used = now() where key_hash = h and (last_used is null or last_used < now() - interval '1 minute');
  lvl := case k.scope when 'admin' then 3 when 'write' then 2 else 1 end;
  if a in ('createOrder','updateStatus','receive','barcode') and lvl < 2 then return cafe.err('This key is read-only'); end if;
  if a in ('inventory','moves','count','adjust','setMaterial','barcodes','unlinkBarcode','setMenuItem','setSettings') and lvl < 3 then
    return cafe.err('Only the admin key can do that');
  end if;
  return case
    when a = 'menu' then cafe.menu((payload ->> 'all')::boolean, (payload ->> 'recipes')::boolean)
    when a = 'orders' then cafe.list_orders((payload ->> 'after')::bigint, coalesce(payload ->> 'from', payload ->> 'date'),
         coalesce(payload ->> 'to', payload ->> 'date'), payload ->> 'status', (payload ->> 'limit')::integer, (payload ->> 'detail')::boolean)
    when a = 'order' then cafe.get_order(payload ->> 'id')
    when a = 'usage' then cafe.usage(coalesce(payload ->> 'from', payload ->> 'date'), coalesce(payload ->> 'to', payload ->> 'date'))
    when a = 'stock' then cafe.stock_json(payload ->> 'from', payload ->> 'to', false)
    when a = 'materials' then cafe.materials_json()
    when a = 'createOrder' then cafe.create_order(payload,
         case when payload ->> 'via' = 'website' then 'Counter' else 'API · ' || k.name end)
    when a = 'updateStatus' then cafe.update_status(payload ->> 'id', payload ->> 'status')
    when a = 'barcode' then cafe.barcode_json(payload ->> 'code')
    when a = 'receive' then cafe.receive(payload, 'Staff · ' || k.name)
    when lvl = 3 then cafe.admin_action(a, payload, 'Admin')
    else cafe.err('Unknown action "' || a || '"')
  end;
exception when others then
  return cafe.err(sqlerrm);
end $$;

/* ───────────── customers (no key) ───────────── */

create or replace function public.cafe_public(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  a text := coalesce(payload ->> 'action', ''); s cafe.settings; r jsonb; o cafe.orders;
  v_name text; v_phone text; v_token text; v_ref text;
begin
  select * into s from cafe.settings where id = 1;
  if a = 'menu' then
    return jsonb_build_object('ok', true, 'shop', s.shop_name, 'open', s.online_orders, 'orderTypes', to_jsonb(s.online_types),
      'items', coalesce((select jsonb_agg(jsonb_build_object('category', m.category, 'item', m.item) order by m.sort, m.category, m.item)
                         from cafe.menu_items m where m.available), '[]'::jsonb));
  end if;

  if a = 'placeOrder' then
    if not s.online_orders then return cafe.err('Online orders are paused right now. Please order at the counter.'); end if;
    v_name := btrim(coalesce(payload ->> 'customer', ''));
    if length(v_name) < 1 then return cafe.err('Please enter your name'); end if;
    if length(v_name) > 60 then return cafe.err('Name is too long'); end if;
    v_phone := left(btrim(regexp_replace(coalesce(payload ->> 'phone', ''), '[^0-9+() -]', '', 'g')), 25);
    v_ref := nullif(left(btrim(coalesce(payload ->> 'ref', '')), 100), '');
    if v_ref is null then return cafe.err('Missing order reference'); end if;
    if coalesce(payload ->> 'type', '') <> '' and not (payload ->> 'type' = any (s.online_types)) then
      return cafe.err('Choose ' || array_to_string(s.online_types, ' or '));
    end if;
    -- a retry of the same order returns it again
    select * into o from cafe.orders where client_ref = 'web-' || v_ref;
    if found then
      return jsonb_build_object('ok', true, 'duplicate', true, 'id', o.id, 'token', o.track_token, 'status', o.status, 'summary', o.summary);
    end if;
    -- simple flood guard for a public form
    if (select count(*) from cafe.orders where source = 'Online' and created_at > now() - interval '5 minutes') >= 40 then
      return cafe.err('We''re getting a lot of orders right now. Please try again in a few minutes.');
    end if;
    if jsonb_typeof(payload -> 'items') = 'array' and (select coalesce(sum(coalesce((x ->> 'qty')::numeric, 1)), 0) from jsonb_array_elements(payload -> 'items') x) > 50 then
      return cafe.err('That''s a big order. Please call or order at the counter.');
    end if;
    r := cafe.create_order(jsonb_build_object(
           'items', payload -> 'items', 'customer', v_name, 'type', coalesce(nullif(payload ->> 'type', ''), s.online_types[1]),
           'notes', left(coalesce(payload ->> 'notes', ''), 300), 'ref', 'web-' || v_ref), 'Online');
    if not coalesce((r ->> 'ok')::boolean, false) then return r; end if;
    v_token := encode(extensions.gen_random_bytes(12), 'hex');
    update cafe.orders set phone = v_phone, track_token = v_token where id = r -> 'order' ->> 'id';
    return jsonb_build_object('ok', true, 'id', r -> 'order' ->> 'id', 'token', v_token, 'status', 'New',
      'summary', r -> 'order' ->> 'summary', 'type', r -> 'order' ->> 'type');
  end if;

  if a = 'status' then
    select * into o from cafe.orders where id = upper(btrim(coalesce(payload ->> 'id', ''))) and track_token = payload ->> 'token';
    if not found then return cafe.err('Order not found'); end if;
    return jsonb_build_object('ok', true, 'id', o.id, 'status', o.status, 'summary', o.summary, 'type', o.order_type,
      'customer', o.customer, 'createdAt', o.created_at, 'updatedAt', o.updated_at);
  end if;

  return cafe.err('Unknown action');
exception when others then
  return cafe.err(sqlerrm);
end $$;

-- GET link for teammates: /rest/v1/rpc/cafe_stock?apikey=<publishable>&key=<read key>
create or replace function public.cafe_stock(key text, date_from text default null, date_to text default null)
returns jsonb language sql stable security definer set search_path = '' as $$
  select case when cafe.key_scope($1) is null then cafe.err('Missing or wrong API key') else cafe.stock_json($2, $3, false) end
$$;

-- Add a key: select cafe.add_key('ck_a_…', 'Owner', 'admin');   (scope read | write | admin)

revoke all on all functions in schema cafe from public, anon, authenticated;
revoke all on function public.cafe_api(jsonb) from public;
revoke all on function public.cafe_public(jsonb) from public;
revoke all on function public.cafe_stock(text, text, text) from public;
grant execute on function public.cafe_api(jsonb) to anon, authenticated;
grant execute on function public.cafe_public(jsonb) to anon, authenticated;
grant execute on function public.cafe_stock(text, text, text) to anon, authenticated;

notify pgrst, 'reload schema';
