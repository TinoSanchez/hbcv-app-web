-- HBCV · Buvette : catalogue réel du club (d'après les feuilles de buvette papier) + cartes d'événement
-- Ne fait rien si le catalogue contient déjà des produits.
do $$
declare
  c_frais bigint; c_biere bigint; c_chaud bigint; c_crepe bigint; c_sale bigint; c_sucre bigint; c_form bigint; c_don bigint;
  id_ bigint; f bigint;
begin
  if exists (select 1 from public.buvette_products) then
    raise notice 'Catalogue déjà rempli : rien à faire';
    return;
  end if;

  insert into public.buvette_categories (name, color, sort_order) values ('Boissons', '#2f8fd8', 1) returning id into c_frais;
  insert into public.buvette_categories (name, color, sort_order) values ('Bières', '#e0a31b', 2) returning id into c_biere;
  insert into public.buvette_categories (name, color, sort_order) values ('Boissons chaudes', '#a0663a', 3) returning id into c_chaud;
  insert into public.buvette_categories (name, color, sort_order) values ('Crêpes', '#c2508f', 4) returning id into c_crepe;
  insert into public.buvette_categories (name, color, sort_order) values ('Salé', '#d9472b', 5) returning id into c_sale;
  insert into public.buvette_categories (name, color, sort_order) values ('Sucré & snacks', '#7b61ff', 6) returning id into c_sucre;
  insert into public.buvette_categories (name, color, sort_order) values ('Formules', '#3aa76d', 7) returning id into c_form;
  insert into public.buvette_categories (name, color, sort_order) values ('Dons', '#14a3a3', 8) returning id into c_don;

  -- Produits simples (prix des feuilles de buvette ; prix d'achat à renseigner ; stock non suivi tant qu'aucun inventaire)
  insert into public.buvette_products (name, category_id, sale_price, icon, sort_order, track_stock, alert_threshold) values
    ('Eau',               c_frais, 1.50, '💧', 1, false, 6),
    ('Eau plate 1,5 L',   c_frais, 2.50, '🚰', 2, false, 3),
    ('Eau pétillante',    c_frais, 2.50, '🫧', 3, false, 3),
    ('Coca',              c_frais, 2.00, '🥤', 4, false, 6),
    ('Coca Cherry',       c_frais, 2.00, '🍒', 5, false, 6),
    ('Ice Tea',           c_frais, 2.00, '🧋', 6, false, 6),
    ('Orangina',          c_frais, 2.00, '🍊', 7, false, 6),
    ('Oasis',             c_frais, 2.00, '🧃', 8, false, 6),
    ('Bière',             c_biere, 3.00, '🍺', 1, false, 6),
    ('Bière pression',    c_biere, 3.50, '🍻', 2, false, 6),
    ('Café',              c_chaud, 1.00, '☕', 1, false, 10),
    ('Chocolat chaud',    c_chaud, 1.50, '🍫', 2, false, 6),
    ('Crêpe sucre',       c_crepe, 2.00, '🥞', 1, false, 6),
    ('Crêpe Nutella',     c_crepe, 2.50, '🌰', 2, false, 6),
    ('Croque-monsieur',   c_sale,  2.00, '🥪', 1, false, 6),
    ('Panini jambon-fromage', c_sale, 3.50, '🥖', 2, false, 4),
    ('Panini chèvre-miel',    c_sale, 4.00, '🐐', 3, false, 4),
    ('Panini Nutella',        c_sale, 3.50, '🍫', 4, false, 4),
    ('Pizza reine',       c_sale,  9.00, '🍕', 5, false, 2),
    ('Pizza chèvre-miel', c_sale, 10.00, '🍕', 6, false, 2),
    ('Frites',            c_sale,  3.00, '🍟', 7, false, 4),
    ('Chips',             c_sucre, 1.00, '🥔', 1, false, 6),
    ('Twix',              c_sucre, 1.50, '🍫', 2, false, 4),
    ('Kit Kat',           c_sucre, 1.50, '🍫', 3, false, 4),
    ('Kinder Bueno',      c_sucre, 1.50, '🍫', 4, false, 4),
    ('Compote',           c_sucre, 0.50, '🍎', 5, false, 6),
    ('Gâteau',            c_sucre, 1.00, '🍰', 6, false, 4),
    ('Bonbons 1 €',       c_sucre, 1.00, '🍬', 7, false, 4),
    ('Bonbons 2 €',       c_sucre, 2.00, '🍭', 8, false, 4);

  insert into public.buvette_products (name, category_id, sale_price, icon, sort_order, track_stock, open_price)
  values ('Don au club', c_don, 0, '❤️', 1, false, true);

  -- Formules : composants fixes + boisson au choix (+ supplément bière)

  -- 1. Croque + gâteau + boisson : 4,50 € (5,50 € avec bière)
  insert into public.buvette_products (name, category_id, sale_price, is_bundle, icon, sort_order, track_stock)
  values ('Formule croque + gâteau', c_form, 4.50, true, '🥪', 1, false) returning id into f;
  insert into public.buvette_bundle_items (bundle_id, product_id, quantity)
  select f, id, 1 from public.buvette_products where name in ('Croque-monsieur','Gâteau');
  -- 2. Croque + boisson + crêpe sucre : 5,50 € (6,50 € avec bière)
  insert into public.buvette_products (name, category_id, sale_price, is_bundle, icon, sort_order, track_stock)
  values ('Formule croque + crêpe sucre', c_form, 5.50, true, '🥞', 2, false) returning id into id_;
  insert into public.buvette_bundle_items (bundle_id, product_id, quantity)
  select id_, id, 1 from public.buvette_products where name in ('Croque-monsieur','Crêpe sucre');
  -- 3. Croque + boisson + crêpe Nutella : 6 € (7 € avec bière)
  insert into public.buvette_products (name, category_id, sale_price, is_bundle, icon, sort_order, track_stock)
  values ('Formule croque + crêpe Nutella', c_form, 6.00, true, '🌰', 3, false) returning id into id_;
  insert into public.buvette_bundle_items (bundle_id, product_id, quantity)
  select id_, id, 1 from public.buvette_products where name in ('Croque-monsieur','Crêpe Nutella');
  -- 4. Pizza reine + boisson + gâteau : 11,50 € (13 € avec bière)
  insert into public.buvette_products (name, category_id, sale_price, is_bundle, icon, sort_order, track_stock)
  values ('Formule pizza reine', c_form, 11.50, true, '🍕', 4, false) returning id into id_;
  insert into public.buvette_bundle_items (bundle_id, product_id, quantity)
  select id_, id, 1 from public.buvette_products where name in ('Pizza reine','Gâteau');
  -- 5. Pizza chèvre-miel + boisson + gâteau : 12,50 € (14 € avec bière)
  insert into public.buvette_products (name, category_id, sale_price, is_bundle, icon, sort_order, track_stock)
  values ('Formule pizza chèvre-miel', c_form, 12.50, true, '🍕', 5, false) returning id into id_;
  insert into public.buvette_bundle_items (bundle_id, product_id, quantity)
  select id_, id, 1 from public.buvette_products where name in ('Pizza chèvre-miel','Gâteau');
  -- 6. Panini jambon-fromage + frites + boisson + gâteau : 9 € (10,50 € avec bière)
  insert into public.buvette_products (name, category_id, sale_price, is_bundle, icon, sort_order, track_stock)
  values ('Formule panini jambon-fromage', c_form, 9.00, true, '🥖', 6, false) returning id into id_;
  insert into public.buvette_bundle_items (bundle_id, product_id, quantity)
  select id_, id, 1 from public.buvette_products where name in ('Panini jambon-fromage','Frites','Gâteau');
  -- 7. Panini chèvre-miel + frites + boisson + gâteau : 9,50 € (11 € avec bière)
  insert into public.buvette_products (name, category_id, sale_price, is_bundle, icon, sort_order, track_stock)
  values ('Formule panini chèvre-miel', c_form, 9.50, true, '🐐', 7, false) returning id into id_;
  insert into public.buvette_bundle_items (bundle_id, product_id, quantity)
  select id_, id, 1 from public.buvette_products where name in ('Panini chèvre-miel','Frites','Gâteau');

  -- Boisson au choix pour toutes les formules (softs sans supplément, bière avec supplément)
  insert into public.buvette_bundle_items (bundle_id, product_id, quantity, choice_group, price_delta)
  select b.id, d.id, 1, 'Boisson',
         case when d.name = 'Bière' then
           case b.name when 'Formule pizza reine' then 1.50 when 'Formule pizza chèvre-miel' then 1.50
                       when 'Formule panini jambon-fromage' then 1.50 when 'Formule panini chèvre-miel' then 1.50 else 1.00 end
         else 0 end
  from public.buvette_products b
  join public.buvette_products d on d.name in ('Coca','Coca Cherry','Ice Tea','Orangina','Eau','Oasis','Bière')
  where b.is_bundle;

  -- Cartes d'événement (une par feuille de buvette)
  insert into public.buvette_menus (name, sort_order, product_ids)
  select x.menu, x.ord, array(select id from public.buvette_products where name = any(x.items) order by id)
  from (values
    ('Match · croque + gâteau', 1, array['Eau','Ice Tea','Orangina','Oasis','Coca','Coca Cherry','Bière','Compote','Café','Chocolat chaud','Twix','Kit Kat','Kinder Bueno','Gâteau','Chips','Croque-monsieur','Formule croque + gâteau','Don au club']),
    ('Match · crêpes + croque', 2, array['Eau','Ice Tea','Orangina','Oasis','Coca','Coca Cherry','Bière','Café','Chocolat chaud','Twix','Kit Kat','Kinder Bueno','Compote','Bonbons 1 €','Bonbons 2 €','Crêpe Nutella','Crêpe sucre','Chips','Croque-monsieur','Formule croque + crêpe sucre','Formule croque + crêpe Nutella','Don au club']),
    ('Match · eau 1,5 L + croque', 3, array['Eau plate 1,5 L','Eau pétillante','Eau','Ice Tea','Orangina','Oasis','Coca','Coca Cherry','Bière','Compote','Café','Chocolat chaud','Twix','Kit Kat','Kinder Bueno','Chips','Croque-monsieur','Don au club']),
    ('Match · paninis', 4, array['Eau','Ice Tea','Orangina','Oasis','Coca','Coca Cherry','Bière','Café','Chocolat chaud','Twix','Kit Kat','Kinder Bueno','Compote','Chips','Panini jambon-fromage','Panini chèvre-miel','Panini Nutella','Don au club']),
    ('Salon du Geek', 5, array['Eau plate 1,5 L','Eau pétillante','Eau','Ice Tea','Orangina','Oasis','Coca','Coca Cherry','Bière pression','Bière','Café','Chocolat chaud','Twix','Kit Kat','Kinder Bueno','Compote','Gâteau','Bonbons 1 €','Bonbons 2 €','Crêpe Nutella','Crêpe sucre','Chips','Croque-monsieur','Pizza reine','Pizza chèvre-miel','Panini jambon-fromage','Panini chèvre-miel','Frites','Formule pizza reine','Formule pizza chèvre-miel','Formule panini jambon-fromage','Formule panini chèvre-miel','Don au club']),
    ('Tournoi de Noël 2026', 6, array['Eau plate 1,5 L','Eau pétillante','Eau','Ice Tea','Orangina','Oasis','Coca','Coca Cherry','Bière','Café','Chocolat chaud','Twix','Kit Kat','Kinder Bueno','Compote','Bonbons 1 €','Bonbons 2 €','Crêpe Nutella','Crêpe sucre','Chips','Croque-monsieur','Formule croque + crêpe sucre','Formule croque + crêpe Nutella','Don au club'])
  ) as x(menu, ord, items);

  -- Carte active par défaut : Tournoi de Noël 2026
  update public.buvette_products set is_active = (id = any(coalesce((select product_ids from public.buvette_menus where name = 'Tournoi de Noël 2026'), '{}')));
end $$;
