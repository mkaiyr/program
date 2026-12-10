-- =====================================================================
-- Проверки миграции 19 (складское ядро). НИЧЕГО НЕ СОХРАНЯЕТ: одна транзакция, в конце rollback. Только ТЕСТОВАЯ база с миграциями 01–16, 18, 19.
-- Вызывает реальные функции под ролями (claims + set local role). Успех: последняя строка 'ВСЕ ПРОВЕРКИ МИГРАЦИИ 19 ПРОЙДЕНЫ'.
-- =====================================================================
\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned
begin;
\ir warehouse/helpers.sql

-- ---------- 1. Единицы измерения и пересчёт ----------
do $t$
declare v numeric; r text;
begin
  perform pg_temp.ok(public.convert_qty(1.5, 'кг', 'г') = 1500, '1.5 кг = 1500 г');
  perform pg_temp.ok(public.convert_qty(250, 'мл', 'л') = 0.25, '250 мл = 0.25 л');
  perform pg_temp.ok(public.convert_qty(3, 'шт', 'шт.') = 3, 'шт и шт. — одна единица');
  perform pg_temp.ok(public.convert_qty(0.0004, 'кг', 'г') = 0.4, '0.0004 кг = 0.4 г');
  perform pg_temp.ok(public.convert_qty(0.0004, 'г', 'кг') = 0, 'результат округляется до 6 знаков');
  perform pg_temp.ok(public.convert_qty(1.2345675, 'кг', 'кг') = 1.234568, 'округление: половина вверх');
  begin v := public.convert_qty(1, 'кг', 'шт'); raise exception 'FAIL: кг→шт принято'; exception when others then perform pg_temp.ok(sqlerrm = 'UNIT_MISMATCH', 'кг→шт: ' || sqlerrm); end;
  begin v := public.convert_qty(1, 'л', 'г'); raise exception 'FAIL: л→г принято'; exception when others then perform pg_temp.ok(sqlerrm = 'UNIT_MISMATCH', 'л→г: ' || sqlerrm); end;
  begin v := public.convert_qty(1, 'фунт', 'г'); raise exception 'FAIL: фунт принят'; exception when others then perform pg_temp.ok(sqlerrm = 'UNKNOWN_UNIT', 'фунт: ' || sqlerrm); end;
  perform pg_temp.ok((select count(*) from public.stock_units) = 5, 'в справочнике 5 единиц');
  -- администратор добавляет единицу; повтор и вторая базовая единица величины отклоняются
  perform pg_temp.good(pg_temp.adm($q$select public.admin_add_unit('мг', 'mass', 0.001)::text$q$), 'добавление мг');
  perform pg_temp.ok(public.convert_qty(500, 'мг', 'г') = 0.5, '500 мг = 0.5 г');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_add_unit('мг', 'mass', 0.001)::text$q$), 'UNIT_EXISTS', 'повтор единицы');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_add_unit('грамм2', 'mass', 1)::text$q$), 'UNIT_EXISTS', 'вторая базовая единица массы');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_add_unit('ящик', 'weight', 5)::text$q$), 'INVALID_DATA', 'неверная величина');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_add_unit('ящик', 'count', 0)::text$q$), 'INVALID_DATA', 'нулевой коэффициент');
  perform pg_temp.bad(pg_temp.cas($q$select public.admin_add_unit('ящик', 'count', 12)::text$q$), 'ADMIN_REQUIRED', 'кассир добавляет единицу');
  perform pg_temp.ok(jsonb_array_length(pg_temp.good(pg_temp.adm('select public.admin_list_units()::text'), 'список единиц')) = 6, 'в списке 6 единиц');
  raise notice 'ТЕСТ 1 (единицы и пересчёт): OK';
end $t$;

-- ---------- 2. Категории, товары, связь с каталогом ----------
do $t$
declare r jsonb; v_cat bigint; v_p bigint;
begin
  r := pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_category(null, '{"name":"Мясо","sort":2}'::jsonb)::text$q$), 'категория');
  v_cat := (r ->> 'category_id')::bigint;
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_category(null, '{"name":"мясо"}'::jsonb)::text$q$), 'CATEGORY_NAME_TAKEN', 'категория без учёта регистра');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_category(null, '{"sort":1}'::jsonb)::text$q$), 'INVALID_DATA', 'категория без названия');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_category(999999, '{"name":"X"}'::jsonb)::text$q$), 'CATEGORY_NOT_FOUND', 'нет такой категории');
  insert into public.ingredients (id, name) values ('t_beef', 'говядина');
  -- создание товара
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Говядина"}'::jsonb)::text$q$), 'INVALID_DATA', 'нет единицы');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Говядина","unit":"фунт"}'::jsonb)::text$q$), 'UNKNOWN_UNIT', 'неизвестная единица');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Говядина","unit":"кг","category_id":999999}'::jsonb)::text$q$), 'CATEGORY_NOT_FOUND', 'нет категории');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Говядина","unit":"кг","catalog_ingredient_id":"nope"}'::jsonb)::text$q$), 'INGREDIENT_NOT_FOUND', 'нет состава каталога');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Говядина","unit":"кг","min_stock":-1}'::jsonb)::text$q$), 'INVALID_DATA', 'отрицательный минимум');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Говядина","unit":"кг","min_stock":"5"}'::jsonb)::text$q$), 'INVALID_DATA', 'минимум строкой');
  perform pg_temp.ok(not exists (select 1 from public.stock_products), 'неудачные попытки не создали товаров');
  r := pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(null, %L::jsonb)::text$q$, json_build_object('name', 'Говядина', 'unit', 'кг', 'category_id', v_cat, 'min_stock', 2.5, 'catalog_ingredient_id', 't_beef')::text)), 'товар');
  v_p := (r ->> 'product_id')::bigint;
  insert into ctx values ('beef', v_p::text);
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"говядина","unit":"г"}'::jsonb)::text$q$), 'PRODUCT_NAME_TAKEN', 'название без учёта регистра');
  perform pg_temp.ok((select (stock, purchase_price, min_stock, catalog_ingredient_id) is not distinct from (0::numeric, null::numeric, 2.5::numeric, 't_beef'::text) from public.stock_products where id = v_p), 'начальные значения товара');
  -- закупочная цена здесь не редактируется
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"purchase_price":999,"note":"заметка"}'::jsonb)::text$q$, v_p)), 'изменение с ценой в данных');
  perform pg_temp.ok((select purchase_price is null and note = 'заметка' from public.stock_products where id = v_p), 'закупочная цена не изменилась, заметка сохранилась');
  -- единицу хранения можно менять, пока нет движений; после первого движения — нельзя
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'смена единицы без движений');
  perform public._stock_post(v_p, 1000, 'count', null, null, null, 'начальный остаток', null);
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"кг"}'::jsonb)::text$q$, v_p)), 'UNIT_LOCKED', 'смена единицы после движений');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г","name":"Говядина вырезка"}'::jsonb)::text$q$, v_p)), 'та же единица допустима');
  -- список и «низкий остаток»: min_stock > 0 и stock <= min_stock
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"min_stock":1500}'::jsonb)::text$q$, v_p)), 'минимум 1500');
  perform pg_temp.ok(jsonb_array_length(pg_temp.good(pg_temp.adm('select public.stock_products_list(true)::text'), 'низкие остатки')) = 1, 'остаток 1000 ≤ минимума 1500 — низкий');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"min_stock":0}'::jsonb)::text$q$, v_p)), 'минимум 0');
  perform pg_temp.ok(jsonb_array_length(pg_temp.good(pg_temp.adm('select public.stock_products_list(true)::text'), 'низкие остатки')) = 0, 'минимум 0 — товар не «низкий» (нулевой минимум отключён)');
  perform pg_temp.ok(jsonb_array_length(pg_temp.good(pg_temp.adm('select public.stock_products_list(false)::text'), 'все товары')) = 1, 'список: один товар');
  raise notice 'ТЕСТ 2 (категории, товары, связь с каталогом, единица хранения): OK';
end $t$;

-- ---------- 3. Журнал движений: неизменяемость, остаток не ниже нуля, нулевые движения, ключи операций ----------
do $t$
declare v_p bigint; v_before integer; r text; v_ok boolean;
begin
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Сыр","unit":"г"}'::jsonb)::text$q$), 'товар');
  v_p := pg_temp.pid('Сыр');
  perform public._stock_post(v_p, 500, 'count', null, null, null, 'начальный остаток', 12.5);
  perform pg_temp.ok((select (delta, balance_after, kind, unit_cost) is not distinct from (500::numeric, 500::numeric, 'count'::text, 12.5::numeric) from public.stock_movements where product_id = v_p), 'движение: delta, balance_after, цена');
  -- остаток не ниже нуля; в сообщении только название (без количеств)
  begin
    perform public._stock_post(v_p, -500.000001, 'sale', null, null, null, null, null);
    raise exception 'FAIL: остаток ушёл ниже нуля';
  exception when others then
    perform pg_temp.ok(sqlerrm = 'INSUFFICIENT_STOCK', 'нехватка: ' || sqlerrm);
    get stacked diagnostics r = pg_exception_detail;
    perform pg_temp.ok(r = 'Сыр', 'в detail только название товара: ' || r);
  end;
  perform pg_temp.ok(pg_temp.stock('Сыр') = 500, 'остаток не изменился после отказа');
  perform public._stock_post(v_p, -500, 'loss', null, null, null, 'порча', null);
  perform pg_temp.ok(pg_temp.stock('Сыр') = 0, 'можно довести до нуля');
  -- нулевое движение (после округления до 6 знаков) не записывается
  v_before := pg_temp.nmov();
  perform public._stock_post(v_p, 0.0000004, 'adjust', null, null, null, 'ничтожно мало', null);
  perform pg_temp.ok(pg_temp.nmov() = v_before, 'нулевое движение не записано');
  -- ключ операции защищает от повтора на уровне базы
  perform public._stock_post(v_p, 10, 'adjust', null, null, pg_temp.u('k1'), 'поправка', null);
  begin
    perform public._stock_post(v_p, 10, 'adjust', null, null, pg_temp.u('k1'), 'поправка', null);
    raise exception 'FAIL: повтор с тем же ключом прошёл';
  exception when unique_violation then null; end;
  perform pg_temp.ok(pg_temp.stock('Сыр') = 10, 'повтор с тем же ключом не изменил остаток');
  -- журнал неизменяем (владелец базы тоже не может)
  begin update public.stock_movements set reason = 'взлом'; raise exception 'FAIL: UPDATE прошёл'; exception when others then perform pg_temp.ok(sqlerrm = 'LEDGER_IS_APPEND_ONLY', 'UPDATE: ' || sqlerrm); end;
  begin delete from public.stock_movements; raise exception 'FAIL: DELETE прошёл'; exception when others then perform pg_temp.ok(sqlerrm = 'LEDGER_IS_APPEND_ONLY', 'DELETE: ' || sqlerrm); end;
  begin truncate public.stock_movements; raise exception 'FAIL: TRUNCATE прошёл'; exception when others then perform pg_temp.ok(sqlerrm = 'LEDGER_IS_APPEND_ONLY', 'TRUNCATE: ' || sqlerrm); end;
  -- остаток вручную ниже нуля невозможен на уровне таблицы
  begin update public.stock_products set stock = -1 where id = v_p; raise exception 'FAIL: отрицательный остаток записан'; exception when check_violation then null; end;
  -- сверка журнала: сходится, а при ручной порче остатка — показывает расхождение
  perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сверка') = '[]'::jsonb, 'журнал сходится с остатками');
  update public.stock_products set stock = stock + 1 where id = v_p;
  perform pg_temp.ok(jsonb_array_length(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сверка после порчи')) = 1, 'ручная порча остатка обнаружена сверкой');
  -- история товара
  perform pg_temp.ok(jsonb_array_length(pg_temp.good(pg_temp.adm(format('select public.stock_product_history(%s)::text', v_p)), 'история')) = 3, 'в истории 3 движения (приход, списание, поправка)');
  perform pg_temp.bad(pg_temp.adm('select public.stock_product_history(999999)::text'), 'PRODUCT_NOT_FOUND', 'история несуществующего товара');
  raise notice 'ТЕСТ 3 (журнал движений): OK';
end $t$;

-- ---------- 4. Поставщики и контакты ----------
do $t$
declare r jsonb; v_s bigint; v_s2 bigint; v_c bigint;
begin
  r := pg_temp.good(pg_temp.adm($q$select public.admin_save_supplier(null, '{"name":"ТОО Мясокомбинат","comment":"основной"}'::jsonb)::text$q$), 'поставщик');
  v_s := (r ->> 'supplier_id')::bigint;
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_supplier(null, '{"name":"тоо мясокомбинат"}'::jsonb)::text$q$), 'SUPPLIER_NAME_TAKEN', 'название без учёта регистра');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_supplier(999999, '{"name":"X"}'::jsonb)::text$q$), 'SUPPLIER_NOT_FOUND', 'нет поставщика');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_supplier_contact(%s, null, '{"kind":"fax","value":"1"}'::jsonb)::text$q$, v_s)), 'INVALID_DATA', 'неверный вид контакта');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_supplier_contact(%s, null, '{"kind":"phone"}'::jsonb)::text$q$, v_s)), 'INVALID_DATA', 'контакт без значения');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_save_supplier_contact(999999, null, '{"kind":"phone","value":"1"}'::jsonb)::text$q$), 'SUPPLIER_NOT_FOUND', 'контакт несуществующему поставщику');
  r := pg_temp.good(pg_temp.adm(format($q$select public.admin_save_supplier_contact(%s, null, '{"kind":"phone","value":"+7 700 000 00 00","note":"менеджер"}'::jsonb)::text$q$, v_s)), 'контакт');
  v_c := (r ->> 'contact_id')::bigint;
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_supplier_contact(%s, null, '{"kind":"email","value":"zakaz@example.invalid"}'::jsonb)::text$q$, v_s)), 'второй контакт');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_supplier_contact(%s, %s, '{"value":"+7 700 111 11 11"}'::jsonb)::text$q$, v_s, v_c)), 'изменение контакта');
  -- контакт принадлежит первому поставщику; обращение к нему через ВТОРОГО, реально существующего поставщика (идентификатор из фактического создания) — CONTACT_NOT_FOUND, а не SUPPLIER_NOT_FOUND
  r := pg_temp.good(pg_temp.adm($q$select public.admin_save_supplier(null, '{"name":"ИП Второй поставщик"}'::jsonb)::text$q$), 'второй поставщик');
  v_s2 := (r ->> 'supplier_id')::bigint;
  perform pg_temp.ok(v_s2 is not null and v_s2 <> v_s and exists (select 1 from public.suppliers where id = v_s2), 'второй поставщик действительно создан');
  perform pg_temp.ok(exists (select 1 from public.supplier_contacts where id = v_c and supplier_id = v_s), 'контакт принадлежит первому поставщику');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_supplier_contact(%s, %s, '{"value":"x"}'::jsonb)::text$q$, v_s2, v_c)), 'CONTACT_NOT_FOUND', 'контакт чужого поставщика');
  perform pg_temp.ok((select value from public.supplier_contacts where id = v_c) = '+7 700 111 11 11' and (select supplier_id from public.supplier_contacts where id = v_c) = v_s, 'чужой поставщик контакт не изменил и не перенёс');
  perform pg_temp.ok(jsonb_array_length((select x -> 'contacts' from jsonb_array_elements(pg_temp.good(pg_temp.adm('select public.admin_list_suppliers()::text'), 'список')) x where (x ->> 'id')::bigint = v_s)) = 2
                     and jsonb_array_length((select x -> 'contacts' from jsonb_array_elements(pg_temp.good(pg_temp.adm('select public.admin_list_suppliers()::text'), 'список')) x where (x ->> 'id')::bigint = v_s2)) = 0, 'у первого поставщика 2 контакта, у второго — 0');
  perform pg_temp.good(pg_temp.adm(format('select public.admin_delete_supplier_contact(%s)::text', v_c)), 'удаление контакта');
  perform pg_temp.bad(pg_temp.adm(format('select public.admin_delete_supplier_contact(%s)::text', v_c)), 'CONTACT_NOT_FOUND', 'повторное удаление контакта');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_supplier(%s, '{"active":false}'::jsonb)::text$q$, v_s)), 'деактивация поставщика');
  perform pg_temp.ok(not (select active from public.suppliers where id = v_s), 'поставщик неактивен');
  raise notice 'ТЕСТ 4 (поставщики и контакты): OK';
end $t$;

-- ---------- 5. Права: кассир, кухня, бар, неактивный администратор и anon не имеют доступа к складу ----------
do $t$
declare q text; w text; t text;
begin
  foreach q in array array['select public.admin_list_units()::text', 'select public.admin_list_stock_categories()::text', 'select public.stock_products_list(false)::text',
                           'select public.stock_ledger_check()::text', 'select public.admin_list_suppliers()::text',
                           $q$select public.admin_save_stock_product(null, '{"name":"Взлом","unit":"г"}'::jsonb)::text$q$] loop
    perform pg_temp.denied(pg_temp.anon(q), 'anon: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.try_as('authenticated', null, q), 'NOT_AUTHENTICATED', 'без пользователя: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.cas(q), 'ADMIN_REQUIRED', 'кассир: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.kit(q), 'ADMIN_REQUIRED', 'кухня: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.bar(q), 'ADMIN_REQUIRED', 'бар: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.ina(q), 'ADMIN_REQUIRED', 'неактивный админ: ' || left(q, 50));
  end loop;
  foreach t in array array['stock_units', 'stock_categories', 'stock_products', 'suppliers', 'supplier_contacts', 'stock_movements'] loop
    perform pg_temp.denied(pg_temp.anon('select count(*)::text from public.' || t), 'anon читает ' || t);
    perform pg_temp.denied(pg_temp.adm('select count(*)::text from public.' || t), 'администратор (authenticated) читает ' || t || ' напрямую');
    perform pg_temp.denied(pg_temp.cas('delete from public.' || t), 'кассир пишет ' || t);
  end loop;
  foreach q in array array['select public._stock_post(1, 1, ''count'', null, null, null, null, null)::text', 'select public.convert_qty(1, ''кг'', ''г'')::text', 'select public._unit_factor(''кг'', ''г'')::text', 'select public._unit_convert(1, ''кг'', ''г'', 6)::text', 'select public._op_replay(''loss'', gen_random_uuid(), ''x'')::text'] loop
    perform pg_temp.denied(pg_temp.adm(q), 'внутренняя функция доступна администратору через API: ' || left(q, 40));
    perform pg_temp.denied(pg_temp.anon(q), 'внутренняя функция доступна anon: ' || left(q, 40));
  end loop;
  raise notice 'ТЕСТ 5 (права на склад): OK';
end $t$;

select 'ВСЕ ПРОВЕРКИ МИГРАЦИИ 19 ПРОЙДЕНЫ';
rollback;
