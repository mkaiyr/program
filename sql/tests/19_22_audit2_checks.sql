-- =====================================================================
-- Проверки исправлений второго аудита (D1–D9) миграций 19–22. НИЧЕГО НЕ СОХРАНЯЕТ: одна транзакция, в конце rollback.
-- Только ТЕСТОВАЯ база с миграциями 01–16, 18, 19, 20, 21, 22 и ПУСТЫМИ складом, каталогом и заказами (названия товаров и блюд взяты свои).
-- Вызываются реальные функции под ролями (admin, cashier, kitchen) и внутренние — от имени владельца базы. Успех: последняя строка 'ВСЕ ПРОВЕРКИ ИСПРАВЛЕНИЙ АУДИТА (D1–D9) ПРОЙДЕНЫ'.
-- Параллельные сценарии (одновременный возврат, две инвентаризации, одинаковый ключ из двух сеансов) — в warehouse/concurrency_checks.sh.
-- ВНИМАНИЕ: этот файл НЕ ЗАПУСКАЛСЯ автором (запуск SQL не разрешён).
-- =====================================================================
\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned
begin;
\ir warehouse/helpers.sql

-- Служебные помощники этого файла
create function pg_temp.own(p_sql text) returns text language plpgsql as $$
declare v text; d text;
begin
  begin
    execute p_sql into v;
    return 'OK|' || coalesce(v, '');
  exception when others then
    get stacked diagnostics d = pg_exception_detail;
    return 'ERR|' || sqlstate || '|' || sqlerrm || '|' || coalesce(d, '');
  end;
end $$;
create function pg_temp.state(p_res text, p_state text, p_msg text) returns void language plpgsql as $$
begin
  if p_res not like 'ERR|' || p_state || '|%' then raise exception 'FAIL: % — ожидался sqlstate %, получено %', p_msg, p_state, p_res; end if;
end $$;
create function pg_temp.prod(p_name text, p_unit text) returns bigint language sql as $$
  select (pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(null, jsonb_build_object('name', %L, 'unit', %L))::text$q$, p_name, p_unit)), 'товар ' || p_name) ->> 'product_id')::bigint $$;
create function pg_temp.seed(p_name text, p_qty numeric) returns void language sql as $$
  select set_config('request.jwt.claims', '', true);   -- служебное движение: без пользователя (claims остаются в транзакции после вызовов под ролями)
  select public._stock_post(pg_temp.pid(p_name), p_qty, 'count', null, null, null, 'начальный остаток (тест)', null) $$;
create function pg_temp.place(p_key text, p_json text) returns bigint language sql as $$
  select (pg_temp.good(pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u(p_key), p_json)), 'заказ ' || p_key) ->> 'order_id')::bigint $$;
create function pg_temp.blin(p_n integer) returns text language sql as $$
  select format('[{"menu_item_id":%s,"quantity":%s,"expected_price":1000}]', pg_temp.did('Блин'), p_n) $$;
create function pg_temp.net(p_order bigint, p_product text) returns numeric language sql as $$
  select coalesce(-sum(delta), 0) from public.stock_movements where order_id = p_order and product_id = pg_temp.pid(p_product) and kind in ('sale', 'cancel', 'return') $$;
create function pg_temp.sup(p_name text) returns bigint language sql as $$
  select (pg_temp.good(pg_temp.adm(format($q$select public.admin_save_supplier(null, jsonb_build_object('name', %L))::text$q$, p_name)), 'поставщик') ->> 'supplier_id')::bigint $$;
create function pg_temp.rcpt(p_key text, p_sup bigint, p_date text, p_lines text) returns text language sql as $$
  select pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, %s, null, %L::jsonb)::text$q$, pg_temp.u(p_key), p_sup, p_date, p_lines)) $$;
create function pg_temp.line(p_product text, p_qty text, p_unit text, p_price text) returns text language sql as $$
  select format('[{"product_id":%s,"qty":%s,"unit":"%s","unit_price":%s}]', pg_temp.pid(p_product), p_qty, p_unit, p_price) $$;

-- ---------- Подготовка ----------
select pg_temp.prod('Мука', 'кг'), pg_temp.prod('Яйцо', 'шт'), pg_temp.prod('Сахар', 'г');
select pg_temp.seed('Мука', 50), pg_temp.seed('Яйцо', 100), pg_temp.seed('Сахар', 5000);
update public.stock_products set purchase_price = case name when 'Мука' then 80 when 'Сахар' then 0.5 end where name in ('Мука', 'Сахар');   -- у яйца цены НЕТ (для D5)
insert into public.menu_items (name, category, price, station) values ('Блин', 'СКЛАД-ТЕСТ', 1000, 'kitchen'), ('Сок', 'СКЛАД-ТЕСТ', 500, 'bar'), ('Тест-блюдо', 'СКЛАД-ТЕСТ', 100, 'kitchen');
select pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('Блин'),
  format('[{"product_id":%s,"qty":200,"unit":"г"},{"product_id":%s,"qty":2,"unit":"шт"},{"product_id":%s,"qty":10,"unit":"г"}]', pg_temp.pid('Мука'), pg_temp.pid('Яйцо'), pg_temp.pid('Сахар')))), 'рецепт блина');

-- =====================================================================
-- D1. Смена единицы товара при ссылках; перепроверка при подтверждении накладной
-- =====================================================================
do $t$
declare p1 bigint; p2 bigint; p3 bigint; p4 bigint; v_sup bigint; v_r bigint; v_c bigint; j jsonb; n0 integer; r text; v_item bigint := pg_temp.did('Тест-блюдо');
begin
  -- обычный случай: товар без ссылок и движений — единицу менять можно
  p1 := pg_temp.prod('D1-свободный', 'кг');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, p1)), 'смена единицы без ссылок');
  perform pg_temp.ok((select unit from public.stock_products where id = p1) = 'г', 'единица изменилась');
  -- граничный: та же единица (в том числе синоним) со ссылками не считается сменой
  p2 := pg_temp.prod('D1-рецепт', 'кг');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_item, format('[{"product_id":%s,"qty":100,"unit":"г"}]', p2))), 'рецепт со ссылкой на товар');
  r := pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"КГ "}'::jsonb)::text$q$, p2));
  perform pg_temp.good(r, 'та же единица в другом написании — не смена');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, p2)), 'UNIT_IN_USE', 'смена единицы при наличии рецептуры');
  perform pg_temp.ok((select unit from public.stock_products where id = p2) = 'кг', 'единица осталась прежней');
  -- и прямым UPDATE (в обход функции) — тоже отказ: защита в базе
  perform pg_temp.bad(pg_temp.own(format('update public.stock_products set unit = ''г'' where id = %s', p2)), 'UNIT_IN_USE', 'прямой UPDATE при наличии рецептуры');
  -- после очистки рецепта смена возможна
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, '[]'::jsonb)::text$q$, v_item)), 'очистка рецепта');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, p2)), 'смена единицы после очистки рецепта');
  -- черновик накладной
  v_sup := pg_temp.sup('D1-поставщик');
  p3 := pg_temp.prod('D1-накладная', 'кг');
  j := pg_temp.good(pg_temp.rcpt('d1-r1', v_sup, 'null', pg_temp.line('D1-накладная', '2', 'кг', '100')), 'черновик накладной');
  v_r := (j ->> 'receipt_id')::bigint;
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, p3)), 'UNIT_IN_USE', 'смена единицы при черновике накладной');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, 'не нужна')::text$q$, v_r)), 'отмена черновика');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, p3)), 'после отмены черновика смена возможна');
  -- черновик инвентаризации
  p4 := pg_temp.prod('D1-инвентаризация', 'кг');
  v_c := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'д1')::text$q$, pg_temp.u('d1-c1'))), 'инвентаризация') ->> 'count_id')::bigint;
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, 0, null)::text$q$, v_c, p4)), 'строка инвентаризации');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, p4)), 'UNIT_IN_USE', 'смена единицы при черновике инвентаризации');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_count(%s, 'не нужна')::text$q$, v_c)), 'отмена инвентаризации');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, p4)), 'после отмены инвентаризации смена возможна');
  -- движения: единица заблокирована (UNIT_LOCKED), в том числе прямым UPDATE
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, pg_temp.pid('Мука'))), 'UNIT_LOCKED', 'у Муки есть движения (и рецепт блина): смена запрещена');
  perform pg_temp.bad(pg_temp.own(format('update public.stock_products set unit = ''г'' where id = %s', pg_temp.pid('Яйцо'))), 'UNIT_LOCKED', 'смена единицы при движениях');
  raise notice 'D1 (смена единицы при ссылках): OK';
end $t$;

do $t$
declare p bigint; v_sup bigint; v_r bigint; n0 integer; j jsonb;
begin
  -- перепроверка при подтверждении: единица товара изменена в обход защиты (владелец базы отключает триггер) → RECEIPT_STALE, ничего не проведено
  v_sup := pg_temp.sup('D1b-поставщик');
  p := pg_temp.prod('D1b-мука', 'кг');
  v_r := (pg_temp.good(pg_temp.rcpt('d1b-r1', v_sup, 'null', pg_temp.line('D1b-мука', '2', 'кг', '100')), 'черновик') ->> 'receipt_id')::bigint;
  alter table public.stock_products disable trigger stock_products_a_unit_guard;
  update public.stock_products set unit = 'г' where id = p;
  alter table public.stock_products enable trigger stock_products_a_unit_guard;
  n0 := pg_temp.nmov();
  perform pg_temp.bad(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_r)), 'RECEIPT_STALE', 'единица товара изменилась после ввода строки');
  perform pg_temp.ok(pg_temp.nmov() = n0 and pg_temp.stock('D1b-мука') = 0 and (select status from public.stock_receipts where id = v_r) = 'draft', 'ничего не проведено, накладная осталась черновиком');
  -- повторное сохранение черновика пересчитывает строки под текущую единицу — подтверждение проходит
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_update_receipt_draft(%s, %s, null, null, null, %L::jsonb)::text$q$, v_r, v_sup, pg_temp.line('D1b-мука', '2', 'кг', '100'))), 'пересохранение черновика');
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_r)), 'подтверждение после пересохранения');
  perform pg_temp.ok(pg_temp.stock('D1b-мука') = 2000, 'приход 2 кг = 2000 г (единица хранения — граммы)');
  -- товар деактивирован после ввода
  p := pg_temp.prod('D1c-товар', 'кг');
  v_r := (pg_temp.good(pg_temp.rcpt('d1c-r1', v_sup, 'null', pg_temp.line('D1c-товар', '1', 'кг', '10')), 'черновик') ->> 'receipt_id')::bigint;
  update public.stock_products set active = false where id = p;
  perform pg_temp.bad(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_r)), 'PRODUCT_INACTIVE', 'товар деактивирован после ввода строки');
  perform pg_temp.ok(pg_temp.stock('D1c-товар') = 0, 'остаток не изменился');
  -- поставщик деактивирован после ввода
  p := pg_temp.prod('D1d-товар', 'кг');
  v_r := (pg_temp.good(pg_temp.rcpt('d1d-r1', v_sup, 'null', pg_temp.line('D1d-товар', '1', 'кг', '10')), 'черновик') ->> 'receipt_id')::bigint;
  update public.suppliers set active = false where id = v_sup;
  perform pg_temp.bad(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_r)), 'SUPPLIER_INACTIVE', 'поставщик деактивирован');
  update public.suppliers set active = true where id = v_sup;
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_r)), 'подтверждение при активном поставщике');
  -- повтор подтверждения ничего не меняет
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_r)), 'повтор подтверждения');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0, 'повторное подтверждение: duplicate, движений нет');
  raise notice 'D1 (перепроверка при подтверждении): OK';
end $t$;

-- =====================================================================
-- D2. _stock_apply_sale: аннулированные и удалённые заказы; заказы сайта
-- =====================================================================
do $t$
declare v_o bigint; v_web bigint; v_web2 bigint; v_del bigint; n0 integer; r text; v_blin bigint := pg_temp.did('Блин'); v_st bigint; m0 numeric;
begin
  -- обычная кассовая продажа: источник 'pos' по умолчанию, списание в момент оформления
  v_o := pg_temp.place('d2-o1', pg_temp.blin(1));
  perform pg_temp.ok((select source from public.orders where id = v_o) = 'pos', 'заказ кассы — source = pos по умолчанию');
  -- аннулированный кассовый заказ (автовозврат уже был) нельзя «списать» повторно
  perform pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'ошибка кассира')::text$q$, v_o)), 'аннулирование до приготовления');
  n0 := pg_temp.nmov();
  delete from public.order_stock_ops where order_id = v_o and kind = 'sale';     -- имитация «заказ без записи о списании» (владелец базы)
  perform pg_temp.bad(pg_temp.own(format('select public._stock_apply_sale(%s)', v_o)), 'ORDER_NOT_SELLABLE', 'списание аннулированного заказа');
  perform pg_temp.ok(pg_temp.nmov() = n0 and not exists (select 1 from public.order_stock_ops where order_id = v_o and kind = 'sale'), 'аннулированный заказ не списан, записи о списании нет');
  perform pg_temp.bad(pg_temp.own('select public._stock_apply_sale(999999999)'), 'ORDER_NOT_FOUND', 'нет заказа');
  -- заказ сайта: при создании не списывается; принятие списывает ровно один раз
  m0 := pg_temp.stock('Мука');
  insert into public.orders (cashier_id, client_request_id, subtotal, service_percent, service_amount, total, source) values ('00000000-0000-4000-8000-0000000000c1', gen_random_uuid(), 1000, 0, 0, 1000, 'web') returning id into v_web;
  insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select v_web, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = v_blin;
  insert into public.order_stations (order_id, station) values (v_web, 'kitchen');
  perform pg_temp.ok(pg_temp.stock('Мука') = m0, 'заказ сайта при создании склад не меняет');
  -- нельзя перевести в «готовится» без принятия (без обхода проверок склада)
  perform pg_temp.bad(pg_temp.own(format($q$update public.order_stations set status = 'preparing' where order_id = %s$q$, v_web)), 'WEB_ORDER_NOT_ACCEPTED', 'приготовление непринятого заказа сайта');
  perform pg_temp.bad(pg_temp.own(format($q$update public.orders set source = 'pos' where id = %s$q$, v_web)), 'ORDER_SOURCE_IMMUTABLE', 'смена источника заказа');
  perform public._stock_apply_sale(v_web);
  perform pg_temp.ok(pg_temp.stock('Мука') = m0 - 0.2, 'принятие списало 0.2 кг муки');
  n0 := pg_temp.nmov();
  perform public._stock_apply_sale(v_web);
  perform pg_temp.ok(pg_temp.nmov() = n0, 'повторное принятие не списывает');
  update public.order_stations set status = 'preparing' where order_id = v_web;
  perform pg_temp.ok((select status from public.order_stations where order_id = v_web) = 'preparing', 'после принятия приготовление разрешено');
  -- заказ сайта, аннулированный до принятия: списание отклоняется, остаток не меняется
  insert into public.orders (cashier_id, client_request_id, subtotal, service_percent, service_amount, total, source) values ('00000000-0000-4000-8000-0000000000c1', gen_random_uuid(), 1000, 0, 0, 1000, 'web') returning id into v_web2;
  insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select v_web2, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = v_blin;
  perform pg_temp.good(pg_temp.adm(format($q$select public.void_order(%s, 'клиент отказался')::text$q$, v_web2)), 'аннулирование заказа сайта до принятия');
  m0 := pg_temp.stock('Мука'); n0 := pg_temp.nmov();
  perform pg_temp.bad(pg_temp.own(format('select public._stock_apply_sale(%s)', v_web2)), 'ORDER_NOT_SELLABLE', 'принятие аннулированного заказа сайта');
  perform pg_temp.ok(pg_temp.stock('Мука') = m0 and pg_temp.nmov() = n0, 'остаток не изменился');
  -- удалённый заказ (завершённый и отправленный в удалённые)
  insert into public.orders (cashier_id, client_request_id, subtotal, service_percent, service_amount, total, source, status) values ('00000000-0000-4000-8000-0000000000c1', gen_random_uuid(), 1000, 0, 0, 1000, 'web', 'completed') returning id into v_del;
  insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select v_del, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = v_blin;
  update public.orders set deleted_at = now(), deleted_by = '00000000-0000-4000-8000-0000000000a1' where id = v_del;
  perform pg_temp.bad(pg_temp.own(format('select public._stock_apply_sale(%s)', v_del)), 'ORDER_NOT_SELLABLE', 'принятие удалённого заказа');
  raise notice 'D2 (аннулированные, удалённые, заказы сайта): OK';
end $t$;

-- =====================================================================
-- D3. Возвраты и автоотмена: согласованный порядок блокировок, атомарная проверка возвращённого
-- =====================================================================
do $t$
declare v_o bigint; v_o2 bigint; j jsonb; n0 integer; r text; k_a uuid := pg_temp.u('d3-a'); k_b uuid := pg_temp.u('d3-b'); k_c uuid := pg_temp.u('d3-c'); m0 numeric := pg_temp.stock('Мука');
begin
  -- A. ручной возврат ДО аннулирования, затем автоотмена: вместе возвращено ровно списанное
  v_o := pg_temp.place('d3-o1', pg_temp.blin(3));                 -- 0.6 кг муки, 6 яиц, 30 г сахара
  perform pg_temp.ok(pg_temp.net(v_o, 'Мука') = 0.6 and pg_temp.net(v_o, 'Яйцо') = 6 and pg_temp.net(v_o, 'Сахар') = 30, 'списано по рецепту');
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'часть муки не вскрыта')::text$q$, v_o, k_a,
        format('[{"product_id":%s,"qty":0.1}]', pg_temp.pid('Мука')))), 'ручной возврат до аннулирования');
  perform pg_temp.ok(not (j ->> 'duplicate')::boolean and pg_temp.net(v_o, 'Мука') = 0.5, 'ручной возврат 0.1 кг');
  perform pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'гость ушёл')::text$q$, v_o)), 'аннулирование до приготовления');
  perform pg_temp.ok(pg_temp.net(v_o, 'Мука') = 0 and pg_temp.net(v_o, 'Яйцо') = 0 and pg_temp.net(v_o, 'Сахар') = 0, 'автоотмена вернула только остаток: по каждому товару чистое списание = 0');
  perform pg_temp.ok(pg_temp.stock('Мука') = m0, 'остаток муки вернулся к исходному, без излишка');
  perform pg_temp.ok((select count(*) from public.stock_movements where order_id = v_o and kind = 'cancel' and product_id = pg_temp.pid('Мука')) = 1 and
                     (select delta from public.stock_movements where order_id = v_o and kind = 'cancel' and product_id = pg_temp.pid('Мука')) = 0.5, 'автоотмена вернула 0.5 кг (а не 0.6)');
  -- повтор того же возврата (тот же ключ и содержимое) — duplicate, после автоотмены тоже
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'часть муки не вскрыта')::text$q$, v_o, k_a, format('[{"product_id":%s,"qty":0.1}]', pg_temp.pid('Мука')))), 'повтор возврата');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0, 'повтор: duplicate, движений нет');
  -- новый возврат после автоотмены: возвращать нечего
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'попытка после автоотмены')::text$q$, v_o, k_b, format('[{"product_id":%s,"qty":0.000001}]', pg_temp.pid('Мука')))), 'RETURN_EXCEEDS', 'возврат после автоотмены (граница: 1 миллионная)');
  -- B. приготовление началось: автовозврата нет, ручные возвраты суммарно не больше списанного
  v_o2 := pg_temp.place('d3-o2', pg_temp.blin(2));                -- 0.4 кг муки
  perform pg_temp.good(pg_temp.kit(format($q$select public.set_station_status(%s, 'kitchen', 'preparing')::text$q$, v_o2)), 'начало приготовления');
  perform pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'гость отказался')::text$q$, v_o2)), 'аннулирование после начала приготовления');
  perform pg_temp.ok(pg_temp.net(v_o2, 'Мука') = 0.4 and not exists (select 1 from public.stock_movements where order_id = v_o2 and kind = 'cancel'), 'автовозврата нет');
  perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', v_o2)), 'сведения') ->> 'manual_required')::boolean, 'требуется ручное решение');
  perform pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'мука не вскрыта')::text$q$, v_o2, k_b, format('[{"product_id":%s,"qty":0.3}]', pg_temp.pid('Мука')))), 'возврат 0.3');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'ещё мука')::text$q$, v_o2, k_c, format('[{"product_id":%s,"qty":0.2}]', pg_temp.pid('Мука')))), 'RETURN_EXCEEDS', 'суммарно больше списанного (0.3 + 0.2 > 0.4)');
  perform pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'остаток муки')::text$q$, v_o2, k_c, format('[{"product_id":%s,"qty":0.1}]', pg_temp.pid('Мука')))), 'возврат точного остатка (граница)');
  perform pg_temp.ok(pg_temp.net(v_o2, 'Мука') = 0, 'мука по заказу возвращена полностью');
  -- одна и та же строка дважды в запросе суммируется и проверяется как одна: 3 + 2 > 4 списанных яиц
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'две строки')::text$q$, v_o2, pg_temp.u('d3-d'),
        format('[{"product_id":%1$s,"qty":3},{"product_id":%1$s,"qty":2}]', pg_temp.pid('Яйцо')))), 'RETURN_EXCEEDS', 'две строки одного товара суммируются');
  raise notice 'D3 (возвраты и автоотмена): OK';
end $t$;

-- =====================================================================
-- D4. Пересекающиеся инвентаризации
-- =====================================================================
do $t$
declare p bigint; ca bigint; cb bigint; cc bigint; ce bigint; cf bigint; j jsonb; n0 integer;
begin
  -- сценарий аудита: остаток 8; две инвентаризации вносят факт 10; после подтверждения первой вторая НЕ должна добавить ещё +2
  p := pg_temp.prod('D4-крупа', 'кг'); perform pg_temp.seed('D4-крупа', 8);
  ca := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'A')::text$q$, pg_temp.u('d4-a'))), 'A') ->> 'count_id')::bigint;
  cb := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'B')::text$q$, pg_temp.u('d4-b'))), 'B') ->> 'count_id')::bigint;
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, 10, 'пересчёт A')::text$q$, ca, p)), 'строка A');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, 10, 'пересчёт B')::text$q$, cb, p)), 'строка B');
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', ca)), 'подтверждение A');
  perform pg_temp.ok(pg_temp.stock('D4-крупа') = 10, 'после A остаток 10');
  n0 := pg_temp.nmov();
  perform pg_temp.bad(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', cb)), 'COUNT_SUPERSEDED', 'вторая инвентаризация по тому же товару устарела');
  perform pg_temp.ok(pg_temp.stock('D4-крупа') = 10 and pg_temp.nmov() = n0 and (select status from public.stock_counts where id = cb) = 'draft', 'остаток 10 (не 12), движений нет, B осталась черновиком');
  -- повторный ввод факта обновляет «остаток на момент ввода» — подтверждение проходит без двойной корректировки
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, 10, 'пересчёт B')::text$q$, cb, p)), 'повторный ввод B');
  perform pg_temp.ok((j ->> 'expected_at_entry')::numeric = 10, 'остаток на момент повторного ввода — 10');
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', cb)), 'подтверждение B после повторного ввода');
  perform pg_temp.ok((j ->> 'adjusted')::int = 0 and pg_temp.stock('D4-крупа') = 10, 'расхождений нет, остаток 10');
  -- повтор подтверждения A — duplicate, остаток не меняется
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', ca)), 'повтор подтверждения A');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.stock('D4-крупа') = 10, 'повтор: duplicate, остаток 10');
  -- граница: продажа и приход ПОСЛЕ ввода факта не теряются (итог = факт + последующие движения)
  p := pg_temp.prod('D4-крупа2', 'кг'); perform pg_temp.seed('D4-крупа2', 20);
  cc := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'C')::text$q$, pg_temp.u('d4-c'))), 'C') ->> 'count_id')::bigint;
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, 15, 'бой')::text$q$, cc, p)), 'строка C (факт 15, было 20)');
  perform public._stock_post(p, -2, 'sale', null, null, null, 'продажа после ввода факта (тест)', null);
  perform public._stock_post(p, 1, 'adjust', null, null, pg_temp.u('d4-adj'), 'поправка после ввода факта (тест)', null);
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', cc)), 'подтверждение C');
  perform pg_temp.ok(pg_temp.stock('D4-крупа2') = 14, 'итог = факт 15 − продажа 2 + поправка 1 = 14');
  -- независимые товары в пересекающихся документах не мешают друг другу
  perform pg_temp.prod('D4-крупа3', 'кг'); perform pg_temp.prod('D4-крупа4', 'кг');
  ce := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'E')::text$q$, pg_temp.u('d4-e'))), 'E') ->> 'count_id')::bigint;
  cf := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'F')::text$q$, pg_temp.u('d4-f'))), 'F') ->> 'count_id')::bigint;
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, 5, 'начальный остаток')::text$q$, ce, pg_temp.pid('D4-крупа3'))), 'E');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, 7, 'начальный остаток')::text$q$, cf, pg_temp.pid('D4-крупа4'))), 'F');
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', ce)), 'E подтверждена');
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', cf)), 'F подтверждена');
  perform pg_temp.ok(pg_temp.stock('D4-крупа3') = 5 and pg_temp.stock('D4-крупа4') = 7, 'разные товары — оба документа проведены');
  raise notice 'D4 (пересекающиеся инвентаризации): OK';
end $t$;

-- =====================================================================
-- D5. Закупочная цена: отмена, даты, точность, отсутствие цены; метод расчёта
-- =====================================================================
do $t$
declare v_sup bigint := pg_temp.sup('D5-поставщик'); a bigint; b bigint; c bigint; j jsonb; r text; v_o bigint;
begin
  -- единственная подтверждённая закупка отменена → цена NULL, в истории — запись с price IS NULL
  perform pg_temp.prod('D5-соль', 'кг');
  a := (pg_temp.good(pg_temp.rcpt('d5-a', v_sup, 'null', pg_temp.line('D5-соль', '3', 'кг', '120')), 'накладная') ->> 'receipt_id')::bigint;
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', a)), 'подтверждение');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'D5-соль') = 120, 'цена 120 за кг');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, 'ошибка ввода')::text$q$, a)), 'отмена единственной накладной');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'D5-соль') is null, 'цена стала NULL, а не устаревшие 120');
  perform pg_temp.ok((select count(*) from public.stock_price_history where product_id = pg_temp.pid('D5-соль') and source = 'receipt_cancel' and price is null) = 1, 'в истории записано обнуление');
  r := pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, 'ошибка ввода')::text$q$, a));      -- повторная отмена: ничего не меняет
  perform pg_temp.ok((pg_temp.good(r, 'повторная отмена') ->> 'duplicate')::boolean and (select count(*) from public.stock_price_history where product_id = pg_temp.pid('D5-соль') and source = 'receipt_cancel') = 1, 'повторная отмена не пишет историю');
  -- ручная цена и накладные: правило «свежая запись побеждает», после отмены возвращается действующая
  perform pg_temp.prod('D5-мука', 'г');
  perform pg_temp.good(pg_temp.rcpt('d5-b0', v_sup, 'null', pg_temp.line('D5-мука', '1', 'кг', '1.2345')), 'накладная 1.2345 за кг') ;
  a := (select max(id) from public.stock_receipts);
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', a)), 'подтверждение');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'D5-мука') = 0.0012345, 'цена за г = 0.0012345 (8 знаков, без потери точности)');
  perform pg_temp.ok((select price_storage from public.stock_receipt_lines where receipt_id = a) = 0.0012345, 'в строке накладной цена за единицу хранения 0.0012345');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_purchase_price(%s, 0.002, 'ручная цена')::text$q$, pg_temp.pid('D5-мука'))), 'ручная цена');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'D5-мука') = 0.002, 'ручная цена действует');
  perform pg_temp.good(pg_temp.rcpt('d5-b1', v_sup, 'null', pg_temp.line('D5-мука', '1', 'кг', '3')), 'накладная 2');
  b := (select max(id) from public.stock_receipts);
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', b)), 'подтверждение 2');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'D5-мука') = 0.003, 'более свежая запись (накладная того же дня) действует');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, 'не принято')::text$q$, b)), 'отмена накладной 2');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'D5-мука') = 0.002, 'после отмены вернулась действующая ручная цена');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_purchase_price(%s, 0.123456789, 'девять знаков')::text$q$, pg_temp.pid('D5-мука'))), 'INVALID_DATA', 'цена с более чем 8 знаками');
  -- недопустимые даты документа: граница окна [сегодня − 366; сегодня + 1]
  perform pg_temp.bad(pg_temp.rcpt('d5-d1', v_sup, 'current_date + 2', pg_temp.line('D5-соль', '1', 'кг', '1')), 'INVALID_DOC_DATE', 'дата позже завтрашней');
  perform pg_temp.good(pg_temp.rcpt('d5-d2', v_sup, 'current_date + 1', pg_temp.line('D5-соль', '1', 'кг', '1')), 'завтра — допустимо (граница)');
  perform pg_temp.good(pg_temp.rcpt('d5-d3', v_sup, 'current_date - 366', pg_temp.line('D5-соль', '1', 'кг', '1')), '366 дней назад — допустимо (граница)');
  perform pg_temp.bad(pg_temp.rcpt('d5-d4', v_sup, 'current_date - 367', pg_temp.line('D5-соль', '1', 'кг', '1')), 'INVALID_DOC_DATE', '367 дней назад');
  perform pg_temp.bad(pg_temp.rcpt('d5-d5', v_sup, $$'2099-01-01'$$, pg_temp.line('D5-соль', '1', 'кг', '1')), 'INVALID_DOC_DATE', 'дата 2099 года не заморозит цену');
  -- точность ввода
  perform pg_temp.bad(pg_temp.rcpt('d5-p1', v_sup, 'null', pg_temp.line('D5-соль', '1', 'кг', '1.23456')), 'INVALID_LINE', 'цена с 5 знаками');
  perform pg_temp.bad(pg_temp.rcpt('d5-p2', v_sup, 'null', pg_temp.line('D5-соль', '0.0000001', 'кг', '1')), 'INVALID_LINE', 'количество с 7 знаками');
  perform pg_temp.prod('D5-кг', 'кг');
  perform pg_temp.bad(pg_temp.rcpt('d5-p3', v_sup, 'null', pg_temp.line('D5-кг', '1.234567', 'г', '1')), 'INVALID_LINE', '1.234567 г в кг теряет знаки');
  perform pg_temp.good(pg_temp.rcpt('d5-p4', v_sup, 'null', pg_temp.line('D5-кг', '1.5', 'г', '1')), '1.5 г = 0.0015 кг — без потерь (граница)');
  -- отсутствие цены при продаже: продажа проходит, предупреждение no_price, unit_cost = NULL (у яйца цены нет)
  v_o := pg_temp.place('d5-sale', pg_temp.blin(1));
  j := pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', v_o)), 'сведения о заказе');
  perform pg_temp.ok(j -> 'warning' -> 'no_price' = '["Яйцо"]'::jsonb and (j ->> 'deducted')::boolean, 'предупреждение no_price: Яйцо; списание выполнено');
  perform pg_temp.ok((select unit_cost from public.stock_movements where order_id = v_o and kind = 'sale' and product_id = pg_temp.pid('Яйцо')) is null
                     and (select unit_cost from public.stock_movements where order_id = v_o and kind = 'sale' and product_id = pg_temp.pid('Мука')) = 80, 'unit_cost: у яйца NULL, у муки — цена на момент продажи (80)');
  raise notice 'D5 (закупочная цена, даты, точность, нет цены): OK';
end $t$;

-- =====================================================================
-- D6. Позиции заказа неизменяемы после списания
-- =====================================================================
do $t$
declare v_o bigint; v_web bigint; n0 integer; v_blin bigint := pg_temp.did('Блин'); v_sok bigint := pg_temp.did('Сок'); j jsonb; m0 numeric := pg_temp.stock('Мука');
begin
  v_o := pg_temp.place('d6-o1', pg_temp.blin(1));
  n0 := pg_temp.nmov();
  perform pg_temp.bad(pg_temp.own(format($q$insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select %s, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = %s$q$, v_o, v_sok)),
                      'ORDER_ITEMS_LOCKED', 'добавление позиции после списания');
  perform pg_temp.bad(pg_temp.own(format('update public.order_items set quantity = 5 where order_id = %s', v_o)), 'ORDER_ITEMS_LOCKED', 'изменение количества после списания');
  perform pg_temp.bad(pg_temp.own(format('update public.order_items set menu_item_id = %s where order_id = %s', v_sok, v_o)), 'ORDER_ITEMS_LOCKED', 'замена блюда после списания');
  perform pg_temp.ok(pg_temp.nmov() = n0 and pg_temp.stock('Мука') = m0 - 0.2, 'склад не менялся, позиций по-прежнему одна');
  -- граница: обнуление ссылки (как при окончательном удалении блюда, миграция 15) и удаление позиций разрешены
  begin update public.order_items set menu_item_id = null where order_id = v_o; perform pg_temp.ok((select menu_item_id is null from public.order_items where order_id = v_o), 'обнуление ссылки разрешено'); raise exception using errcode = 'XR001'; exception when sqlstate 'XR001' then null; end;
  begin delete from public.order_items where order_id = v_o; perform pg_temp.ok(not exists (select 1 from public.order_items where order_id = v_o), 'удаление позиций не блокируется (purge)'); raise exception using errcode = 'XR001'; exception when sqlstate 'XR001' then null; end;
  -- повтор оформления (тот же идентификатор) не добавляет позиций и не списывает
  j := pg_temp.good(pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('d6-o1'), pg_temp.blin(1))), 'повтор оформления');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and (select count(*) from public.order_items where order_id = v_o) = 1 and pg_temp.nmov() = n0, 'повтор: duplicate, позиция одна, движений нет');
  -- заказ сайта: до принятия позиции можно добавлять несколькими операторами, после принятия — нельзя
  insert into public.orders (cashier_id, client_request_id, subtotal, service_percent, service_amount, total, source) values ('00000000-0000-4000-8000-0000000000c1', gen_random_uuid(), 1500, 0, 0, 1500, 'web') returning id into v_web;
  insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select v_web, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = v_blin;
  insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select v_web, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = v_sok;
  perform pg_temp.ok((select count(*) from public.order_items where order_id = v_web) = 2, 'до принятия заказа сайта позиции добавляются');
  perform public._stock_apply_sale(v_web);
  perform pg_temp.bad(pg_temp.own(format($q$insert into public.order_items (order_id, menu_item_id, item_name, unit_price, quantity, station, item_code) select %s, m.id, m.name, m.price, 1, m.station, m.code from public.menu_items m where m.id = %s$q$, v_web, v_sok)),
                      'ORDER_ITEMS_LOCKED', 'добавление позиции в принятый заказ сайта');
  raise notice 'D6 (позиции после списания): OK';
end $t$;

-- =====================================================================
-- D7. Автор, причина и ссылка у каждого движения
-- =====================================================================
do $t$
declare v_o bigint; j jsonb; p bigint := pg_temp.pid('Мука'); r text;
begin
  v_o := pg_temp.place('d7-o1', pg_temp.blin(1));
  perform pg_temp.ok(not exists (select 1 from public.stock_movements where reason is null or length(btrim(reason)) < 3), 'во всём журнале нет движений без причины');
  perform pg_temp.ok((select count(*) from public.stock_movements where order_id = v_o and kind = 'sale' and actor = '00000000-0000-4000-8000-0000000000c1' and actor_kind = 'user'
                         and reason = 'продажа по заказу №' || v_o::text) = 3, 'продажа: автор — кассир, причина со ссылкой на заказ, order_id заполнен (3 товара)');
  perform pg_temp.ok((select actor is null and actor_kind = 'system' from public.stock_movements where reason = 'начальный остаток (тест)' order by id limit 1), 'служебное действие без пользователя помечено как system');
  perform pg_temp.ok((select count(*) from public.stock_movements where kind = 'receipt' and ref_id is null) = 0 and (select count(*) from public.stock_movements where kind = 'count' and ref_id is null and reason <> 'начальный остаток (тест)') = 0
                     and (select count(*) from public.stock_movements where kind in ('sale', 'cancel') and order_id is null and reason like '%заказ%') = 0, 'ссылка на документ есть у приходов, инвентаризаций, продаж и отмен');
  -- пустая причина у внутренней функции заменяется системной по виду движения
  perform public._stock_post(p, 1, 'loss', null, null, null, '   ', null);
  perform pg_temp.ok((select reason from public.stock_movements where kind = 'loss' and product_id = p order by id desc limit 1) = 'списание потерь', 'пустая причина → системная причина по виду движения');
  -- ограничения таблицы: автор и вид согласованы, причина обязательна
  perform pg_temp.state(pg_temp.own($q$insert into public.stock_movements (product_id, delta, balance_after, kind, reason, actor, actor_kind) select id, 1, 1, 'adjust', 'тест причина', null, 'user' from public.stock_products limit 1$q$), '23514', 'actor_kind = user без актора');
  perform pg_temp.state(pg_temp.own($q$insert into public.stock_movements (product_id, delta, balance_after, kind, reason, actor_kind) select id, 1, 1, 'adjust', 'ab', 'system' from public.stock_products limit 1$q$), '23514', 'причина короче 3 знаков');
  perform pg_temp.state(pg_temp.own($q$insert into public.stock_movements (product_id, delta, balance_after, kind, reason, actor_kind, op_key) select id, 1, 1, 'adjust', 'тест причина', 'system', gen_random_uuid() from public.stock_products limit 1$q$), '23514', 'ключ операции без отпечатка');
  j := pg_temp.good(pg_temp.adm(format('select public.stock_product_history(%s, 5)::text', p)), 'история товара');
  perform pg_temp.ok((j -> 0) ? 'actor_kind' and (j -> 0) ? 'reason', 'история товара возвращает автора, вид автора и причину');
  raise notice 'D7 (автор, причина, ссылка): OK';
end $t$;

-- =====================================================================
-- D8. Ключ идемпотентности привязан к содержимому
-- =====================================================================
do $t$
declare v_o bigint; v_o2 bigint; k uuid := pg_temp.u('d8-ret'); n0 integer; j jsonb; v_sup bigint := pg_temp.sup('D8-поставщик'); r text; ca bigint;
begin
  v_o := pg_temp.place('d8-o1', pg_temp.blin(2)); v_o2 := pg_temp.place('d8-o2', pg_temp.blin(1));
  -- возврат: тот же ключ и содержимое — duplicate; иное содержимое — IDEMPOTENCY_KEY_REUSED
  perform pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'первая причина')::text$q$, v_o, k, format('[{"product_id":%s,"qty":0.05}]', pg_temp.pid('Мука')))), 'возврат');
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'первая причина')::text$q$, v_o, k, format('[{"product_id":%s,"qty":0.05}]', pg_temp.pid('Мука')))), 'повтор');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0, 'то же содержимое → duplicate');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'первая причина')::text$q$, v_o, k, format('[{"product_id":%s,"qty":0.06}]', pg_temp.pid('Мука')))), 'IDEMPOTENCY_KEY_REUSED', 'другое количество');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'другая причина')::text$q$, v_o, k, format('[{"product_id":%s,"qty":0.05}]', pg_temp.pid('Мука')))), 'IDEMPOTENCY_KEY_REUSED', 'другая причина');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'первая причина')::text$q$, v_o2, k, format('[{"product_id":%s,"qty":0.05}]', pg_temp.pid('Мука')))), 'IDEMPOTENCY_KEY_REUSED', 'другой заказ');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'первая причина')::text$q$, v_o, k, format('[{"product_id":%s,"qty":1}]', pg_temp.pid('Яйцо')))), 'IDEMPOTENCY_KEY_REUSED', 'другой товар');
  perform pg_temp.ok(pg_temp.nmov() = n0, 'ни одна из ошибочных попыток не изменила журнал');
  -- граница: количество с 7 знаками отклоняется и НЕ «занимает» ключ
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'слишком точно')::text$q$, v_o, pg_temp.u('d8-tiny'), format('[{"product_id":%s,"qty":0.0000004}]', pg_temp.pid('Мука')))), 'INVALID_LINE', 'количество с 7 знаками');
  perform pg_temp.good(pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, 'нормально')::text$q$, v_o, pg_temp.u('d8-tiny'), format('[{"product_id":%s,"qty":0.01}]', pg_temp.pid('Мука')))), 'тот же ключ с корректным содержимым после отказа');
  -- потери
  perform pg_temp.good(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 10, 'порча партии')::text$q$, pg_temp.u('d8-w'), pg_temp.pid('Сахар'))), 'потери');
  n0 := pg_temp.nmov();
  perform pg_temp.ok((pg_temp.good(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 10, 'порча партии')::text$q$, pg_temp.u('d8-w'), pg_temp.pid('Сахар'))), 'повтор потерь') ->> 'duplicate')::boolean and pg_temp.nmov() = n0, 'потери: то же содержимое → duplicate');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 20, 'порча партии')::text$q$, pg_temp.u('d8-w'), pg_temp.pid('Сахар'))), 'IDEMPOTENCY_KEY_REUSED', 'потери: другое количество');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 10, 'порча партии')::text$q$, pg_temp.u('d8-w'), pg_temp.pid('Мука'))), 'IDEMPOTENCY_KEY_REUSED', 'потери: другой товар');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 10, 'иная причина')::text$q$, pg_temp.u('d8-w'), pg_temp.pid('Сахар'))), 'IDEMPOTENCY_KEY_REUSED', 'потери: другая причина');
  -- корректировка
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, 5, 'найден остаток')::text$q$, pg_temp.u('d8-a'), pg_temp.pid('Сахар'))), 'корректировка');
  n0 := pg_temp.nmov();
  perform pg_temp.ok((pg_temp.good(pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, 5, 'найден остаток')::text$q$, pg_temp.u('d8-a'), pg_temp.pid('Сахар'))), 'повтор') ->> 'duplicate')::boolean and pg_temp.nmov() = n0, 'корректировка: то же содержимое → duplicate');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, 6, 'найден остаток')::text$q$, pg_temp.u('d8-a'), pg_temp.pid('Сахар'))), 'IDEMPOTENCY_KEY_REUSED', 'корректировка: другая дельта');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, 5, 'найден остаток')::text$q$, pg_temp.u('d8-a'), pg_temp.pid('Яйцо'))), 'IDEMPOTENCY_KEY_REUSED', 'корректировка: другой товар');
  -- накладная: тот же идентификатор формы с другим содержимым
  perform pg_temp.good(pg_temp.rcpt('d8-rc', v_sup, 'null', pg_temp.line('Сахар', '1', 'кг', '500')), 'накладная');
  perform pg_temp.ok((pg_temp.good(pg_temp.rcpt('d8-rc', v_sup, 'null', pg_temp.line('Сахар', '1', 'кг', '500')), 'повтор накладной') ->> 'duplicate')::boolean and (select count(*) from public.stock_receipts where request_hash is not null) >= 1, 'накладная: то же содержимое → duplicate');
  perform pg_temp.bad(pg_temp.rcpt('d8-rc', v_sup, 'null', pg_temp.line('Сахар', '2', 'кг', '500')), 'IDEMPOTENCY_KEY_REUSED', 'накладная: другое количество');
  perform pg_temp.bad(pg_temp.rcpt('d8-rc', v_sup, 'current_date - 1', pg_temp.line('Сахар', '1', 'кг', '500')), 'IDEMPOTENCY_KEY_REUSED', 'накладная: другая дата');
  -- инвентаризация
  ca := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'первая заметка')::text$q$, pg_temp.u('d8-cn'))), 'инвентаризация') ->> 'count_id')::bigint;
  perform pg_temp.ok((pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'первая заметка')::text$q$, pg_temp.u('d8-cn'))), 'повтор') ->> 'duplicate')::boolean, 'инвентаризация: то же содержимое → duplicate');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'другая заметка')::text$q$, pg_temp.u('d8-cn'))), 'IDEMPOTENCY_KEY_REUSED', 'инвентаризация: другая заметка');
  raise notice 'D8 (ключ идемпотентности и содержимое): OK';
end $t$;

-- =====================================================================
-- D9. Единицы: нормализация, неизменяемый справочник, строгая точность
-- =====================================================================
do $t$
declare p bigint; j jsonb; v_item bigint := pg_temp.did('Тест-блюдо'); v_sup bigint := pg_temp.sup('D9-поставщик'); cnt bigint;
begin
  -- нормализация: регистр и пробелы не важны, «шт» = «шт.»
  p := (pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"D9-нормализация","unit":" КГ "}'::jsonb)::text$q$), 'товар с единицей КГ') ->> 'product_id')::bigint;
  perform pg_temp.ok((select unit from public.stock_products where id = p) = 'кг', 'единица " КГ " сохранена как «кг»');
  perform pg_temp.ok(public.convert_qty(1, 'КГ', 'Г') = 1000 and public.convert_qty(3, 'Шт', 'шт.') = 3, 'пересчёт не зависит от регистра; «Шт» = «шт.»');
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"D9-штуки","unit":"шт"}'::jsonb)::text$q$), 'шт без точки');
  perform pg_temp.ok((select unit from public.stock_products where name = 'D9-штуки') = 'шт.', '«шт» хранится как «шт.»');
  -- добавление единиц: строгие проверки
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_add_unit('МГ', 'mass', 0.001)::text$q$), 'INVALID_DATA', 'код в верхнем регистре');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_add_unit('шт', 'count', 5)::text$q$), 'INVALID_DATA', '«шт» занято синонимом');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_add_unit(' мг', 'mass', 0.001)::text$q$), 'INVALID_DATA', 'пробел в коде');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_add_unit('мкг', 'mass', 0.0000000001)::text$q$), 'INVALID_DATA', 'коэффициент с 10 знаками (молча округлился бы до нуля)');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_add_unit('мкг', 'mass', 0.0000000004)::text$q$), 'INVALID_DATA', 'коэффициент меньше 0.000000001');
  perform pg_temp.good(pg_temp.adm($q$select public.admin_add_unit('мкг', 'mass', 0.000000001)::text$q$), 'минимальный допустимый коэффициент (граница)');
  perform pg_temp.good(pg_temp.adm($q$select public.admin_add_unit('пачка', 'count', 10)::text$q$), 'пачка = 10 шт.');
  perform pg_temp.ok(public.convert_qty(2.5, 'пачка', 'шт.') = 25, '2.5 пачки = 25 шт.');
  -- справочник неизменяем даже для владельца базы
  perform pg_temp.bad(pg_temp.own($q$update public.stock_units set to_base = 2 where code = 'г'$q$), 'UNITS_ARE_IMMUTABLE', 'смена коэффициента');
  perform pg_temp.bad(pg_temp.own($q$update public.stock_units set code = 'грамм' where code = 'г'$q$), 'UNITS_ARE_IMMUTABLE', 'переименование единицы');
  perform pg_temp.bad(pg_temp.own($q$delete from public.stock_units where code = 'пачка'$q$), 'UNITS_ARE_IMMUTABLE', 'удаление единицы');
  -- TRUNCATE не выполняется (справочник связан внешними ключами: без CASCADE PostgreSQL откажет раньше триггера, а CASCADE затронул бы другие таблицы); проверяется по каталогу
  perform pg_temp.ok(exists (select 1 from pg_trigger where tgrelid = 'public.stock_units'::regclass and tgname = 'stock_units_a_no_truncate' and tgenabled = 'O'
                              and (tgtype & 32) <> 0 and (tgtype & 2) <> 0 and (tgtype & 1) = 0), 'защита от TRUNCATE справочника: включённый триггер BEFORE TRUNCATE уровня оператора (по каталогу; само выполнение TRUNCATE не проверяется)');
  perform pg_temp.ok((select to_base from public.stock_units where code = 'г') = 1 and (select count(*) from public.stock_units) = 7, 'справочник не изменился (5 стандартных + мкг + пачка)');
  perform pg_temp.state(pg_temp.own($q$insert into public.stock_units (code, dimension, to_base) values ('КГ2', 'mass', 5)$q$), '23514', 'код в верхнем регистре на уровне таблицы');
  perform pg_temp.state(pg_temp.own($q$insert into public.stock_units (code, dimension, to_base) values ('шт', 'count', 5)$q$), '23514', '«шт» на уровне таблицы');
  -- строгая точность ввода (больше 6 знаков не округляется молча)
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_item, format('[{"product_id":%s,"qty":0.0000001,"unit":"кг"}]', p))), 'INVALID_LINE', 'рецепт: количество с 7 знаками');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_item, format('[{"product_id":%s,"qty":0.000001,"unit":"кг"}]', p))), 'рецепт: ровно 6 знаков (граница)');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, '[]'::jsonb)::text$q$, v_item)), 'очистка');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"D9-мин","unit":"кг","min_stock":0.0000001}'::jsonb)::text$q$), 'INVALID_DATA', 'минимальный остаток с 7 знаками');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, 0.0000001, 'слишком точно')::text$q$, pg_temp.u('d9-w'), pg_temp.pid('Сахар'))), 'INVALID_LINE', 'потери: 7 знаков');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, 0.0000001, 'слишком точно')::text$q$, pg_temp.u('d9-a'), pg_temp.pid('Сахар'))), 'INVALID_LINE', 'корректировка: 7 знаков');
  cnt := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'д9')::text$q$, pg_temp.u('d9-c'))), 'инвентаризация') ->> 'count_id')::bigint;
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, 1.0000001, 'слишком точно')::text$q$, cnt, p)), 'INVALID_DATA', 'инвентаризация: факт с 7 знаками');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, 1.000001, 'ровно 6 знаков')::text$q$, cnt, p)), 'инвентаризация: 6 знаков (граница)');
  -- несовместимые единицы
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_item, format('[{"product_id":%s,"qty":1,"unit":"мл"}]', p))), 'UNIT_MISMATCH', 'мл для товара в кг');
  perform pg_temp.bad(pg_temp.rcpt('d9-um', v_sup, 'null', pg_temp.line('D9-нормализация', '1', 'шт', '1')), 'UNIT_MISMATCH', 'накладная: штуки для товара в кг');
  perform pg_temp.bad(pg_temp.own($q$select public.convert_qty(1, 'л', 'кг')$q$), 'UNIT_MISMATCH', 'л → кг');
  perform pg_temp.bad(pg_temp.own($q$select public.convert_qty(1, 'ведро', 'л')$q$), 'UNKNOWN_UNIT', 'неизвестная единица');
  -- точная сумма расхода: 36 порций по 1 шт. при хранении «дюжинами» = ровно 3
  perform pg_temp.good(pg_temp.adm($q$select public.admin_add_unit('дюжина', 'count', 12)::text$q$), 'дюжина = 12 шт.');
  p := pg_temp.prod('D9-яйца', 'дюжина'); perform pg_temp.seed('D9-яйца', 2);
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, v_item, format('[{"product_id":%s,"qty":1,"unit":"шт"}]', p))), 'рецепт: 1 шт. на порцию, склад в дюжинах');
  j := pg_temp.good(pg_temp.adm(format($q$select public.stock_check_items('[{"menu_item_id":%s,"quantity":36}]'::jsonb)::text$q$, v_item)), 'проверка корзины');
  perform pg_temp.ok((j ->> 'blocked')::boolean and (j -> 'short' -> 0 ->> 'need')::numeric = 3 and (j -> 'short' -> 0 ->> 'have')::numeric = 2, '36 порций по 1 шт. = ровно 3 дюжины (нужно 3, есть 2)');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, '[]'::jsonb)::text$q$, v_item)), 'очистка рецепта');
  raise notice 'D9 (единицы и точность): OK';
end $t$;

-- ---------- Итоговые инварианты ----------
do $t$
begin
  perform pg_temp.ok(not exists (select 1 from public.stock_products where stock < 0), 'отрицательных остатков нет');
  perform pg_temp.ok(not exists (select 1 from public.stock_products p where p.stock <> coalesce((select sum(delta) from public.stock_movements m where m.product_id = p.id), 0)), 'журнал сходится с остатками');
  perform pg_temp.ok(not exists (select 1 from public.stock_movements where reason is null or length(btrim(reason)) < 3 or actor_kind not in ('user', 'system')), 'у всех движений есть причина и вид автора');
end $t$;

select 'ВСЕ ПРОВЕРКИ ИСПРАВЛЕНИЙ АУДИТА (D1–D9) ПРОЙДЕНЫ';
rollback;
