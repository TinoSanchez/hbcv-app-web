-- HBCV · Buvette v2 : formules avec choix de la boisson, dons à prix libre, stock suivi ou non, cartes d'événement
-- À lancer après supabase-caisse.sql. Peut être relancé sans risque.

alter table public.buvette_products add column if not exists track_stock boolean not null default true;
alter table public.buvette_products add column if not exists open_price boolean not null default false;
-- Formules : une ligne par composant fixe ; les lignes d'un même choice_group sont des options (une seule choisie)
alter table public.buvette_bundle_items add column if not exists choice_group text;
alter table public.buvette_bundle_items add column if not exists price_delta numeric(10,2) not null default 0;
alter table public.buvette_order_items add column if not exists variant_snapshot text;

-- Cartes (une par type d'événement) : liste des produits proposés
create table if not exists public.buvette_menus (
  id bigint generated always as identity primary key,
  name text not null check (length(trim(name)) between 1 and 60),
  product_ids bigint[] not null default '{}',
  sort_order int not null default 0,
  created_at timestamptz not null default now()
);
alter table public.buvette_menus enable row level security;
drop policy if exists "staff: lecture" on public.buvette_menus;
create policy "staff: lecture" on public.buvette_menus for select using (public.is_staff());
drop policy if exists "staff: ajout" on public.buvette_menus;
create policy "staff: ajout" on public.buvette_menus for insert with check (public.is_staff());
drop policy if exists "staff: modif" on public.buvette_menus;
create policy "staff: modif" on public.buvette_menus for update using (public.is_staff()) with check (public.is_staff());
drop policy if exists "staff: suppression" on public.buvette_menus;
create policy "staff: suppression" on public.buvette_menus for delete using (public.is_staff());

-- Appliquer une carte : active ses produits (et les composants de ses formules), désactive les autres
create or replace function public.buvette_apply_menu(p_menu bigint)
returns int
language plpgsql security definer set search_path = public as $$
declare m buvette_menus; n int;
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  select * into m from buvette_menus where id = p_menu;
  if not found then raise exception 'Carte introuvable'; end if;
  update buvette_products set is_active = (id = any(m.product_ids));
  select count(*) into n from buvette_products where is_active;
  return n;
end $$;
revoke all on function public.buvette_apply_menu(bigint) from public, anon;
grant execute on function public.buvette_apply_menu(bigint) to authenticated;

-- Encaisser (v2) : lignes { product_id, quantity, choices: {groupe: product_id}, price (prix libre) }
drop function if exists public.buvette_checkout(bigint, jsonb, text, numeric, uuid, text, boolean);
create or replace function public.buvette_checkout(
  p_session bigint, p_items jsonb, p_payment text, p_amount_received numeric,
  p_client_ref uuid, p_card text default null, p_allow_out_of_stock boolean default true)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  s buvette_sessions;
  o buvette_orders;
  it record;
  g record;
  v_total numeric(10,2) := 0;
  v_cost numeric(10,2) := 0;
  v_num int;
  v_change numeric(10,2);
  v_received numeric(10,2);
  v_user uuid;
  v_passage bigint;
  v_card text := nullif(upper(trim(coalesce(p_card, ''))), '');
  v_low jsonb;
  v_pick bigint;
  v_opt record;
  v_variant text;
  v_price numeric(10,2);
  v_lcost numeric(10,2);
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  if p_client_ref is null then raise exception 'Référence de vente manquante'; end if;

  select * into o from buvette_orders where client_ref = p_client_ref;
  if found then
    return jsonb_build_object('order_id', o.id, 'order_number', o.order_number, 'total', o.total_amount,
                              'change', o.change_given, 'duplicate', true, 'low', '[]'::jsonb);
  end if;

  select * into s from buvette_sessions where id = p_session for update;
  if not found or s.status <> 'open' then raise exception 'La buvette est fermée'; end if;
  if p_payment not in ('cash','card','lydia_sumup','tab_free') then raise exception 'Moyen de paiement inconnu'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'Panier vide'; end if;

  create temporary table if not exists _lines (line_no serial primary key, product_id bigint, qty int, name text, cat text,
    variant text, price numeric(10,2), cost numeric(10,2), is_bundle boolean, choices jsonb) on commit drop;
  truncate _lines;
  create temporary table if not exists _need (product_id bigint primary key, qty int) on commit drop;
  truncate _need;

  for it in select x from jsonb_array_elements(p_items) x loop
    declare p buvette_products; q int := (it.x->>'quantity')::int; begin
      select * into p from buvette_products where id = (it.x->>'product_id')::bigint;
      if not found or not p.is_active then raise exception 'Produit indisponible, recharge la caisse'; end if;
      if q is null or q <= 0 or q > 200 then raise exception 'Quantité invalide'; end if;
      v_variant := null; v_price := p.sale_price; v_lcost := p.cost_price;
      if p.open_price then
        v_price := round((it.x->>'price')::numeric, 2);
        if v_price is null or v_price <= 0 or v_price > 500 then raise exception 'Montant libre invalide pour %', p.name; end if;
        v_lcost := 0;
      end if;
      if p.is_bundle then
        -- composants fixes
        if p.cost_price = 0 then
          select coalesce(sum(cp.cost_price * bi.quantity), 0) into v_lcost
          from buvette_bundle_items bi join buvette_products cp on cp.id = bi.product_id
          where bi.bundle_id = p.id and bi.choice_group is null;
        end if;
        insert into _need select bi.product_id, bi.quantity * q from buvette_bundle_items bi
          where bi.bundle_id = p.id and bi.choice_group is null
          on conflict (product_id) do update set qty = _need.qty + excluded.qty;
        -- un choix par groupe
        for g in select distinct choice_group from buvette_bundle_items where bundle_id = p.id and choice_group is not null order by 1 loop
          v_pick := nullif(it.x->'choices'->>g.choice_group, '')::bigint;
          if v_pick is null then raise exception 'Choisis : % pour %', g.choice_group, p.name; end if;
          select bi.*, cp.name as cname, cp.cost_price as ccost into v_opt from buvette_bundle_items bi join buvette_products cp on cp.id = bi.product_id
            where bi.bundle_id = p.id and bi.choice_group = g.choice_group and bi.product_id = v_pick;
          if not found then raise exception 'Choix invalide pour %', p.name; end if;
          v_price := v_price + v_opt.price_delta;
          if p.cost_price = 0 then v_lcost := v_lcost + v_opt.ccost * v_opt.quantity; end if;
          v_variant := coalesce(v_variant || ' · ', '') || v_opt.cname;
          insert into _need values (v_pick, v_opt.quantity * q)
            on conflict (product_id) do update set qty = _need.qty + excluded.qty;
        end loop;
      else
        insert into _need values (p.id, q) on conflict (product_id) do update set qty = _need.qty + excluded.qty;
      end if;
      insert into _lines (product_id, qty, name, cat, variant, price, cost, is_bundle, choices)
      values (p.id, q, p.name, (select name from buvette_categories where id = p.category_id), v_variant, v_price, v_lcost, p.is_bundle, it.x->'choices');
    end;
  end loop;

  perform 1 from buvette_products where id in (select product_id from _need) order by id for update;
  if not coalesce(p_allow_out_of_stock, true) then
    for it in select p.name, p.stock_quantity, n.qty from _need n join buvette_products p on p.id = n.product_id
              where p.track_stock and p.stock_quantity < n.qty loop
      raise exception 'Rupture de stock : % (reste %)', it.name, greatest(it.stock_quantity, 0);
    end loop;
  end if;

  select coalesce(sum(price * qty), 0), coalesce(sum(cost * qty), 0) into v_total, v_cost from _lines;

  if p_payment = 'cash' then
    v_received := round(coalesce(p_amount_received, v_total), 2);
    if v_received < v_total then raise exception 'Montant reçu insuffisant'; end if;
    v_change := v_received - v_total;
  else
    v_received := null; v_change := null;
  end if;

  if v_card is not null and p_payment <> 'tab_free' then
    select id into v_user from profiles where card_no = v_card;
    if v_user is null then raise exception 'Carte fidélité inconnue : %', v_card; end if;
    if v_total > 0 then
      insert into passages (user_id, amount, label, staff_id)
      values (v_user, least(v_total, 499.99), 'Buvette · ' || s.name, auth.uid()) returning id into v_passage;
      update profiles set total = total + least(v_total, 499.99) where id = v_user;
    end if;
  end if;

  select coalesce(max(order_number), 0) + 1 into v_num from buvette_orders where session_id = s.id;
  insert into buvette_orders (session_id, order_number, total_amount, total_cost, payment_method, amount_received,
                              change_given, created_by, client_ref, card_no, passage_id)
  values (s.id, v_num, v_total, v_cost, p_payment, v_received, v_change, auth.uid(), p_client_ref,
          case when v_passage is not null then v_card end, v_passage)
  returning * into o;

  insert into buvette_order_items (order_id, session_id, created_at, product_id, product_name_snapshot, category_name_snapshot,
                                   variant_snapshot, quantity, unit_sale_price_snapshot, unit_cost_price_snapshot)
  select o.id, s.id, o.created_at, product_id, name, cat, variant, qty, price, cost from _lines order by line_no;

  perform set_config('buvette.internal', 'on', true);
  update buvette_products p set stock_quantity = p.stock_quantity - n.qty from _need n where p.id = n.product_id and p.track_stock;
  perform set_config('buvette.internal', 'off', true);

  insert into buvette_stock_movements (product_id, product_name, session_id, order_id, type, quantity_delta, unit_cost, reason, created_by)
  select p.id, p.name, s.id, o.id, 'sale', -n.qty, p.cost_price, 'Vente n°' || o.order_number, auth.uid()
  from _need n join buvette_products p on p.id = n.product_id where p.track_stock;

  select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'stock', p.stock_quantity)), '[]'::jsonb) into v_low
  from _need n join buvette_products p on p.id = n.product_id where p.track_stock and p.stock_quantity <= p.alert_threshold;

  return jsonb_build_object('order_id', o.id, 'order_number', o.order_number, 'total', o.total_amount,
                            'change', o.change_given, 'duplicate', false, 'low', v_low);
end $$;
revoke all on function public.buvette_checkout(bigint, jsonb, text, numeric, uuid, text, boolean) from public, anon;
grant execute on function public.buvette_checkout(bigint, jsonb, text, numeric, uuid, text, boolean) to authenticated;

-- Mouvements de stock (v2) : le premier réappro ou inventaire active le suivi du stock du produit
create or replace function public.buvette_stock_move(
  p_product bigint, p_type text, p_quantity int, p_unit_cost numeric default null, p_reason text default null,
  p_record_expense boolean default false, p_payment_source text default 'compte_club')
returns public.buvette_products
language plpgsql security definer set search_path = public as $$
declare p buvette_products; v_delta int; v_session bigint; v_cost numeric(10,2); v_label text; v_base int;
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  select * into p from buvette_products where id = p_product for update;
  if not found then raise exception 'Produit introuvable'; end if;
  if p.is_bundle then raise exception 'Une formule n''a pas de stock propre : agis sur ses composants'; end if;
  if p.open_price then raise exception 'Ce produit n''a pas de stock'; end if;
  if p_type not in ('restock','loss_expired','staff_consumption','inventory_adjustment') then raise exception 'Mouvement inconnu'; end if;
  if p_quantity is null or p_quantity < 0 or p_quantity > 100000 then raise exception 'Quantité invalide'; end if;
  select id into v_session from buvette_sessions where status = 'open';
  -- stock non suivi jusque-là : on part de zéro
  v_base := case when p.track_stock then p.stock_quantity else 0 end;

  if p_type = 'restock' then
    if p_quantity = 0 then raise exception 'Quantité invalide'; end if;
    v_delta := p_quantity;
    v_cost := round(coalesce(p_unit_cost, p.cost_price), 2);
    if v_cost < 0 then raise exception 'Prix d''achat invalide'; end if;
  elsif p_type = 'inventory_adjustment' then
    v_delta := p_quantity - v_base;
    v_cost := p.cost_price;
  else
    if p_quantity = 0 then raise exception 'Quantité invalide'; end if;
    if length(trim(coalesce(p_reason, ''))) < 2 then raise exception 'Le motif est obligatoire'; end if;
    v_delta := -p_quantity;
    v_cost := p.cost_price;
  end if;

  perform set_config('buvette.internal', 'on', true);
  update buvette_products set stock_quantity = v_base + v_delta, track_stock = true,
    cost_price = case when p_type = 'restock' and p_unit_cost is not null then v_cost else cost_price end
  where id = p.id returning * into p;
  perform set_config('buvette.internal', 'off', true);

  if v_delta <> 0 then
    insert into buvette_stock_movements (product_id, product_name, session_id, type, quantity_delta, unit_cost, reason, created_by)
    values (p.id, p.name, v_session, p_type, v_delta, v_cost, nullif(trim(coalesce(p_reason, '')), ''), auth.uid());
  end if;

  if p_type = 'restock' and coalesce(p_record_expense, false) and v_cost * p_quantity > 0 then
    if p_payment_source not in ('caisse','compte_club','avance_benevole') then raise exception 'Source de paiement inconnue'; end if;
    if p_payment_source = 'caisse' and v_session is null then raise exception 'Aucune buvette ouverte pour payer depuis la caisse'; end if;
    v_label := 'Réappro ' || p.name || ' ×' || p_quantity;
    insert into buvette_expenses (session_id, label, category, amount, payment_source, created_by)
    values (case when p_payment_source = 'caisse' then v_session end, v_label, 'stock', round(v_cost * p_quantity, 2),
            p_payment_source, auth.uid());
  end if;
  return p;
end $$;

-- Arrêter de suivre le stock d'un produit (ex. bonbons au poids)
create or replace function public.buvette_untrack(p_product bigint)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  perform set_config('buvette.internal', 'on', true);
  update buvette_products set track_stock = false, stock_quantity = 0 where id = p_product;
  perform set_config('buvette.internal', 'off', true);
end $$;
revoke all on function public.buvette_untrack(bigint) from public, anon;
grant execute on function public.buvette_untrack(bigint) to authenticated;
