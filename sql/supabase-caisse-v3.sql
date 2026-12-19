-- HBCV · Buvette v3 : ardoise (« achat à payer » plus tard, au nom de la personne)
-- À lancer après supabase-caisse-v2.sql. Peut être relancé sans risque.

alter table public.buvette_orders drop constraint if exists buvette_orders_payment_method_check;
alter table public.buvette_orders add constraint buvette_orders_payment_method_check
  check (payment_method in ('cash','card','lydia_sumup','tab_free','tab_later'));
alter table public.buvette_orders add column if not exists tab_name text;
alter table public.buvette_orders add column if not exists settled_at timestamptz;
alter table public.buvette_orders add column if not exists settled_method text
  check (settled_method is null or settled_method in ('cash','card','lydia_sumup','transfer'));
alter table public.buvette_orders add column if not exists settled_session_id bigint references public.buvette_sessions(id) on delete set null;
alter table public.buvette_orders add column if not exists settled_by uuid references public.profiles(id) on delete set null;
create index if not exists buvette_orders_open_tabs on public.buvette_orders (tab_name) where payment_method = 'tab_later' and settled_at is null;

-- Encaisser (v3) : + p_tab_name pour l'ardoise
drop function if exists public.buvette_checkout(bigint, jsonb, text, numeric, uuid, text, boolean);
drop function if exists public.buvette_checkout(bigint, jsonb, text, numeric, uuid, text, boolean, text);
create or replace function public.buvette_checkout(
  p_session bigint, p_items jsonb, p_payment text, p_amount_received numeric,
  p_client_ref uuid, p_card text default null, p_allow_out_of_stock boolean default true, p_tab_name text default null)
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
  v_tab text := nullif(regexp_replace(trim(coalesce(p_tab_name, '')), '\s+', ' ', 'g'), '');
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
  if p_payment not in ('cash','card','lydia_sumup','tab_free','tab_later') then raise exception 'Moyen de paiement inconnu'; end if;
  if p_payment = 'tab_later' and (v_tab is null or length(v_tab) < 2) then raise exception 'Indique le nom de la personne pour l''ardoise'; end if;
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
        if p.cost_price = 0 then
          select coalesce(sum(cp.cost_price * bi.quantity), 0) into v_lcost
          from buvette_bundle_items bi join buvette_products cp on cp.id = bi.product_id
          where bi.bundle_id = p.id and bi.choice_group is null;
        end if;
        insert into _need select bi.product_id, bi.quantity * q from buvette_bundle_items bi
          where bi.bundle_id = p.id and bi.choice_group is null
          on conflict (product_id) do update set qty = _need.qty + excluded.qty;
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
                              change_given, created_by, client_ref, card_no, passage_id, tab_name)
  values (s.id, v_num, v_total, v_cost, p_payment, v_received, v_change, auth.uid(), p_client_ref,
          case when v_passage is not null then v_card end, v_passage, case when p_payment = 'tab_later' then v_tab end)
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
revoke all on function public.buvette_checkout(bigint, jsonb, text, numeric, uuid, text, boolean, text) from public, anon;
grant execute on function public.buvette_checkout(bigint, jsonb, text, numeric, uuid, text, boolean, text) to authenticated;

-- Régler une ou plusieurs ardoises (espèces : seulement pendant une buvette ouverte, l'argent va dans la caisse du jour)
create or replace function public.buvette_settle_tab(p_orders bigint[], p_method text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_session bigint; n int; v_sum numeric(10,2);
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  if p_method not in ('cash','card','lydia_sumup','transfer') then raise exception 'Moyen de paiement inconnu'; end if;
  if coalesce(array_length(p_orders, 1), 0) = 0 then raise exception 'Aucune ardoise sélectionnée'; end if;
  select id into v_session from buvette_sessions where status = 'open';
  if p_method = 'cash' and v_session is null then raise exception 'Ouvre la buvette pour encaisser en espèces'; end if;
  perform 1 from buvette_orders where id = any(p_orders) for update;
  if exists (select 1 from buvette_orders where id = any(p_orders)
             and (payment_method <> 'tab_later' or status <> 'completed' or settled_at is not null)) then
    raise exception 'Une des ardoises est déjà réglée ou annulée';
  end if;
  update buvette_orders set settled_at = now(), settled_method = p_method, settled_session_id = v_session, settled_by = auth.uid()
  where id = any(p_orders);
  get diagnostics n = row_count;
  select coalesce(sum(total_amount), 0) into v_sum from buvette_orders where id = any(p_orders);
  return jsonb_build_object('count', n, 'total', v_sum);
end $$;
revoke all on function public.buvette_settle_tab(bigint[], text) from public, anon;
grant execute on function public.buvette_settle_tab(bigint[], text) to authenticated;

-- Annulation : pas pour une ardoise déjà réglée
create or replace function public.buvette_cancel_order(p_order bigint, p_reason text)
returns void
language plpgsql security definer set search_path = public as $$
declare o buvette_orders; v_status text; m record; v_amount numeric;
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  if length(trim(coalesce(p_reason, ''))) < 2 then raise exception 'Indique un motif'; end if;
  select * into o from buvette_orders where id = p_order for update;
  if not found then raise exception 'Vente introuvable'; end if;
  if o.status = 'cancelled' then raise exception 'Vente déjà annulée'; end if;
  if o.settled_at is not null then raise exception 'Cette ardoise est déjà réglée : elle ne peut plus être annulée'; end if;
  select status into v_status from buvette_sessions where id = o.session_id;
  if v_status <> 'open' then raise exception 'La journée est clôturée : la vente ne peut plus être annulée'; end if;

  update buvette_orders set status = 'cancelled', cancelled_reason = trim(p_reason), cancelled_at = now(), cancelled_by = auth.uid()
  where id = o.id;

  perform set_config('buvette.internal', 'on', true);
  for m in select product_id, product_name, -quantity_delta as q, unit_cost from buvette_stock_movements
           where order_id = o.id and type = 'sale' and product_id is not null loop
    update buvette_products set stock_quantity = stock_quantity + m.q where id = m.product_id and track_stock;
    insert into buvette_stock_movements (product_id, product_name, session_id, order_id, type, quantity_delta, unit_cost, reason, created_by)
    values (m.product_id, m.product_name, o.session_id, o.id, 'cancellation', m.q, m.unit_cost,
            'Annulation vente n°' || o.order_number || ' : ' || trim(p_reason), auth.uid());
  end loop;
  perform set_config('buvette.internal', 'off', true);

  if o.passage_id is not null then
    select amount into v_amount from passages where id = o.passage_id;
    if found then
      update profiles pr set total = greatest(0, pr.total - v_amount)
      where pr.id = (select user_id from passages where id = o.passage_id);
      delete from passages where id = o.passage_id;
    end if;
  end if;
end $$;

-- Clôture : les ardoises réglées en espèces pendant la journée entrent dans les espèces attendues
create or replace function public.buvette_close_session(p_session bigint, p_counted_cash numeric, p_notes text default null,
                                                        p_cash_count jsonb default null)
returns public.buvette_sessions
language plpgsql security definer set search_path = public as $$
declare s buvette_sessions; v_cash numeric(10,2); v_exp numeric(10,2); v_tabs numeric(10,2);
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  select * into s from buvette_sessions where id = p_session for update;
  if not found then raise exception 'Journée introuvable'; end if;
  if s.status <> 'open' then raise exception 'Journée déjà clôturée'; end if;
  if p_counted_cash is null or p_counted_cash < 0 then raise exception 'Saisis les espèces comptées'; end if;
  select coalesce(sum(total_amount), 0) into v_cash from buvette_orders
   where session_id = s.id and status = 'completed' and payment_method = 'cash';
  select coalesce(sum(total_amount), 0) into v_tabs from buvette_orders
   where settled_session_id = s.id and settled_method = 'cash' and status = 'completed';
  select coalesce(sum(amount), 0) into v_exp from buvette_expenses where session_id = s.id and payment_source = 'caisse';
  update buvette_sessions set status = 'closed', closed_at = now(), closed_by = auth.uid(),
    expected_cash = s.starting_cash + v_cash + v_tabs - v_exp,
    counted_cash = round(p_counted_cash, 2),
    cash_difference = round(p_counted_cash, 2) - (s.starting_cash + v_cash + v_tabs - v_exp),
    notes = nullif(trim(coalesce(p_notes, '')), ''),
    cash_count = p_cash_count
  where id = s.id returning * into s;
  return s;
end $$;
