-- =====================================================================
-- Проверки миграции 21 (рецептуры, списание при продаже, отмена, возврат, потери) и СОВМЕСТИМОСТИ С ЖИЗНЕННЫМ ЦИКЛОМ ЗАКАЗА.
-- НИЧЕГО НЕ СОХРАНЯЕТ: одна транзакция, в конце rollback. Только ТЕСТОВАЯ база с миграциями 01–16, 18, 19, 21 (20 не обязательна).
-- Вызываются реальные place_order, void_order, set_station_status, set_order_status, delete_order, admin_purge_order и функции склада под ролями.
-- Успех: последняя строка 'ВСЕ ПРОВЕРКИ МИГРАЦИИ 21 ПРОЙДЕНЫ'.
-- =====================================================================
\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned
begin;
\ir warehouse/helpers.sql

create function pg_temp.items(p_burgers integer, p_cola integer) returns text language sql as $$
  select format('[{"menu_item_id":%s,"quantity":%s,"expected_price":3000}%s]', pg_temp.did('Бургер'), p_burgers,
                case when p_cola > 0 then format(',{"menu_item_id":%s,"quantity":%s,"expected_price":1000}', pg_temp.did('Кола'), p_cola) else '' end) $$;
create function pg_temp.order_of(p_key text) returns bigint language sql as $$ select v::bigint from ctx where k = p_key $$;

-- Подготовка: товары, начальные остатки (внутренняя функция от имени владельца базы), закупочные цены, блюда
select pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Булочка","unit":"шт"}'::jsonb)::text$q$), 'товар');
select pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Мясо","unit":"кг"}'::jsonb)::text$q$), 'товар');
select pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Сыр","unit":"г"}'::jsonb)::text$q$), 'товар');
select public._stock_post(pg_temp.pid('Булочка'), 100, 'count', null, null, null, 'начальный остаток', null),
       public._stock_post(pg_temp.pid('Мясо'), 10, 'count', null, null, null, 'начальный остаток', null),
       public._stock_post(pg_temp.pid('Сыр'), 2000, 'count', null, null, null, 'начальный остаток', null);
update public.stock_products set purchase_price = case name when 'Булочка' then 10 when 'Мясо' then 2500 when 'Сыр' then 5 end;
insert into public.menu_items (name, category, price, station) values ('Бургер', 'СКЛАД-ТЕСТ', 3000, 'kitchen'), ('Кола', 'СКЛАД-ТЕСТ', 1000, 'bar');

-- ---------- 1. Технологические карты ----------
do $t$
declare j jsonb; v_b bigint := pg_temp.did('Бургер'); v_lines text;
begin
  v_lines := format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"}]', pg_temp.pid('Булочка'), pg_temp.pid('Мясо'), pg_temp.pid('Сыр'));
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(999999, %L::jsonb)::text$q$, v_lines)), 'ITEM_NOT_FOUND', 'нет блюда');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, '{"a":1}'::jsonb)::text$q$, v_b)), 'INVALID_DATA', 'карта не массивом');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, '[{"product_id":999999,"qty":1,"unit":"г"}]'::jsonb)::text$q$, v_b)), 'INVALID_LINE', 'нет товара');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_b, format('[{"product_id":%s,"qty":1,"unit":"шт"}]', pg_temp.pid('Мясо')))), 'UNIT_MISMATCH', 'штуки для мяса в кг');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_b, format('[{"product_id":%s,"qty":1,"unit":"фунт"}]', pg_temp.pid('Мясо')))), 'UNKNOWN_UNIT', 'неизвестная единица');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_b, format('[{"product_id":%s,"qty":0.0004,"unit":"г"}]', pg_temp.pid('Мясо')))), 'RECIPE_QTY_TOO_SMALL', '0.0004 г мяса в кг — меньше 0.000001');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_b, format('[{"product_id":%s,"qty":0,"unit":"г"}]', pg_temp.pid('Сыр')))), 'INVALID_LINE', 'нулевое количество');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_b, format('[{"product_id":%1$s,"qty":1,"unit":"г"},{"product_id":%1$s,"qty":2,"unit":"г"}]', pg_temp.pid('Сыр')))), 'INVALID_LINE', 'товар в карте дважды');
  perform pg_temp.ok(not exists (select 1 from public.recipe_lines), 'ошибочные попытки не оставили строк карты');
  perform pg_temp.ok(pg_temp.good(pg_temp.adm(format('select public.admin_recipe_cost(%s)::text', v_b)), 'стоимость без карты') ->> 'state' = 'none', 'без карты состояние none');
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_b, v_lines)), 'карта бургера');
  perform pg_temp.ok((j ->> 'lines')::int = 3, 'в карте 3 строки');
  j := pg_temp.good(pg_temp.adm(format('select public.admin_get_recipe(%s)::text', v_b)), 'чтение карты');
  perform pg_temp.ok(j ->> 'state' = 'ok' and (select (x ->> 'qty_storage')::numeric from jsonb_array_elements(j -> 'lines') x where x ->> 'product' = 'Мясо') = 0.15, 'карта корректна: мясо 150 г = 0.15 кг');
  -- стоимость порции по текущим закупочным ценам: 1 × 10 + 0.15 кг × 2500 + 20 г × 5 = 10 + 375 + 100 = 485.00
  j := pg_temp.good(pg_temp.adm(format('select public.admin_recipe_cost(%s)::text', v_b)), 'стоимость порции');
  perform pg_temp.ok((j ->> 'cost')::numeric = 485.00 and (j ->> 'complete')::boolean, 'стоимость порции 485.00: ' || j::text);
  update public.stock_products set purchase_price = null where name = 'Сыр';
  perform pg_temp.ok(not (pg_temp.good(pg_temp.adm(format('select public.admin_recipe_cost(%s)::text', v_b)), 'стоимость без цены') ->> 'complete')::boolean, 'нет цены у товара — стоимость помечена неполной');
  update public.stock_products set purchase_price = 5 where name = 'Сыр';
  -- замена карты и очистка
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, '[]'::jsonb)::text$q$, v_b)), 'очистка карты');
  perform pg_temp.ok(pg_temp.good(pg_temp.adm(format('select public.admin_get_recipe(%s)::text', v_b)), 'карта после очистки') ->> 'state' = 'none', 'после очистки блюдо снова без карты');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_b, v_lines)), 'карта бургера восстановлена');
  -- неактивный товар в карту добавить нельзя
  update public.stock_products set active = false where name = 'Сыр';
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_b, v_lines)), 'INVALID_LINE', 'неактивный товар в карте');
  update public.stock_products set active = true where name = 'Сыр';
  perform pg_temp.ok((select count(*) from public.recipe_lines where menu_item_id = v_b) = 3, 'после отказа прежняя карта на месте (откат)');
  raise notice 'ТЕСТ 1 (технологические карты): OK';
end $t$;

-- ---------- 2. Жизненный цикл заказа кассы: списание ровно один раз, статусы склад не трогают ----------
do $t$
declare j jsonb; r text; v_o bigint; n0 integer; v_req uuid := pg_temp.u('order-1');
begin
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, v_req, pg_temp.items(2, 1))), 'оформление заказа');
  v_o := (j ->> 'order_id')::bigint;
  insert into ctx values ('o1', v_o::text);
  perform pg_temp.ok(pg_temp.stock('Булочка') = 98 and pg_temp.stock('Мясо') = 9.7 and pg_temp.stock('Сыр') = 1960 and pg_temp.nmov() = n0 + 3, 'списано в момент оформления: 3 движения');
  perform pg_temp.ok((select count(*) from public.order_stock_ops where order_id = v_o and kind = 'sale') = 1, 'отмечено «склад списал»');
  -- снимок закупочной цены в движениях продажи
  perform pg_temp.ok((select (unit_cost) from public.stock_movements where order_id = v_o and kind = 'sale' and product_id = pg_temp.pid('Мясо')) = 2500, 'в движении продажи снимок цены мяса 2500');
  -- предупреждение: «Кола» без карты ничего не списывает
  j := pg_temp.good(pg_temp.cas(format('select public.order_stock_info(%s)::text', v_o)), 'сведения кассиру о своём заказе');
  perform pg_temp.ok((j ->> 'deducted')::boolean and j -> 'warning' -> 'no_recipe' = '["Кола"]'::jsonb and not (j ->> 'manual_required')::boolean and not (j ->> 'cooking_started')::boolean, 'кассир видит: списано, предупреждение «Кола» без карты: ' || j::text);
  -- повтор запроса того же заказа не списывает
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, v_req, pg_temp.items(2, 1))), 'повтор оформления');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0 and pg_temp.stock('Мясо') = 9.7, 'повтор place_order: заказ тот же, склад не изменился');
  -- смены статусов станций и общего статуса склад не меняют; отметка начала ставится один раз
  perform pg_temp.good(pg_temp.adm(format($q$select public.set_station_status(%s, 'kitchen', 'preparing')::text$q$, v_o)), 'кухня начала');
  perform pg_temp.ok(pg_temp.nmov() = n0 and (select cooking_started_at is not null from public.orders where id = v_o), 'кухня начала: склад не менялся, отметка поставлена');
  perform pg_temp.good(pg_temp.adm(format($q$select public.set_station_status(%s, 'kitchen', 'ready')::text$q$, v_o)), 'кухня готова');
  perform pg_temp.good(pg_temp.adm(format($q$select public.set_station_status(%s, 'bar', 'preparing')::text$q$, v_o)), 'бар начал');
  perform pg_temp.good(pg_temp.adm(format($q$select public.set_station_status(%s, 'bar', 'ready')::text$q$, v_o)), 'бар готов');
  perform pg_temp.ok((select status from public.orders where id = v_o) = 'ready' and pg_temp.nmov() = n0, 'заказ готов, склад не менялся');
  perform pg_temp.good(pg_temp.cas(format($q$select public.set_order_status(%s, 'completed')::text$q$, v_o)), 'выдача заказа');
  perform pg_temp.ok((select status from public.orders where id = v_o) = 'completed' and pg_temp.nmov() = n0 and pg_temp.stock('Мясо') = 9.7, 'заказ выдан: склад не менялся');
  -- отметка начала приготовления необратима
  begin update public.orders set cooking_started_at = null where id = v_o; raise exception 'FAIL: отметка сброшена'; exception when others then perform pg_temp.ok(sqlerrm = 'COOKING_MARK_IMMUTABLE', 'сброс отметки: ' || sqlerrm); end;
  begin update public.orders set cooking_started_at = now() + interval '1 day' where id = v_o; raise exception 'FAIL: отметка изменена'; exception when others then perform pg_temp.ok(sqlerrm = 'COOKING_MARK_IMMUTABLE', 'изменение отметки: ' || sqlerrm); end;
  perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сверка') = '[]'::jsonb, 'журнал сходится с остатками');
  raise notice 'ТЕСТ 2 (списание ровно один раз, статусы не меняют склад, повтор, отметка приготовления): OK';
end $t$;

-- ---------- 3. Нехватка: продажа блокируется, кассир видит только названия ----------
do $t$
declare r text; j jsonb; n0 integer; n_orders integer; v_names text[];
begin
  n0 := pg_temp.nmov();
  n_orders := (select count(*) from public.orders);
  r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('big'), pg_temp.items(100, 0)));
  perform pg_temp.bad(r, 'INSUFFICIENT_STOCK', 'заказ на 100 бургеров');
  perform pg_temp.ok(split_part(r, '|', 4) ~ 'Булочка' and split_part(r, '|', 4) ~ 'Мясо' and split_part(r, '|', 4) ~ 'Сыр', 'в сообщении названия ВСЕХ недостающих товаров: ' || split_part(r, '|', 4));
  perform pg_temp.ok(split_part(r, '|', 4) !~ '[0-9]', 'в сообщении кассиру нет цифр (количества не раскрываются): ' || split_part(r, '|', 4));
  perform pg_temp.ok((select count(*) from public.orders) = n_orders and pg_temp.nmov() = n0 and pg_temp.stock('Мясо') = 9.7, 'заказ не создан, склад не изменился');
  -- предварительная проверка корзины
  j := pg_temp.good(pg_temp.cas(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":100}]', pg_temp.did('Бургер')))), 'проверка корзины кассиром');
  perform pg_temp.ok((j ->> 'blocked')::boolean and (j ->> 'message') !~ '[0-9]' and (select array_agg(x ->> 'name' order by x ->> 'name') from jsonb_array_elements(j -> 'short') x) = array['Булочка', 'Мясо', 'Сыр']
                     and (select bool_and((select array_agg(k order by k) from jsonb_object_keys(x) k) = array['name', 'product_id']) from jsonb_array_elements(j -> 'short') x), 'кассир: blocked, сообщение без цифр, поля name и product_id');
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":100}]', pg_temp.did('Бургер')))), 'проверка корзины администратором');
  perform pg_temp.ok((j ->> 'blocked')::boolean and (j ->> 'message') ~ 'нужно' and (select bool_and((select array_agg(k order by k) from jsonb_object_keys(x) k) = array['have', 'name', 'need', 'product_id']) from jsonb_array_elements(j -> 'short') x),
                     'администратор видит количества: need и have');
  j := pg_temp.good(pg_temp.cas(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":1},{"menu_item_id":%s,"quantity":1}]', pg_temp.did('Бургер'), pg_temp.did('Кола')))), 'проверка достаточной корзины');
  perform pg_temp.ok(not (j ->> 'blocked')::boolean and j -> 'no_recipe' = '["Кола"]'::jsonb, 'хватает; «Кола» без карты — предупреждение');
  perform pg_temp.bad(pg_temp.cas($q$select public.stock_check_items('[]'::jsonb)::text$q$), 'INVALID_DATA', 'пустая корзина');
  perform pg_temp.bad(pg_temp.cas($q$select public.stock_check_items('[{"menu_item_id":1,"quantity":0}]'::jsonb)::text$q$), 'INVALID_DATA', 'нулевое количество');
  -- кухня и бар складскую проверку не вызывают
  perform pg_temp.bad(pg_temp.kit($q$select public.stock_check_items('[{"menu_item_id":1,"quantity":1}]'::jsonb)::text$q$), 'NOT_ALLOWED', 'кухня');
  perform pg_temp.bad(pg_temp.bar($q$select public.stock_check_items('[{"menu_item_id":1,"quantity":1}]'::jsonb)::text$q$), 'NOT_ALLOWED', 'бар');
  raise notice 'ТЕСТ 3 (нехватка, сообщения кассиру и администратору): OK';
end $t$;

-- ---------- 4. Отмена до начала приготовления: возврат один раз по цене исходной продажи ----------
do $t$
declare j jsonb; v_o bigint; n0 integer; r text;
begin
  j := pg_temp.good(pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('order-2'), pg_temp.items(3, 0))), 'заказ 2');
  v_o := (j ->> 'order_id')::bigint;
  insert into ctx values ('o2', v_o::text);
  perform pg_temp.ok(pg_temp.stock('Мясо') = 9.25 and pg_temp.stock('Булочка') = 95, 'заказ 2 списал 3 бургера');
  -- меняем закупочную цену: возврат должен идти по цене ИСХОДНОЙ продажи
  update public.stock_products set purchase_price = 9999 where name = 'Мясо';
  j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'клиент передумал')::text$q$, v_o)), 'аннулирование до начала приготовления');
  perform pg_temp.ok((j ->> 'changed')::boolean, 'аннулирован');
  perform pg_temp.ok(pg_temp.stock('Мясо') = 9.7 and pg_temp.stock('Булочка') = 98 and pg_temp.stock('Сыр') = 1960, 'всё списанное вернулось');
  perform pg_temp.ok((select unit_cost from public.stock_movements where order_id = v_o and kind = 'cancel' and product_id = pg_temp.pid('Мясо')) = 2500, 'возврат по цене исходной продажи 2500, а не по новой 9999');
  update public.stock_products set purchase_price = 2500 where name = 'Мясо';
  -- повторное аннулирование ничего не меняет
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'клиент передумал')::text$q$, v_o)), 'повторное аннулирование');
  perform pg_temp.ok(not (j ->> 'changed')::boolean and pg_temp.nmov() = n0, 'повтор: изменений нет, движений нет');
  j := pg_temp.good(pg_temp.cas(format('select public.order_stock_info(%s)::text', v_o)), 'сведения');
  perform pg_temp.ok((j ->> 'auto_cancelled')::boolean and (j ->> 'voided')::boolean and not (j ->> 'manual_required')::boolean, 'автовозврат выполнен, ручных операций не нужно');
  -- защита на уровне базы: второй автовозврат невозможен
  begin insert into public.order_stock_ops (order_id, kind) values (v_o, 'cancel'); raise exception 'FAIL: второй автовозврат записан'; exception when unique_violation then null; end;
  raise notice 'ТЕСТ 4 (отмена до приготовления): OK';
end $t$;

-- ---------- 5. Отмена после начала приготовления: автовозврата нет; возврат пригодного и потери администратором ----------
do $t$
declare j jsonb; v_o bigint; n0 integer; v_k1 uuid := pg_temp.u('ret-1'); v_k2 uuid := pg_temp.u('ret-2'); r text; v_lines text;
begin
  j := pg_temp.good(pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('order-3'), pg_temp.items(2, 0))), 'заказ 3');
  v_o := (j ->> 'order_id')::bigint;
  insert into ctx values ('o3', v_o::text);
  perform pg_temp.good(pg_temp.adm(format($q$select public.set_station_status(%s, 'kitchen', 'preparing')::text$q$, v_o)), 'кухня начала');
  n0 := pg_temp.nmov();
  perform pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'клиент ушёл')::text$q$, v_o)), 'аннулирование после начала приготовления');
  perform pg_temp.ok(pg_temp.nmov() = n0 and pg_temp.stock('Булочка') = 96, 'автоматического возврата нет: склад не изменился');
  j := pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', v_o)), 'сведения администратору');
  perform pg_temp.ok((j ->> 'manual_required')::boolean and not (j ->> 'auto_cancelled')::boolean and (j ->> 'cooking_started')::boolean, 'нужна ручная операция (manual_required)');
  -- возврат пригодного: кассиру нельзя; причина обязательна; не больше списанного; повтор по ключу не меняет
  v_lines := format('[{"product_id":%s,"qty":2},{"product_id":%s,"qty":40}]', pg_temp.pid('Булочка'), pg_temp.pid('Сыр'));
  perform pg_temp.bad(pg_temp.cas(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'булочки не вскрыты')::text$q$, v_o, v_k1, v_lines)), 'ADMIN_REQUIRED', 'кассир возвращает продукты');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, '')::text$q$, v_o, v_k1, v_lines)), 'REASON_REQUIRED', 'без причины');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'ок')::text$q$, v_o, v_k1, v_lines)), 'REASON_REQUIRED', 'причина короче 3 знаков');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'булочки не вскрыты')::text$q$, v_o, v_k1, format('[{"product_id":%s,"qty":3}]', pg_temp.pid('Булочка')))), 'RETURN_EXCEEDS', 'вернуть больше списанного (списано 2)');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'булочки не вскрыты')::text$q$, v_o, v_k1, format('[{"product_id":%s,"qty":1}]', pg_temp.pid('Мясо')))), 'RETURN_EXCEEDS', 'вернуть 1 кг мяса при списанных 0.3 кг');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, '[{"product_id":1,"qty":-1}]'::jsonb, 'булочки не вскрыты')::text$q$, v_o, v_k1)), 'INVALID_LINE', 'отрицательное количество');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(999999, %L::uuid, %L::jsonb, 'булочки не вскрыты')::text$q$, v_k1, v_lines)), 'ORDER_NOT_FOUND', 'нет заказа');
  perform pg_temp.ok(pg_temp.nmov() = n0, 'отказы ничего не записали');
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'булочки не вскрыты')::text$q$, v_o, v_k1, v_lines)), 'возврат пригодного');
  perform pg_temp.ok(not (j ->> 'duplicate')::boolean and pg_temp.stock('Булочка') = 98 and pg_temp.stock('Сыр') = 1960, 'вернулись булочки (2) и сыр (40): булочек снова 98, сыра 1960');
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'булочки не вскрыты')::text$q$, v_o, v_k1, v_lines)), 'повтор возврата');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0, 'повтор по тому же ключу ничего не меняет');
  -- сумма возвратов не превышает списанного даже по нескольким операциям: сыра списано 40, вернули 40
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'ещё раз')::text$q$, v_o, v_k2, format('[{"product_id":%s,"qty":1}]', pg_temp.pid('Сыр')))), 'RETURN_EXCEEDS', 'второй возврат сверх списанного');
  perform pg_temp.ok((select unit_cost from public.stock_movements where kind = 'return' and order_id = v_o and product_id = pg_temp.pid('Булочка')) = 10, 'возврат по цене исходной продажи (булочка 10)');
  -- потери: мясо, использованное в отменённом заказе (0.3 кг)
  perform pg_temp.bad(pg_temp.cas(format($q$select public.stock_write_off(%L::uuid, %s, 0.3, 'мясо использовано', %s)::text$q$, pg_temp.u('loss-1'), pg_temp.pid('Мясо'), v_o)), 'ADMIN_REQUIRED', 'кассир списывает потери');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 0.3, '', %s)::text$q$, pg_temp.u('loss-1'), pg_temp.pid('Мясо'), v_o)), 'REASON_REQUIRED', 'потери без причины');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 0, 'мясо использовано')::text$q$, pg_temp.u('loss-1'), pg_temp.pid('Мясо'))), 'INVALID_LINE', 'нулевое количество потерь');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 999, 'ошибка ввода')::text$q$, pg_temp.u('loss-1'), pg_temp.pid('Мясо'))), 'INSUFFICIENT_STOCK', 'потери больше остатка');
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 0.3, 'мясо использовано', %s)::text$q$, pg_temp.u('loss-1'), pg_temp.pid('Мясо'), v_o)), 'потери');
  perform pg_temp.ok(not (j ->> 'duplicate')::boolean and pg_temp.stock('Мясо') = 9.1, 'мясо списано как потери: 9.4 − 0.3 = 9.1');
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 0.3, 'мясо использовано', %s)::text$q$, pg_temp.u('loss-1'), pg_temp.pid('Мясо'), v_o)), 'повтор потерь');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0 and pg_temp.stock('Мясо') = 9.1, 'повтор по ключу ничего не меняет');
  perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сверка') = '[]'::jsonb, 'журнал сходится с остатками');
  raise notice 'ТЕСТ 5 (отмена после начала приготовления, возврат пригодного, потери): OK';
end $t$;

-- ---------- 6. Чужой заказ, заказы сайта, принудительная выдача ----------
do $t$
declare j jsonb; v_oa bigint; v_web bigint; n0 integer; v_it bigint;
begin
  -- заказ оформил администратор: кассир не видит складских сведений о нём
  j := pg_temp.good(pg_temp.adm(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('order-adm'), pg_temp.items(1, 0))), 'заказ администратора');
  v_oa := (j ->> 'order_id')::bigint;
  perform pg_temp.bad(pg_temp.cas(format('select public.order_stock_info(%s)::text', v_oa)), 'ORDER_NOT_FOUND', 'кассир запрашивает чужой заказ');
  perform pg_temp.ok(pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', v_oa)), 'администратор') ->> 'deducted' = 'true', 'администратор видит любой заказ');
  perform pg_temp.bad(pg_temp.adm('select public.order_stock_info(999999)::text'), 'ORDER_NOT_FOUND', 'нет заказа');
  -- принудительная выдача сразу ставит отметку приготовления (станции переходят в ready, минуя preparing)
  perform pg_temp.good(pg_temp.adm(format('select public.admin_force_order_ready(%s)::text', v_oa)), 'принудительная выдача');
  perform pg_temp.ok((select cooking_started_at is not null from public.orders where id = v_oa), 'принудительная выдача поставила отметку');
  -- заказ сайта (source = web) триггером НЕ списывается; списание — внутренней функцией, один раз
  n0 := pg_temp.nmov();
  v_it := pg_temp.did('Бургер');
  insert into public.orders (cashier_id, client_request_id, subtotal, service_percent, service_amount, total, source) values ('00000000-0000-4000-8000-0000000000c1', gen_random_uuid(), 3000, 0, 0, 3000, 'web') returning id into v_web;
  insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select v_web, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = v_it;
  perform pg_temp.ok(pg_temp.nmov() = n0 and not exists (select 1 from public.order_stock_ops where order_id = v_web), 'заказ сайта при создании склад не меняет');
  perform public._stock_apply_sale(v_web);
  perform pg_temp.ok(pg_temp.nmov() = n0 + 3, 'принятие (внутренняя функция) списало один раз: 3 движения');
  perform public._stock_apply_sale(v_web);
  perform pg_temp.ok(pg_temp.nmov() = n0 + 3, 'повторное принятие не списывает');
  begin insert into public.orders (cashier_id, client_request_id, subtotal, service_percent, service_amount, total, source) values ('00000000-0000-4000-8000-0000000000c1', gen_random_uuid(), 1, 0, 0, 1, 'other'); raise exception 'FAIL: неизвестный источник принят'; exception when check_violation then null; end;
  raise notice 'ТЕСТ 6 (чужой заказ, принудительная выдача, заказ сайта): OK';
end $t$;

-- ---------- 7. Окончательное удаление заказа (миграция 10) не ломается из-за склада ----------
do $t$
declare v_o bigint := pg_temp.order_of('o1'); n0 integer; j jsonb;
begin
  n0 := pg_temp.nmov();
  perform pg_temp.good(pg_temp.cas(format('select public.delete_order(%s)::text', v_o)), 'удаление выданного заказа');
  j := pg_temp.good(pg_temp.adm(format('select public.admin_purge_order(%s)::text', v_o)), 'окончательное удаление заказа со складскими движениями');
  perform pg_temp.ok((j ->> 'purged')::boolean and not exists (select 1 from public.orders where id = v_o), 'заказ удалён окончательно');
  perform pg_temp.ok(not exists (select 1 from public.order_stock_ops where order_id = v_o), 'записи «склад обработал» удалены каскадом');
  perform pg_temp.ok(pg_temp.nmov() = n0 and (select count(*) from public.stock_movements where order_id = v_o) = 3, 'движения журнала сохранились (номер заказа без внешнего ключа)');
  perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сверка') = '[]'::jsonb, 'журнал сходится с остатками');
  raise notice 'ТЕСТ 7 (удаление заказа, журнал сохраняется): OK';
end $t$;

-- ---------- 8. Права и закрытые таблицы ----------
do $t$
declare q text; t text;
begin
  foreach q in array array[format($q$select public.admin_set_recipe(%s, '[]'::jsonb)::text$q$, pg_temp.did('Бургер')), format('select public.admin_get_recipe(%s)::text', pg_temp.did('Бургер')),
                           format('select public.admin_recipe_cost(%s)::text', pg_temp.did('Бургер')),
                           format($q$select public.stock_return_selected(1, %L::uuid, '[{"product_id":1,"qty":1}]'::jsonb, 'причина')::text$q$, pg_temp.u('x')),
                           format($q$select public.stock_write_off(%L::uuid, 1, 1, 'причина')::text$q$, pg_temp.u('y'))] loop
    perform pg_temp.denied(pg_temp.anon(q), 'anon: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.cas(q), 'ADMIN_REQUIRED', 'кассир: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.kit(q), 'ADMIN_REQUIRED', 'кухня: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.bar(q), 'ADMIN_REQUIRED', 'бар: ' || left(q, 50));
  end loop;
  foreach q in array array['select public.stock_check_items(''[{"menu_item_id":1,"quantity":1}]''::jsonb)::text', 'select public.order_stock_info(1)::text'] loop
    perform pg_temp.denied(pg_temp.anon(q), 'anon: ' || left(q, 50));
  end loop;
  foreach t in array array['recipe_lines', 'order_stock_ops'] loop
    perform pg_temp.denied(pg_temp.anon('select count(*)::text from public.' || t), 'anon читает ' || t);
    perform pg_temp.denied(pg_temp.cas('select count(*)::text from public.' || t), 'кассир читает ' || t || ' напрямую');
    perform pg_temp.denied(pg_temp.adm('delete from public.' || t), 'администратор (authenticated) пишет ' || t || ' напрямую');
  end loop;
  foreach q in array array['select public._stock_apply_sale(1)::text', 'select public._need(''[]''::jsonb)::text', 'select public._recipe_state(1)::text', 'select public._stock_cancel_before_cooking(1)::text'] loop
    perform pg_temp.denied(pg_temp.adm(q), 'внутренняя функция доступна администратору через API: ' || left(q, 40));
    perform pg_temp.denied(pg_temp.cas(q), 'внутренняя функция доступна кассиру: ' || left(q, 40));
  end loop;
  -- функции place_order и void_order миграцией 21 не менялись (в их тексте нет вызовов склада)
  perform pg_temp.ok(not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname in ('place_order', 'void_order') and (prosrc like '%stock_%')), 'place_order и void_order не содержат вызовов склада');
  raise notice 'ТЕСТ 8 (права и закрытые таблицы): OK';
end $t$;

-- =====================================================================
-- Разделы 9–15 (после аудита миграции 21): собственные товары и блюда «М21-…», не зависящие от данных разделов 1–8. Все идентификаторы — из фактического создания записей.
-- =====================================================================
create function pg_temp.own(p_sql text) returns text language plpgsql as $$
declare v text; d text;
begin
  begin execute p_sql into v; return 'OK|' || coalesce(v, '');
  exception when others then get stacked diagnostics d = pg_exception_detail; return 'ERR|' || sqlstate || '|' || sqlerrm || '|' || coalesce(d, ''); end;
end $$;
create function pg_temp.m21items(p_n integer) returns text language sql as $$
  select format('[{"menu_item_id":%s,"quantity":%s,"expected_price":1000}]', pg_temp.did('М21-блин'), p_n) $$;
create function pg_temp.net21(p_order bigint, p_product text) returns numeric language sql as $$
  select coalesce(-sum(delta), 0) from public.stock_movements where order_id = p_order and product_id = pg_temp.pid(p_product) and kind in ('sale', 'cancel', 'return') $$;
create function pg_temp.place21(p_key text, p_n integer) returns bigint language sql as $$
  select (pg_temp.good(pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u(p_key), pg_temp.m21items(p_n))), 'заказ ' || p_key) ->> 'order_id')::bigint $$;

-- Подготовка: товары (у сахара закупочной цены НЕТ), блюда, рецепт блина: мука 200 г, яйцо 2 шт., сахар 10 г
select pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"М21-мука","unit":"кг"}'::jsonb)::text$q$), 'товар М21-мука');
select pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"М21-яйцо","unit":"шт"}'::jsonb)::text$q$), 'товар М21-яйцо');
select pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"М21-сахар","unit":"г"}'::jsonb)::text$q$), 'товар М21-сахар');
select public._stock_post(pg_temp.pid('М21-мука'), 50, 'count', null, null, null, 'начальный остаток (тест)', null),
       public._stock_post(pg_temp.pid('М21-яйцо'), 100, 'count', null, null, null, 'начальный остаток (тест)', null),
       public._stock_post(pg_temp.pid('М21-сахар'), 5000, 'count', null, null, null, 'начальный остаток (тест)', null);
update public.stock_products set purchase_price = case name when 'М21-мука' then 80 when 'М21-яйцо' then 10 end where name in ('М21-мука', 'М21-яйцо');
insert into public.menu_items (name, category, price, station) values ('М21-блин', 'СКЛАД-ТЕСТ', 1000, 'kitchen'), ('М21-сок', 'СКЛАД-ТЕСТ', 500, 'bar'), ('М21-пирог', 'СКЛАД-ТЕСТ', 700, 'kitchen');
select pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('М21-блин'),
  format('[{"product_id":%s,"qty":200,"unit":"г"},{"product_id":%s,"qty":2,"unit":"шт"},{"product_id":%s,"qty":10,"unit":"г"}]', pg_temp.pid('М21-мука'), pg_temp.pid('М21-яйцо'), pg_temp.pid('М21-сахар')))), 'рецепт блина');

-- ---------- 9. Списание один раз, предупреждение no_price, повторный запрос ----------
do $t$
declare v_o bigint; j jsonb; n0 integer; v_req uuid := pg_temp.u('m21-o1');
begin
  n0 := pg_temp.nmov();
  v_o := pg_temp.place21('m21-o1', 2);
  insert into ctx values ('m21o1', v_o::text);
  perform pg_temp.ok(pg_temp.stock('М21-мука') = 49.6 and pg_temp.stock('М21-яйцо') = 96 and pg_temp.stock('М21-сахар') = 4980 and pg_temp.nmov() = n0 + 3, 'две порции: списано 0.4 кг, 4 шт., 20 г — три движения');
  perform pg_temp.ok((select count(*) from public.order_stock_ops where order_id = v_o and kind = 'sale') = 1, 'отмечено «склад списал» ровно один раз');
  perform pg_temp.ok((select unit_cost from public.stock_movements where order_id = v_o and kind = 'sale' and product_id = pg_temp.pid('М21-мука')) = 80
                     and (select unit_cost from public.stock_movements where order_id = v_o and kind = 'sale' and product_id = pg_temp.pid('М21-сахар')) is null, 'цена в движении: у муки 80, у сахара NULL (цены нет)');
  j := pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', v_o)), 'сведения о заказе');
  perform pg_temp.ok(j -> 'warning' -> 'no_price' = '["М21-сахар"]'::jsonb and not (j -> 'warning' ? 'no_recipe') and (j ->> 'deducted')::boolean, 'предупреждение no_price: только «М21-сахар»; продажа не заблокирована');
  -- повторный запрос с тем же идентификатором: заказ и склад не меняются
  j := pg_temp.good(pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, v_req, pg_temp.m21items(2))), 'повтор оформления');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and (j ->> 'order_id')::bigint = v_o and pg_temp.nmov() = n0 + 3 and pg_temp.stock('М21-мука') = 49.6, 'повтор: duplicate, новых движений нет, остаток прежний');
  -- повторное «принятие» внутренней функцией ничего не списывает
  perform public._stock_apply_sale(v_o);
  perform pg_temp.ok(pg_temp.nmov() = n0 + 3 and pg_temp.stock('М21-мука') = 49.6, 'повторный вызов списания не меняет склад');
  raise notice 'ТЕСТ 9 (списание один раз, no_price, повтор): OK';
end $t$;

-- ---------- 10. Нехватка: отказ без частичных изменений ----------
do $t$
declare r text; n0 integer; n_orders integer; n_ops integer; m0 numeric; s0 numeric;
begin
  perform public._stock_post(pg_temp.pid('М21-яйцо'), -(pg_temp.stock('М21-яйцо') - 3), 'loss', null, null, null, 'подготовка нехватки яиц (тест)', null);   -- осталось 3 яйца; мука и сахар в достатке
  m0 := pg_temp.stock('М21-мука'); s0 := pg_temp.stock('М21-сахар');
  n0 := pg_temp.nmov(); n_orders := (select count(*) from public.orders); n_ops := (select count(*) from public.order_stock_ops);
  r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('m21-short'), pg_temp.m21items(2)));        -- нужно 4 яйца, есть 3
  perform pg_temp.bad(r, 'INSUFFICIENT_STOCK', 'не хватает яиц');
  perform pg_temp.ok(split_part(r, '|', 4) = 'М21-яйцо', 'в сообщении только недостающий товар (без количеств): ' || split_part(r, '|', 4));
  perform pg_temp.ok(pg_temp.nmov() = n0 and (select count(*) from public.orders) = n_orders and (select count(*) from public.order_stock_ops) = n_ops
                     and pg_temp.stock('М21-мука') = m0 and pg_temp.stock('М21-сахар') = s0 and pg_temp.stock('М21-яйцо') = 3, 'отказ не оставил следов: заказа, движений, отметок нет; мука, сахар и яйца без изменений');
  perform public._stock_post(pg_temp.pid('М21-яйцо'), 97, 'adjust', null, null, pg_temp.u('m21-restock'), 'пополнение после проверки нехватки (тест)', null);
  perform pg_temp.ok(pg_temp.stock('М21-яйцо') = 100, 'яйца возвращены к 100 для следующих проверок');
  raise notice 'ТЕСТ 10 (нехватка без частичных изменений): OK';
end $t$;

-- ---------- 11. Аннулированные и удалённые заказы, заказы сайта (ORDER_NOT_SELLABLE, WEB_ORDER_NOT_ACCEPTED, ORDER_SOURCE_IMMUTABLE) ----------
do $t$
declare v_o bigint; v_web bigint; v_web2 bigint; v_del bigint; n0 integer; m0 numeric; v_blin bigint := pg_temp.did('М21-блин');
begin
  -- аннулированный кассовый заказ (автовозврат был) нельзя «списать» повторно
  v_o := pg_temp.place21('m21-void', 1);
  perform pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'ошибка кассира')::text$q$, v_o)), 'аннулирование до приготовления');
  delete from public.order_stock_ops where order_id = v_o and kind = 'sale';                  -- имитация «заказ без отметки о списании» (владелец базы)
  n0 := pg_temp.nmov(); m0 := pg_temp.stock('М21-мука');
  perform pg_temp.bad(pg_temp.own(format('select public._stock_apply_sale(%s)', v_o)), 'ORDER_NOT_SELLABLE', 'списание аннулированного заказа');
  perform pg_temp.ok(pg_temp.nmov() = n0 and pg_temp.stock('М21-мука') = m0 and not exists (select 1 from public.order_stock_ops where order_id = v_o and kind = 'sale'), 'отказ без изменений: движений нет, остаток прежний, отметки о списании нет');
  perform pg_temp.bad(pg_temp.own('select public._stock_apply_sale(999999999)'), 'ORDER_NOT_FOUND', 'нет заказа');
  -- заказ сайта: при создании не списывается; нельзя в приготовление без принятия; источник неизменяем; принятие списывает один раз
  insert into public.orders (cashier_id, client_request_id, subtotal, service_percent, service_amount, total, source) values ('00000000-0000-4000-8000-0000000000c1', gen_random_uuid(), 1000, 0, 0, 1000, 'web') returning id into v_web;
  insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select v_web, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = v_blin;
  insert into public.order_stations (order_id, station) values (v_web, 'kitchen');
  m0 := pg_temp.stock('М21-мука'); n0 := pg_temp.nmov();
  perform pg_temp.ok(pg_temp.nmov() = n0 and not exists (select 1 from public.order_stock_ops where order_id = v_web), 'заказ сайта при создании склад не меняет');
  perform pg_temp.bad(pg_temp.own(format($q$update public.order_stations set status = 'preparing' where order_id = %s$q$, v_web)), 'WEB_ORDER_NOT_ACCEPTED', 'приготовление непринятого заказа сайта');
  perform pg_temp.ok((select status from public.order_stations where order_id = v_web) = 'accepted', 'статус станции не изменился после отказа');
  perform pg_temp.bad(pg_temp.own(format($q$update public.orders set source = 'pos' where id = %s$q$, v_web)), 'ORDER_SOURCE_IMMUTABLE', 'смена источника заказа');
  perform pg_temp.ok((select source from public.orders where id = v_web) = 'web', 'источник остался web');
  perform public._stock_apply_sale(v_web);
  perform pg_temp.ok(pg_temp.stock('М21-мука') = m0 - 0.2 and pg_temp.nmov() = n0 + 3, 'принятие списало один раз: 0.2 кг муки, 3 движения');
  perform public._stock_apply_sale(v_web);
  perform pg_temp.ok(pg_temp.stock('М21-мука') = m0 - 0.2 and pg_temp.nmov() = n0 + 3, 'повторное принятие не списывает');
  update public.order_stations set status = 'preparing' where order_id = v_web;
  perform pg_temp.ok((select status from public.order_stations where order_id = v_web) = 'preparing', 'после принятия приготовление разрешено');
  -- заказ сайта, аннулированный до принятия: списание отклоняется
  insert into public.orders (cashier_id, client_request_id, subtotal, service_percent, service_amount, total, source) values ('00000000-0000-4000-8000-0000000000c1', gen_random_uuid(), 1000, 0, 0, 1000, 'web') returning id into v_web2;
  insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select v_web2, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = v_blin;
  perform pg_temp.good(pg_temp.adm(format($q$select public.void_order(%s, 'клиент отказался')::text$q$, v_web2)), 'аннулирование заказа сайта до принятия');
  m0 := pg_temp.stock('М21-мука'); n0 := pg_temp.nmov();
  perform pg_temp.bad(pg_temp.own(format('select public._stock_apply_sale(%s)', v_web2)), 'ORDER_NOT_SELLABLE', 'принятие аннулированного заказа сайта');
  perform pg_temp.ok(pg_temp.stock('М21-мука') = m0 and pg_temp.nmov() = n0, 'остаток не изменился');
  -- удалённый заказ (завершённый и отправленный в удалённые)
  insert into public.orders (cashier_id, client_request_id, subtotal, service_percent, service_amount, total, source, status) values ('00000000-0000-4000-8000-0000000000c1', gen_random_uuid(), 1000, 0, 0, 1000, 'web', 'completed') returning id into v_del;
  insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select v_del, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = v_blin;
  update public.orders set deleted_at = now(), deleted_by = '00000000-0000-4000-8000-0000000000a1' where id = v_del;
  perform pg_temp.bad(pg_temp.own(format('select public._stock_apply_sale(%s)', v_del)), 'ORDER_NOT_SELLABLE', 'принятие удалённого заказа');
  perform pg_temp.ok(pg_temp.stock('М21-мука') = m0 and pg_temp.nmov() = n0, 'после отказа для удалённого заказа остаток прежний');
  raise notice 'ТЕСТ 11 (аннулированные, удалённые и заказы сайта): OK';
end $t$;

-- ---------- 12. Состав заказа неизменяем после списания (ORDER_ITEMS_LOCKED) ----------
do $t$
declare v_o bigint := (select v::bigint from ctx where k = 'm21o1'); n0 integer; m0 numeric; v_sok bigint := pg_temp.did('М21-сок'); v_cnt integer;
begin
  n0 := pg_temp.nmov(); m0 := pg_temp.stock('М21-мука'); v_cnt := (select count(*) from public.order_items where order_id = v_o);
  perform pg_temp.bad(pg_temp.own(format($q$insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select %s, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = %s$q$, v_o, v_sok)),
                      'ORDER_ITEMS_LOCKED', 'добавление позиции после списания');
  perform pg_temp.bad(pg_temp.own(format('update public.order_items set quantity = 5 where order_id = %s', v_o)), 'ORDER_ITEMS_LOCKED', 'изменение количества после списания');
  perform pg_temp.bad(pg_temp.own(format('update public.order_items set menu_item_id = %s where order_id = %s', v_sok, v_o)), 'ORDER_ITEMS_LOCKED', 'замена блюда после списания');
  perform pg_temp.ok(pg_temp.nmov() = n0 and pg_temp.stock('М21-мука') = m0 and (select count(*) from public.order_items where order_id = v_o) = v_cnt
                     and (select quantity from public.order_items where order_id = v_o) = 2, 'состав и склад не изменились после всех отказов');
  begin update public.order_items set menu_item_id = null where order_id = v_o; perform pg_temp.ok((select menu_item_id is null from public.order_items where order_id = v_o), 'обнуление ссылки (удаление блюда, миграция 15) разрешено'); raise exception using errcode = 'XR001'; exception when sqlstate 'XR001' then null; end;
  begin delete from public.order_items where order_id = v_o; perform pg_temp.ok(not exists (select 1 from public.order_items where order_id = v_o), 'удаление позиций (purge, миграция 10) не блокируется'); raise exception using errcode = 'XR001'; exception when sqlstate 'XR001' then null; end;
  perform pg_temp.ok((select count(*) from public.order_items where order_id = v_o) = v_cnt, 'проверочные удаления откатились');
  raise notice 'ТЕСТ 12 (состав заказа после списания): OK';
end $t$;

-- ---------- 13. Возвраты и потери: частичный возврат, лимит, повтор, ключ с другим содержимым ----------
do $t$
declare v_o bigint := (select v::bigint from ctx where k = 'm21o1'); v_o2 bigint; k uuid := pg_temp.u('m21-ret'); n0 integer; m0 numeric; j jsonb; l_ok text;
begin
  v_o2 := pg_temp.place21('m21-o3', 1);
  m0 := pg_temp.stock('М21-мука');
  l_ok := format('[{"product_id":%s,"qty":0.05}]', pg_temp.pid('М21-мука'));
  -- частичный возврат
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'первая причина')::text$q$, v_o, k, l_ok)), 'частичный возврат');
  perform pg_temp.ok(not (j ->> 'duplicate')::boolean and pg_temp.stock('М21-мука') = m0 + 0.05 and pg_temp.net21(v_o, 'М21-мука') = 0.35, 'возвращено 0.05 кг: остаток вырос, к возврату осталось 0.35');
  perform pg_temp.ok((select count(*) from public.stock_movements where kind = 'return' and op_key = k) = 1 and (select reason from public.stock_movements where kind = 'return' and op_key = k) = 'первая причина'
                     and (select unit_cost from public.stock_movements where kind = 'return' and op_key = k) = 80, 'движение возврата: причина, цена исходной продажи, ссылка на заказ');
  n0 := pg_temp.nmov();
  -- повтор с тем же содержимым
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'первая причина')::text$q$, v_o, k, l_ok)), 'повтор возврата');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0 and pg_temp.stock('М21-мука') = m0 + 0.05, 'повтор: duplicate, движений нет');
  -- тот же ключ с другим содержимым
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'первая причина')::text$q$, v_o, k, format('[{"product_id":%s,"qty":0.06}]', pg_temp.pid('М21-мука')))), 'IDEMPOTENCY_KEY_REUSED', 'другое количество');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'другая причина')::text$q$, v_o, k, l_ok)), 'IDEMPOTENCY_KEY_REUSED', 'другая причина');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'первая причина')::text$q$, v_o2, k, l_ok)), 'IDEMPOTENCY_KEY_REUSED', 'другой заказ');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'первая причина')::text$q$, v_o, k, format('[{"product_id":%s,"qty":1}]', pg_temp.pid('М21-яйцо')))), 'IDEMPOTENCY_KEY_REUSED', 'другой товар');
  perform pg_temp.ok(pg_temp.nmov() = n0 and pg_temp.stock('М21-мука') = m0 + 0.05, 'отказы по ключу ничего не изменили');
  -- слишком точное количество отклоняется и не занимает ключ
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'слишком точно')::text$q$, v_o, pg_temp.u('m21-tiny'), format('[{"product_id":%s,"qty":0.0000004}]', pg_temp.pid('М21-мука')))), 'INVALID_LINE', 'количество с 7 знаками');
  perform pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'нормально')::text$q$, v_o, pg_temp.u('m21-tiny'), format('[{"product_id":%s,"qty":0.01}]', pg_temp.pid('М21-мука')))), 'тот же ключ с корректным содержимым после отказа');
  -- лимит: осталось 0.34; больше нельзя, ровно остаток можно
  m0 := pg_temp.stock('М21-мука'); n0 := pg_temp.nmov();
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'сверх проданного')::text$q$, v_o, pg_temp.u('m21-over'), format('[{"product_id":%s,"qty":0.340001}]', pg_temp.pid('М21-мука')))), 'RETURN_EXCEEDS', 'возврат сверх проданного (граница +0.000001)');
  perform pg_temp.ok(pg_temp.nmov() = n0 and pg_temp.stock('М21-мука') = m0, 'отказ RETURN_EXCEEDS ничего не изменил');
  perform pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'остаток муки')::text$q$, v_o, pg_temp.u('m21-rest'), format('[{"product_id":%s,"qty":0.34}]', pg_temp.pid('М21-мука')))), 'возврат ровно остатка');
  perform pg_temp.ok(pg_temp.net21(v_o, 'М21-мука') = 0 and pg_temp.stock('М21-мука') = m0 + 0.34, 'мука по заказу возвращена полностью, не больше проданного');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'ещё раз')::text$q$, v_o, pg_temp.u('m21-again'), format('[{"product_id":%s,"qty":0.000001}]', pg_temp.pid('М21-мука')))), 'RETURN_EXCEEDS', 'после полного возврата вернуть нечего');
  -- потери
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 10, 'порча партии')::text$q$, pg_temp.u('m21-w'), pg_temp.pid('М21-сахар'))), 'потери');
  perform pg_temp.ok(not (j ->> 'duplicate')::boolean and pg_temp.nmov() = n0 + 1 and (select reason from public.stock_movements where kind = 'loss' and op_key = pg_temp.u('m21-w')) = 'порча партии', 'потери: одно движение с причиной');
  perform pg_temp.ok((pg_temp.good(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 10, 'порча партии')::text$q$, pg_temp.u('m21-w'), pg_temp.pid('М21-сахар'))), 'повтор потерь') ->> 'duplicate')::boolean and pg_temp.nmov() = n0 + 1, 'повтор потерь: duplicate, движений нет');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 20, 'порча партии')::text$q$, pg_temp.u('m21-w'), pg_temp.pid('М21-сахар'))), 'IDEMPOTENCY_KEY_REUSED', 'потери: другое количество');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 10, 'порча партии')::text$q$, pg_temp.u('m21-w'), pg_temp.pid('М21-мука'))), 'IDEMPOTENCY_KEY_REUSED', 'потери: другой товар');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 10, 'иная причина')::text$q$, pg_temp.u('m21-w'), pg_temp.pid('М21-сахар'))), 'IDEMPOTENCY_KEY_REUSED', 'потери: другая причина');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 1000000, 'слишком много')::text$q$, pg_temp.u('m21-w2'), pg_temp.pid('М21-сахар'))), 'INSUFFICIENT_STOCK', 'потери больше остатка');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 0.0000001, 'слишком точно')::text$q$, pg_temp.u('m21-w3'), pg_temp.pid('М21-сахар'))), 'INVALID_LINE', 'потери: 7 знаков');
  perform pg_temp.ok(pg_temp.nmov() = n0 + 1, 'все отказы по потерям ничего не записали');
  raise notice 'ТЕСТ 13 (возвраты и потери: лимит, повтор, ключ с другим содержимым): OK';
end $t$;

-- ---------- 14. Рецептура: замена целиком (без объединения), атомарность отказа, любой порядок строк ----------
do $t$
declare v_it bigint := pg_temp.did('М21-пирог'); v_m bigint := pg_temp.pid('М21-мука'); v_e bigint := pg_temp.pid('М21-яйцо'); v_s bigint := pg_temp.pid('М21-сахар'); j jsonb; before text;
begin
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_it, format('[{"product_id":%s,"qty":100,"unit":"г"},{"product_id":%s,"qty":1,"unit":"шт"}]', v_m, v_e))), 'набор A: мука, яйцо');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_it, format('[{"product_id":%s,"qty":30,"unit":"г"}]', v_s))), 'набор B: сахар');
  perform pg_temp.ok((select count(*) from public.recipe_lines where menu_item_id = v_it) = 1 and exists (select 1 from public.recipe_lines where menu_item_id = v_it and product_id = v_s), 'последовательная замена: остался только набор B (без объединения A + B)');
  -- строки в обратном порядке product_id принимаются (обработка идёт по возрастанию, чтобы блокировки товаров были в стабильном порядке)
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_it, format('[{"product_id":%s,"qty":30,"unit":"г"},{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":100,"unit":"г"}]', v_s, v_e, v_m))), 'строки в обратном порядке');
  perform pg_temp.ok((select count(*) from public.recipe_lines where menu_item_id = v_it) = 3, 'сохранены все три строки независимо от порядка');
  -- отказ атомарен: неверная строка среди верных не оставляет частичной замены
  before := (select string_agg(product_id || ':' || qty || ':' || unit, ',' order by product_id) from public.recipe_lines where menu_item_id = v_it);
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_it, format('[{"product_id":%s,"qty":5,"unit":"г"},{"product_id":999999,"qty":1,"unit":"г"}]', v_s))), 'INVALID_LINE', 'неверный товар среди верных строк');
  perform pg_temp.ok((select string_agg(product_id || ':' || qty || ':' || unit, ',' order by product_id) from public.recipe_lines where menu_item_id = v_it) = before, 'после отказа прежний рецепт на месте без изменений');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, '[]'::jsonb)::text$q$, 999999999)), 'ITEM_NOT_FOUND', 'блюда нет — рецепт не создаётся');
  perform pg_temp.ok((select count(*) from public.recipe_lines) = (select count(*) from public.recipe_lines rl where rl.menu_item_id in (select id from public.menu_items)), 'в таблице нет строк несуществующих блюд');
  raise notice 'ТЕСТ 14 (замена рецепта целиком, порядок строк, атомарность отказа): OK';
end $t$;

-- ---------- 15. Окончательное удаление заказа с невозвращённым остатком (известное ограничение M7: поведение зафиксировано, логика НЕ менялась) ----------
do $t$
declare v_o bigint; j jsonb; n0 integer; m0 numeric;
begin
  v_o := pg_temp.place21('m21-purge', 1);
  perform pg_temp.good(pg_temp.kit(format($q$select public.set_station_status(%s, 'kitchen', 'preparing')::text$q$, v_o)), 'кухня: готовится');
  perform pg_temp.good(pg_temp.kit(format($q$select public.set_station_status(%s, 'kitchen', 'ready')::text$q$, v_o)), 'кухня: готово');
  perform pg_temp.good(pg_temp.cas(format($q$select public.set_order_status(%s, 'completed')::text$q$, v_o)), 'выдан');
  perform pg_temp.good(pg_temp.cas(format('select public.delete_order(%s)::text', v_o)), 'в удалённые');
  m0 := pg_temp.stock('М21-мука'); n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format('select public.admin_purge_order(%s)::text', v_o)), 'окончательное удаление заказа, по которому остаток не возвращался');
  perform pg_temp.ok(not exists (select 1 from public.orders where id = v_o) and not exists (select 1 from public.order_stock_ops where order_id = v_o), 'заказ и отметки склада удалены');
  perform pg_temp.ok((select count(*) from public.stock_movements where order_id = v_o) = 3 and pg_temp.nmov() = n0 and pg_temp.stock('М21-мука') = m0, 'движения журнала остались (номер заказа без внешнего ключа), остаток не менялся');
  perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сверка журнала') = '[]'::jsonb, 'журнал сходится с остатками после удаления заказа');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'возврат после удаления')::text$q$, v_o, pg_temp.u('m21-after-purge'), format('[{"product_id":%s,"qty":0.1}]', pg_temp.pid('М21-мука')))), 'ORDER_NOT_FOUND',
                      'ИЗВЕСТНОЕ ОГРАНИЧЕНИЕ M7: после удаления заказа вернуть остаток по нему нельзя (только поправкой admin_stock_adjust)');
  raise notice 'ТЕСТ 15 (удаление заказа с невозвращённым остатком, ограничение M7 зафиксировано): OK';
end $t$;

select 'ВСЕ ПРОВЕРКИ МИГРАЦИИ 21 ПРОЙДЕНЫ';
rollback;
