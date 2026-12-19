-- HBCV · Buvette : caisse, stocks, comptabilité et Z de caisse
-- À coller dans Supabase > SQL Editor > New query, puis « Run ». Le script peut être relancé sans risque.
-- Nécessite les fonctions public.is_staff() / public.is_admin() et les tables profiles / passages (supabase-buvette.sql).

-- ─────────────────────────────────────────────────────────────── 1. Tables
create table if not exists public.buvette_categories (
  id bigint generated always as identity primary key,
  name text not null check (length(trim(name)) between 1 and 40),
  color text not null default '#e45424' check (color ~ '^#[0-9a-fA-F]{6}$'),
  sort_order int not null default 0,
  created_at timestamptz not null default now()
);

create table if not exists public.buvette_products (
  id bigint generated always as identity primary key,
  name text not null check (length(trim(name)) between 1 and 60),
  category_id bigint references public.buvette_categories(id) on delete set null,
  sale_price numeric(10,2) not null default 0 check (sale_price >= 0),
  cost_price numeric(10,2) not null default 0 check (cost_price >= 0),
  stock_quantity int not null default 0,
  alert_threshold int not null default 5 check (alert_threshold >= 0),
  icon text,
  image_url text,
  is_active boolean not null default true,
  is_bundle boolean not null default false,
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Composition des formules (ex. « Sandwich + boisson »)
create table if not exists public.buvette_bundle_items (
  bundle_id bigint not null references public.buvette_products(id) on delete cascade,
  product_id bigint not null references public.buvette_products(id) on delete cascade,
  quantity int not null default 1 check (quantity between 1 and 50),
  primary key (bundle_id, product_id),
  check (bundle_id <> product_id)
);

create table if not exists public.buvette_sessions (
  id bigint generated always as identity primary key,
  name text not null,
  status text not null default 'open' check (status in ('open','closed')),
  opened_at timestamptz not null default now(),
  closed_at timestamptz,
  opened_by uuid references public.profiles(id) on delete set null,
  closed_by uuid references public.profiles(id) on delete set null,
  starting_cash numeric(10,2) not null default 0 check (starting_cash >= 0),
  expected_cash numeric(10,2),
  counted_cash numeric(10,2),
  cash_difference numeric(10,2),
  cash_count jsonb,
  notes text
);
-- Une seule buvette ouverte à la fois
create unique index if not exists buvette_one_open_session on public.buvette_sessions (status) where status = 'open';

create table if not exists public.buvette_orders (
  id bigint generated always as identity primary key,
  session_id bigint not null references public.buvette_sessions(id) on delete restrict,
  order_number int not null,
  created_at timestamptz not null default now(),
  total_amount numeric(10,2) not null,
  total_cost numeric(10,2) not null,
  payment_method text not null check (payment_method in ('cash','card','lydia_sumup','tab_free')),
  amount_received numeric(10,2),
  change_given numeric(10,2),
  status text not null default 'completed' check (status in ('completed','cancelled')),
  cancelled_reason text,
  cancelled_at timestamptz,
  cancelled_by uuid references public.profiles(id) on delete set null,
  created_by uuid references public.profiles(id) on delete set null,
  client_ref uuid unique,
  card_no text,
  passage_id bigint,
  unique (session_id, order_number)
);
create index if not exists buvette_orders_created on public.buvette_orders (created_at);

create table if not exists public.buvette_order_items (
  id bigint generated always as identity primary key,
  order_id bigint not null references public.buvette_orders(id) on delete cascade,
  session_id bigint not null references public.buvette_sessions(id) on delete restrict,
  created_at timestamptz not null default now(),
  product_id bigint references public.buvette_products(id) on delete set null,
  product_name_snapshot text not null,
  category_name_snapshot text,
  quantity int not null check (quantity > 0),
  unit_sale_price_snapshot numeric(10,2) not null,
  unit_cost_price_snapshot numeric(10,2) not null
);
create index if not exists buvette_items_order on public.buvette_order_items (order_id);
create index if not exists buvette_items_session on public.buvette_order_items (session_id);
create index if not exists buvette_items_created on public.buvette_order_items (created_at);

create table if not exists public.buvette_stock_movements (
  id bigint generated always as identity primary key,
  product_id bigint references public.buvette_products(id) on delete set null,
  product_name text,
  session_id bigint references public.buvette_sessions(id) on delete set null,
  order_id bigint references public.buvette_orders(id) on delete set null,
  type text not null check (type in ('sale','restock','loss_expired','staff_consumption','inventory_adjustment','cancellation')),
  quantity_delta int not null,
  unit_cost numeric(10,2),
  reason text,
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists buvette_moves_created on public.buvette_stock_movements (created_at);
create index if not exists buvette_moves_product on public.buvette_stock_movements (product_id);

create table if not exists public.buvette_expenses (
  id bigint generated always as identity primary key,
  session_id bigint references public.buvette_sessions(id) on delete set null,
  date date not null default current_date,
  label text not null check (length(trim(label)) between 1 and 120),
  category text not null default 'stock' check (category in ('stock','equipment','other')),
  amount numeric(10,2) not null check (amount > 0),
  payment_source text not null default 'compte_club' check (payment_source in ('caisse','compte_club','avance_benevole')),
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists buvette_expenses_date on public.buvette_expenses (date);

-- ─────────────────────────────────────────────────────────────── 2. Sécurité (réservé au staff et aux admins)
alter table public.buvette_categories enable row level security;
alter table public.buvette_products enable row level security;
alter table public.buvette_bundle_items enable row level security;
alter table public.buvette_sessions enable row level security;
alter table public.buvette_orders enable row level security;
alter table public.buvette_order_items enable row level security;
alter table public.buvette_stock_movements enable row level security;
alter table public.buvette_expenses enable row level security;

do $$
declare t text;
begin
  -- Lecture staff partout
  foreach t in array array['buvette_categories','buvette_products','buvette_bundle_items','buvette_sessions',
                           'buvette_orders','buvette_order_items','buvette_stock_movements','buvette_expenses'] loop
    execute format('drop policy if exists "staff: lecture" on public.%I', t);
    execute format('create policy "staff: lecture" on public.%I for select using (public.is_staff())', t);
  end loop;
  -- Écriture directe staff : catalogue et dépenses uniquement (le reste passe par les fonctions ci-dessous)
  foreach t in array array['buvette_categories','buvette_products','buvette_bundle_items','buvette_expenses'] loop
    execute format('drop policy if exists "staff: ajout" on public.%I', t);
    execute format('create policy "staff: ajout" on public.%I for insert with check (public.is_staff())', t);
    execute format('drop policy if exists "staff: modif" on public.%I', t);
    execute format('create policy "staff: modif" on public.%I for update using (public.is_staff()) with check (public.is_staff())', t);
    execute format('drop policy if exists "staff: suppression" on public.%I', t);
    execute format('create policy "staff: suppression" on public.%I for delete using (public.is_staff())', t);
  end loop;
end $$;

-- Le stock ne se modifie que par des mouvements tracés : on bloque la modification directe de stock_quantity
create or replace function public.buvette_products_guard() returns trigger
language plpgsql as $$
begin
  if tg_op = 'UPDATE' and new.stock_quantity is distinct from old.stock_quantity
     and coalesce(current_setting('buvette.internal', true), '') <> 'on' then
    raise exception 'Le stock se modifie par un réapprovisionnement, une perte ou un inventaire';
  end if;
  if tg_op = 'INSERT' and new.stock_quantity <> 0
     and coalesce(current_setting('buvette.internal', true), '') <> 'on' then
    new.stock_quantity := 0;
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists buvette_products_guard on public.buvette_products;
create trigger buvette_products_guard before insert or update on public.buvette_products
  for each row execute function public.buvette_products_guard();

-- Dépense payée en espèces depuis une caisse fermée : interdit (le Z est verrouillé)
create or replace function public.buvette_expenses_guard() returns trigger
language plpgsql as $$
declare v_status text;
begin
  if tg_op in ('INSERT','UPDATE') then
    if new.session_id is not null then
      select status into v_status from public.buvette_sessions where id = new.session_id;
      if v_status = 'closed' and (tg_op = 'INSERT' or new.session_id is distinct from old.session_id
                                  or new.amount <> old.amount or new.payment_source <> old.payment_source) then
        raise exception 'Cette journée est clôturée : la dépense ne peut plus y être rattachée';
      end if;
    end if;
    if new.created_by is null then new.created_by := auth.uid(); end if;
    return new;
  end if;
  if old.session_id is not null and old.payment_source = 'caisse'
     and (select status from public.buvette_sessions where id = old.session_id) = 'closed' then
    raise exception 'Cette dépense fait partie d''une journée clôturée';
  end if;
  return old;
end $$;
drop trigger if exists buvette_expenses_guard on public.buvette_expenses;
create trigger buvette_expenses_guard before insert or update or delete on public.buvette_expenses
  for each row execute function public.buvette_expenses_guard();

-- ─────────────────────────────────────────────────────────────── 3. Fonctions
-- Ouvrir la buvette
create or replace function public.buvette_open_session(p_name text, p_starting_cash numeric)
returns public.buvette_sessions
language plpgsql security definer set search_path = public as $$
declare s public.buvette_sessions;
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  if exists (select 1 from buvette_sessions where status = 'open') then
    raise exception 'Une buvette est déjà ouverte';
  end if;
  if coalesce(p_starting_cash, 0) < 0 then raise exception 'Fond de caisse invalide'; end if;
  insert into buvette_sessions (name, starting_cash, opened_by)
  values (coalesce(nullif(trim(p_name), ''), 'Buvette du ' || to_char(now() at time zone 'Europe/Paris', 'DD/MM/YYYY')),
          round(coalesce(p_starting_cash, 0), 2), auth.uid())
  returning * into s;
  return s;
end $$;

-- Encaisser une vente (tout ou rien, protégé contre les doubles clics par p_client_ref)
create or replace function public.buvette_checkout(
  p_session bigint, p_items jsonb, p_payment text, p_amount_received numeric,
  p_client_ref uuid, p_card text default null, p_allow_out_of_stock boolean default true)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  s buvette_sessions;
  o buvette_orders;
  it record;
  comp record;
  v_total numeric(10,2) := 0;
  v_cost numeric(10,2) := 0;
  v_unit_cost numeric(10,2);
  v_num int;
  v_change numeric(10,2);
  v_received numeric(10,2);
  v_user uuid;
  v_passage bigint;
  v_card text := nullif(upper(trim(coalesce(p_card, ''))), '');
  v_low jsonb;
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  if p_client_ref is null then raise exception 'Référence de vente manquante'; end if;

  -- Double clic / renvoi réseau : on renvoie la vente déjà enregistrée
  select * into o from buvette_orders where client_ref = p_client_ref;
  if found then
    return jsonb_build_object('order_id', o.id, 'order_number', o.order_number, 'total', o.total_amount,
                              'change', o.change_given, 'duplicate', true, 'low', '[]'::jsonb);
  end if;

  select * into s from buvette_sessions where id = p_session for update;
  if not found or s.status <> 'open' then raise exception 'La buvette est fermée'; end if;
  if p_payment not in ('cash','card','lydia_sumup','tab_free') then raise exception 'Moyen de paiement inconnu'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'Panier vide'; end if;

  -- Lignes regroupées par produit, prix lus en base (jamais ceux du téléphone)
  create temporary table if not exists _cart (product_id bigint primary key, qty int, name text, cat text,
    price numeric(10,2), cost numeric(10,2), is_bundle boolean) on commit drop;
  truncate _cart;
  insert into _cart (product_id, qty)
  select (x->>'product_id')::bigint, sum((x->>'quantity')::int)
  from jsonb_array_elements(p_items) x group by 1;
  if exists (select 1 from _cart where qty is null or qty <= 0 or qty > 200) then raise exception 'Quantité invalide'; end if;

  update _cart c set name = p.name, cat = cat.name, price = p.sale_price, is_bundle = p.is_bundle,
    cost = case when p.is_bundle and p.cost_price = 0
                then coalesce((select sum(cp.cost_price * bi.quantity) from buvette_bundle_items bi
                               join buvette_products cp on cp.id = bi.product_id where bi.bundle_id = p.id), 0)
                else p.cost_price end
  from buvette_products p left join buvette_categories cat on cat.id = p.category_id
  where p.id = c.product_id and p.is_active;
  if exists (select 1 from _cart where name is null) then raise exception 'Produit indisponible, recharge la caisse'; end if;

  -- Besoins en stock (les formules déstockent leurs composants)
  create temporary table if not exists _need (product_id bigint primary key, qty int) on commit drop;
  truncate _need;
  insert into _need
  select pid, sum(q) from (
    select c.product_id pid, c.qty q from _cart c where not c.is_bundle
    union all
    select bi.product_id, c.qty * bi.quantity from _cart c join buvette_bundle_items bi on bi.bundle_id = c.product_id where c.is_bundle
  ) z group by pid;

  perform 1 from buvette_products where id in (select product_id from _need) order by id for update;
  if not coalesce(p_allow_out_of_stock, true) then
    for it in select p.name, p.stock_quantity, n.qty from _need n join buvette_products p on p.id = n.product_id
              where p.stock_quantity < n.qty loop
      raise exception 'Rupture de stock : % (reste %)', it.name, greatest(it.stock_quantity, 0);
    end loop;
  end if;

  select coalesce(sum(price * qty), 0), coalesce(sum(cost * qty), 0) into v_total, v_cost from _cart;

  if p_payment = 'cash' then
    v_received := round(coalesce(p_amount_received, v_total), 2);
    if v_received < v_total then raise exception 'Montant reçu insuffisant'; end if;
    v_change := v_received - v_total;
  else
    v_received := null; v_change := null;
  end if;

  -- Carte fidélité (les points = euros dépensés, comme à la buvette)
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
                                   quantity, unit_sale_price_snapshot, unit_cost_price_snapshot)
  select o.id, s.id, o.created_at, product_id, name, cat, qty, price, cost from _cart;

  perform set_config('buvette.internal', 'on', true);
  update buvette_products p set stock_quantity = p.stock_quantity - n.qty from _need n where p.id = n.product_id;
  perform set_config('buvette.internal', 'off', true);

  insert into buvette_stock_movements (product_id, product_name, session_id, order_id, type, quantity_delta, unit_cost, reason, created_by)
  select p.id, p.name, s.id, o.id, 'sale', -n.qty, p.cost_price, 'Vente n°' || o.order_number, auth.uid()
  from _need n join buvette_products p on p.id = n.product_id;

  select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'stock', p.stock_quantity)), '[]'::jsonb) into v_low
  from _need n join buvette_products p on p.id = n.product_id where p.stock_quantity <= p.alert_threshold;

  return jsonb_build_object('order_id', o.id, 'order_number', o.order_number, 'total', o.total_amount,
                            'change', o.change_given, 'duplicate', false, 'low', v_low);
end $$;

-- Annuler / rembourser une vente de la journée en cours (le stock est recrédité)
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
  select status into v_status from buvette_sessions where id = o.session_id;
  if v_status <> 'open' then raise exception 'La journée est clôturée : la vente ne peut plus être annulée'; end if;

  update buvette_orders set status = 'cancelled', cancelled_reason = trim(p_reason), cancelled_at = now(), cancelled_by = auth.uid()
  where id = o.id;

  perform set_config('buvette.internal', 'on', true);
  for m in select product_id, product_name, -quantity_delta as q, unit_cost from buvette_stock_movements
           where order_id = o.id and type = 'sale' and product_id is not null loop
    update buvette_products set stock_quantity = stock_quantity + m.q where id = m.product_id;
    insert into buvette_stock_movements (product_id, product_name, session_id, order_id, type, quantity_delta, unit_cost, reason, created_by)
    values (m.product_id, m.product_name, o.session_id, o.id, 'cancellation', m.q, m.unit_cost,
            'Annulation vente n°' || o.order_number || ' : ' || trim(p_reason), auth.uid());
  end loop;
  perform set_config('buvette.internal', 'off', true);

  -- Points fidélité retirés
  if o.passage_id is not null then
    select amount into v_amount from passages where id = o.passage_id;
    if found then
      update profiles pr set total = greatest(0, pr.total - v_amount)
      where pr.id = (select user_id from passages where id = o.passage_id);
      delete from passages where id = o.passage_id;
    end if;
  end if;
end $$;

-- Réappro, perte, conso interne ou inventaire
create or replace function public.buvette_stock_move(
  p_product bigint, p_type text, p_quantity int, p_unit_cost numeric default null, p_reason text default null,
  p_record_expense boolean default false, p_payment_source text default 'compte_club')
returns public.buvette_products
language plpgsql security definer set search_path = public as $$
declare p buvette_products; v_delta int; v_session bigint; v_cost numeric(10,2); v_label text;
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  select * into p from buvette_products where id = p_product for update;
  if not found then raise exception 'Produit introuvable'; end if;
  if p.is_bundle then raise exception 'Une formule n''a pas de stock propre : agis sur ses composants'; end if;
  if p_type not in ('restock','loss_expired','staff_consumption','inventory_adjustment') then raise exception 'Mouvement inconnu'; end if;
  if p_quantity is null or p_quantity < 0 or p_quantity > 100000 then raise exception 'Quantité invalide'; end if;
  select id into v_session from buvette_sessions where status = 'open';

  if p_type = 'restock' then
    if p_quantity = 0 then raise exception 'Quantité invalide'; end if;
    v_delta := p_quantity;
    v_cost := round(coalesce(p_unit_cost, p.cost_price), 2);
    if v_cost < 0 then raise exception 'Prix d''achat invalide'; end if;
  elsif p_type = 'inventory_adjustment' then
    v_delta := p_quantity - p.stock_quantity;     -- p_quantity = quantité réellement comptée
    v_cost := p.cost_price;
    if v_delta = 0 then return p; end if;
  else
    if p_quantity = 0 then raise exception 'Quantité invalide'; end if;
    if length(trim(coalesce(p_reason, ''))) < 2 then raise exception 'Le motif est obligatoire'; end if;
    v_delta := -p_quantity;
    v_cost := p.cost_price;
  end if;

  perform set_config('buvette.internal', 'on', true);
  update buvette_products set stock_quantity = stock_quantity + v_delta,
    cost_price = case when p_type = 'restock' and p_unit_cost is not null then v_cost else cost_price end
  where id = p.id returning * into p;
  perform set_config('buvette.internal', 'off', true);

  insert into buvette_stock_movements (product_id, product_name, session_id, type, quantity_delta, unit_cost, reason, created_by)
  values (p.id, p.name, v_session, p_type, v_delta, v_cost, nullif(trim(coalesce(p_reason, '')), ''), auth.uid());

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

-- Clôturer la journée : calcule l'attendu, l'écart et verrouille
create or replace function public.buvette_close_session(p_session bigint, p_counted_cash numeric, p_notes text default null,
                                                        p_cash_count jsonb default null)
returns public.buvette_sessions
language plpgsql security definer set search_path = public as $$
declare s buvette_sessions; v_cash numeric(10,2); v_exp numeric(10,2);
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  select * into s from buvette_sessions where id = p_session for update;
  if not found then raise exception 'Journée introuvable'; end if;
  if s.status <> 'open' then raise exception 'Journée déjà clôturée'; end if;
  if p_counted_cash is null or p_counted_cash < 0 then raise exception 'Saisis les espèces comptées'; end if;
  select coalesce(sum(total_amount), 0) into v_cash from buvette_orders
   where session_id = s.id and status = 'completed' and payment_method = 'cash';
  select coalesce(sum(amount), 0) into v_exp from buvette_expenses where session_id = s.id and payment_source = 'caisse';
  update buvette_sessions set status = 'closed', closed_at = now(), closed_by = auth.uid(),
    expected_cash = s.starting_cash + v_cash - v_exp,
    counted_cash = round(p_counted_cash, 2),
    cash_difference = round(p_counted_cash, 2) - (s.starting_cash + v_cash - v_exp),
    notes = nullif(trim(coalesce(p_notes, '')), ''),
    cash_count = p_cash_count
  where id = s.id returning * into s;
  return s;
end $$;

-- Catalogue d'exemple (seulement si le catalogue est vide)
create or replace function public.buvette_seed_demo()
returns int
language plpgsql security definer set search_path = public as $$
declare c_frais bigint; c_chaud bigint; c_biere bigint; c_sale bigint; c_sucre bigint; c_menu bigint;
        p_sand bigint; p_hot bigint; p_soda bigint; p_eau bigint; n int;
begin
  if not public.is_staff() then raise exception 'Réservé aux bénévoles'; end if;
  if exists (select 1 from buvette_products) then raise exception 'Le catalogue n''est pas vide'; end if;
  perform set_config('buvette.internal', 'on', true);
  insert into buvette_categories (name, color, sort_order) values ('Boissons fraîches', '#2f8fd8', 1) returning id into c_frais;
  insert into buvette_categories (name, color, sort_order) values ('Boissons chaudes', '#a0663a', 2) returning id into c_chaud;
  insert into buvette_categories (name, color, sort_order) values ('Bières', '#e0a31b', 3) returning id into c_biere;
  insert into buvette_categories (name, color, sort_order) values ('Snacks salés', '#d9472b', 4) returning id into c_sale;
  insert into buvette_categories (name, color, sort_order) values ('Sucré', '#c2508f', 5) returning id into c_sucre;
  insert into buvette_categories (name, color, sort_order) values ('Formules', '#3aa76d', 6) returning id into c_menu;

  insert into buvette_products (name, category_id, sale_price, cost_price, stock_quantity, alert_threshold, icon, sort_order) values
    ('Eau 50 cl', c_frais, 1.00, 0.25, 48, 12, '💧', 1),
    ('Coca-Cola 33 cl', c_frais, 1.50, 0.55, 48, 12, '🥤', 2),
    ('Ice Tea 33 cl', c_frais, 1.50, 0.50, 24, 8, '🧃', 3),
    ('Jus d''orange 25 cl', c_frais, 1.50, 0.45, 24, 8, '🍊', 4),
    ('Café', c_chaud, 1.00, 0.20, 150, 30, '☕', 1),
    ('Thé', c_chaud, 1.00, 0.15, 50, 10, '🍵', 2),
    ('Chocolat chaud', c_chaud, 1.50, 0.35, 40, 10, '🍫', 3),
    ('Bière pression 25 cl', c_biere, 2.50, 0.70, 120, 30, '🍺', 1),
    ('Bière sans alcool', c_biere, 2.50, 0.80, 24, 6, '🍻', 2),
    ('Sandwich jambon-beurre', c_sale, 3.00, 1.10, 30, 8, '🥖', 1),
    ('Hot-dog', c_sale, 2.50, 0.80, 40, 10, '🌭', 2),
    ('Chips', c_sale, 1.00, 0.30, 40, 10, '🥔', 3),
    ('Crêpe sucre', c_sucre, 1.50, 0.25, 40, 10, '🥞', 1),
    ('Crêpe Nutella', c_sucre, 2.00, 0.45, 40, 10, '🍫', 2),
    ('Part de gâteau', c_sucre, 1.50, 0.40, 20, 5, '🍰', 3),
    ('Barre chocolatée', c_sucre, 1.00, 0.40, 30, 8, '🍬', 4);
  insert into buvette_stock_movements (product_id, product_name, type, quantity_delta, unit_cost, reason, created_by)
  select id, name, 'inventory_adjustment', stock_quantity, cost_price, 'Stock de départ (catalogue d''exemple)', auth.uid()
  from buvette_products where stock_quantity <> 0;

  select id into p_sand from buvette_products where name = 'Sandwich jambon-beurre';
  select id into p_hot from buvette_products where name = 'Hot-dog';
  select id into p_soda from buvette_products where name = 'Coca-Cola 33 cl';
  select id into p_eau from buvette_products where name = 'Eau 50 cl';
  insert into buvette_products (name, category_id, sale_price, cost_price, is_bundle, icon, sort_order)
  values ('Formule sandwich + boisson', c_menu, 4.00, 0, true, '🥪', 1) returning id into n;
  insert into buvette_bundle_items values (n, p_sand, 1), (n, p_soda, 1);
  insert into buvette_products (name, category_id, sale_price, cost_price, is_bundle, icon, sort_order)
  values ('Formule hot-dog + eau', c_menu, 3.00, 0, true, '🌭', 2) returning id into n;
  insert into buvette_bundle_items values (n, p_hot, 1), (n, p_eau, 1);
  perform set_config('buvette.internal', 'off', true);
  select count(*) into n from buvette_products;
  return n;
end $$;

-- Droits d'exécution : utilisateurs connectés uniquement (chaque fonction vérifie en plus le rôle staff)
revoke all on function public.buvette_open_session(text, numeric) from public, anon;
revoke all on function public.buvette_checkout(bigint, jsonb, text, numeric, uuid, text, boolean) from public, anon;
revoke all on function public.buvette_cancel_order(bigint, text) from public, anon;
revoke all on function public.buvette_stock_move(bigint, text, int, numeric, text, boolean, text) from public, anon;
revoke all on function public.buvette_close_session(bigint, numeric, text, jsonb) from public, anon;
revoke all on function public.buvette_seed_demo() from public, anon;
grant execute on function public.buvette_open_session(text, numeric) to authenticated;
grant execute on function public.buvette_checkout(bigint, jsonb, text, numeric, uuid, text, boolean) to authenticated;
grant execute on function public.buvette_cancel_order(bigint, text) to authenticated;
grant execute on function public.buvette_stock_move(bigint, text, int, numeric, text, boolean, text) to authenticated;
grant execute on function public.buvette_close_session(bigint, numeric, text, jsonb) to authenticated;
grant execute on function public.buvette_seed_demo() to authenticated;
