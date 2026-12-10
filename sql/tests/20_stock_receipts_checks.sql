-- =====================================================================
-- Проверки миграции 20 (закупки и приёмка). НИЧЕГО НЕ СОХРАНЯЕТ: одна транзакция, в конце rollback. Только ТЕСТОВАЯ база с миграциями 01–16, 18, 19, 20.
-- Успех: последняя строка 'ВСЕ ПРОВЕРКИ МИГРАЦИИ 20 ПРОЙДЕНЫ'.
-- =====================================================================
\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned
begin;
\ir warehouse/helpers.sql

-- Подготовка: поставщик, товары (мясо — кг, сыр — г)
select pg_temp.good(pg_temp.adm($q$select public.admin_save_supplier(null, '{"name":"Поставщик А"}'::jsonb)::text$q$), 'поставщик');
select pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Мясо","unit":"кг"}'::jsonb)::text$q$), 'товар');
select pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Сыр","unit":"г"}'::jsonb)::text$q$), 'товар');
insert into ctx values ('sup', (select id::text from public.suppliers where name = 'Поставщик А'));

-- ---------- 1. Черновик: создание, идемпотентность, проверки ----------
do $t$
declare j jsonb; v_sup bigint := (select v::bigint from ctx where k = 'sup'); v_id bigint; n0 integer; v_lines text;
begin
  v_lines := format('[{"product_id":%s,"qty":5,"unit":"кг","unit_price":2500},{"product_id":%s,"qty":500,"unit":"г","unit_price":4.5}]', pg_temp.pid('Мясо'), pg_temp.pid('Сыр'));
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, 'НК-1', current_date - 20, 'первая', %L::jsonb)::text$q$, pg_temp.u('r1'), v_sup, v_lines)), 'создание черновика');
  v_id := (j ->> 'receipt_id')::bigint;
  insert into ctx values ('r1', v_id::text);
  perform pg_temp.ok((j ->> 'total')::numeric = 14750.00 and j ->> 'status' = 'draft' and not (j ->> 'duplicate')::boolean, 'сумма 14750.00, статус draft: ' || j::text);
  perform pg_temp.ok(pg_temp.stock('Мясо') = 0 and pg_temp.stock('Сыр') = 0, 'черновик остатки не меняет');
  -- повтор с тем же идентификатором запроса возвращает тот же документ
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, 'НК-1', current_date - 20, 'первая', %L::jsonb)::text$q$, pg_temp.u('r1'), v_sup, v_lines)), 'повтор формы');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and (j ->> 'receipt_id')::bigint = v_id and (select count(*) from public.stock_receipts) = 1, 'повтор формы не создал второй документ');
  -- проверки: ничего не сохраняется при ошибке
  n0 := (select count(*) from public.stock_receipts);
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_create_receipt(null, %s, null, null, null, %L::jsonb)::text$q$, v_sup, v_lines)), 'INVALID_DATA', 'нет идентификатора запроса');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, '[]'::jsonb)::text$q$, pg_temp.u('e1'), v_sup)), 'INVALID_DATA', 'пустые строки');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('e2'), v_sup,
          format('[{"product_id":%s,"qty":-5,"unit":"г","unit_price":1}]', pg_temp.pid('Сыр')))), 'INVALID_LINE', 'отрицательное количество');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('e3'), v_sup,
          format('[{"product_id":%s,"qty":1,"unit":"г","unit_price":-1}]', pg_temp.pid('Сыр')))), 'INVALID_LINE', 'отрицательная цена');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, '[{"product_id":999999,"qty":1,"unit":"г","unit_price":1}]'::jsonb)::text$q$, pg_temp.u('e4'), v_sup)), 'INVALID_LINE', 'нет товара');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('e5'), v_sup,
          format('[{"product_id":%s,"qty":1,"unit":"шт","unit_price":1}]', pg_temp.pid('Мясо')))), 'UNIT_MISMATCH', 'штуки для мяса в кг');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('e6'), v_sup,
          format('[{"product_id":%1$s,"qty":1,"unit":"г","unit_price":1},{"product_id":%1$s,"qty":2,"unit":"г","unit_price":1}]', pg_temp.pid('Сыр')))), 'INVALID_LINE', 'товар в накладной дважды');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, 999999, null, null, null, %L::jsonb)::text$q$, pg_temp.u('e7'), v_lines)), 'SUPPLIER_NOT_FOUND', 'нет поставщика');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('e8'), v_sup,
          format('[{"product_id":%s,"qty":"5","unit":"г","unit_price":1}]', pg_temp.pid('Сыр')))), 'INVALID_DATA', 'количество строкой');
  perform pg_temp.ok((select count(*) from public.stock_receipts) = n0 and (select count(*) from public.stock_receipt_lines) = 2, 'ошибочные попытки ничего не сохранили');
  -- пересчёт в единицу хранения и деньги
  perform pg_temp.ok((select (qty_storage, price_storage, line_total) is not distinct from (5::numeric, 2500::numeric, 12500.00::numeric) from public.stock_receipt_lines where receipt_id = v_id and product_id = pg_temp.pid('Мясо')), 'мясо: 5 кг по 2500');
  raise notice 'ТЕСТ 1 (черновик, идемпотентность, проверки): OK';
end $t$;

-- ---------- 2. Редактирование черновика, подтверждение, остатки, цены ----------
do $t$
declare j jsonb; v_id bigint := (select v::bigint from ctx where k = 'r1'); v_sup bigint := (select v::bigint from ctx where k = 'sup'); n0 integer; v_lines text;
begin
  -- замена строк черновика: сыр приходит в кг (2 кг по 3000) — пересчёт в граммы
  v_lines := format('[{"product_id":%s,"qty":5,"unit":"кг","unit_price":2500},{"product_id":%s,"qty":2,"unit":"кг","unit_price":3000}]', pg_temp.pid('Мясо'), pg_temp.pid('Сыр'));
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_update_receipt_draft(%s, %s, 'НК-1', current_date - 20, 'исправлена', %L::jsonb)::text$q$, v_id, v_sup, v_lines)), 'правка черновика');
  perform pg_temp.ok((j ->> 'total')::numeric = 18500.00, 'новая сумма 18500.00');
  perform pg_temp.ok((select (qty_storage, price_storage) is not distinct from (2000::numeric, 3::numeric) from public.stock_receipt_lines where receipt_id = v_id and product_id = pg_temp.pid('Сыр')), '2 кг сыра = 2000 г, цена 3 за грамм');
  -- подтверждение
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_id)), 'подтверждение');
  perform pg_temp.ok(not (j ->> 'duplicate')::boolean and j ->> 'status' = 'confirmed', 'подтверждено');
  perform pg_temp.ok(pg_temp.stock('Мясо') = 5 and pg_temp.stock('Сыр') = 2000 and pg_temp.nmov() = n0 + 2, 'остатки выросли, записано 2 движения');
  perform pg_temp.ok((select count(*) from public.stock_movements where kind = 'receipt' and ref_id = v_id and unit_cost is not null) = 2, 'движения помечены документом и ценой');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'Мясо') = 2500 and (select purchase_price from public.stock_products where name = 'Сыр') = 3, 'закупочные цены (за единицу хранения) обновились');
  perform pg_temp.ok((select count(*) from public.stock_price_history where receipt_id = v_id and source = 'receipt') = 2, 'история цен: 2 записи');
  -- повторное подтверждение ничего не меняет
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_id)), 'повторное подтверждение');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0 + 2 and pg_temp.stock('Мясо') = 5, 'повтор ничего не изменил');
  -- после подтверждения правка запрещена
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_update_receipt_draft(%s, %s, null, null, null, %L::jsonb)::text$q$, v_id, v_sup, v_lines)), 'RECEIPT_NOT_DRAFT', 'правка подтверждённой');
  perform pg_temp.bad(pg_temp.adm('select public.admin_confirm_receipt(999999)::text'), 'RECEIPT_NOT_FOUND', 'подтверждение несуществующей');
  -- защита от двойного прихода на уровне базы: второе движение по тому же документу и товару невозможно
  begin
    perform public._stock_post(pg_temp.pid('Мясо'), 5, 'receipt', null, v_id, null, null, 2500);
    raise exception 'FAIL: второй приход по документу прошёл';
  exception when unique_violation then null; end;
  perform pg_temp.ok(pg_temp.stock('Мясо') = 5, 'остаток после попытки двойного прихода прежний');
  raise notice 'ТЕСТ 2 (правка черновика, подтверждение, остатки, цены, повтор): OK';
end $t$;

-- ---------- 3. Неизменяемость подтверждённой накладной ----------
do $t$
declare v_id bigint := (select v::bigint from ctx where k = 'r1');
begin
  begin update public.stock_receipt_lines set qty = 99 where receipt_id = v_id; raise exception 'FAIL: строки подтверждённой правятся'; exception when others then perform pg_temp.ok(sqlerrm = 'RECEIPT_IS_FROZEN', 'UPDATE строк: ' || sqlerrm); end;
  begin delete from public.stock_receipt_lines where receipt_id = v_id; raise exception 'FAIL: строки подтверждённой удаляются'; exception when others then perform pg_temp.ok(sqlerrm = 'RECEIPT_IS_FROZEN', 'DELETE строк: ' || sqlerrm); end;
  begin insert into public.stock_receipt_lines (receipt_id, product_id, qty, unit, unit_price, line_total, qty_storage, price_storage) values (v_id, pg_temp.pid('Мясо'), 1, 'кг', 1, 1, 1, 1);
        raise exception 'FAIL: в подтверждённую добавлена строка'; exception when others then perform pg_temp.ok(sqlerrm in ('RECEIPT_IS_FROZEN') or sqlstate = '23505', 'INSERT строки: ' || sqlerrm); end;
  begin update public.stock_receipts set total = 1 where id = v_id; raise exception 'FAIL: сумма подтверждённой правится'; exception when others then perform pg_temp.ok(sqlerrm = 'RECEIPT_IS_FROZEN', 'UPDATE суммы: ' || sqlerrm); end;
  begin update public.stock_receipts set supplier_id = supplier_id + 1 where id = v_id; raise exception 'FAIL: поставщик подтверждённой правится'; exception when others then perform pg_temp.ok(sqlerrm in ('RECEIPT_IS_FROZEN') or sqlstate = '23503', 'UPDATE поставщика: ' || sqlerrm); end;
  begin delete from public.stock_receipts where id = v_id; raise exception 'FAIL: накладная удалена'; exception when others then perform pg_temp.ok(sqlerrm = 'RECEIPT_IS_PERMANENT', 'DELETE накладной: ' || sqlerrm); end;
  begin update public.stock_receipts set status = 'draft' where id = v_id; raise exception 'FAIL: статус возвращён в черновик'; exception when others then perform pg_temp.ok(sqlerrm = 'RECEIPT_IS_FROZEN', 'возврат в черновик: ' || sqlerrm); end;
  raise notice 'ТЕСТ 3 (неизменяемость подтверждённой накладной): OK';
end $t$;

-- ---------- 4. Отмена приёмки ----------
do $t$
declare j jsonb; v_id bigint := (select v::bigint from ctx where k = 'r1'); v_sup bigint := (select v::bigint from ctx where k = 'sup'); n0 integer; v_d bigint;
begin
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, '')::text$q$, v_id)), 'REASON_REQUIRED', 'отмена без причины');
  perform pg_temp.bad(pg_temp.adm('select public.admin_cancel_receipt(999999, ''ошибка'')::text'), 'RECEIPT_NOT_FOUND', 'отмена несуществующей');
  -- часть товара уже израсходована → отмена невозможна, ничего не меняется
  perform public._stock_post(pg_temp.pid('Мясо'), -1, 'sale', null, null, null, null, null);
  n0 := pg_temp.nmov();
  j := null;
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, 'ошибочная накладная')::text$q$, v_id)), 'RECEIPT_CANNOT_CANCEL', 'товар уже израсходован');
  perform pg_temp.ok(pg_temp.nmov() = n0 and pg_temp.stock('Мясо') = 4 and (select status from public.stock_receipts where id = v_id) = 'confirmed', 'после отказа отмены ничего не изменилось');
  perform public._stock_post(pg_temp.pid('Мясо'), 1, 'adjust', null, null, pg_temp.u('back'), 'вернули', null);
  -- успешная отмена
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, 'ошибочная накладная')::text$q$, v_id)), 'отмена приёмки');
  perform pg_temp.ok(not (j ->> 'duplicate')::boolean and j ->> 'status' = 'cancelled', 'отменена');
  perform pg_temp.ok(pg_temp.stock('Мясо') = 0 and pg_temp.stock('Сыр') = 0, 'остатки вернулись к нулю движениями receipt_cancel');
  perform pg_temp.ok((select count(*) from public.stock_movements where kind = 'receipt_cancel' and ref_id = v_id) = 2, 'записано 2 движения отмены (журнал ничего не стирает)');
  perform pg_temp.ok((select count(*) from public.stock_movements where kind = 'receipt' and ref_id = v_id) = 2, 'исходные движения прихода на месте');
  -- повтор отмены и подтверждение отменённой
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, 'ошибочная накладная')::text$q$, v_id)), 'повторная отмена');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0, 'повторная отмена ничего не меняет');
  perform pg_temp.bad(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_id)), 'RECEIPT_CANCELLED', 'подтверждение отменённой');
  begin update public.stock_receipts set comment = 'правка' where id = v_id; raise exception 'FAIL: отменённая правится'; exception when others then perform pg_temp.ok(sqlerrm = 'RECEIPT_IS_FROZEN', 'правка отменённой: ' || sqlerrm); end;
  -- отмена черновика
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('r-d'), v_sup,
          format('[{"product_id":%s,"qty":1,"unit":"кг","unit_price":1}]', pg_temp.pid('Мясо')))), 'новый черновик');
  v_d := (j ->> 'receipt_id')::bigint;
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, 'не нужна')::text$q$, v_d)), 'отмена черновика');
  perform pg_temp.ok((j ->> 'discarded_draft')::boolean and pg_temp.nmov() = n0 and (select status from public.stock_receipts where id = v_d) = 'cancelled', 'черновик закрыт без движений');
  raise notice 'ТЕСТ 4 (отмена приёмки): OK';
end $t$;

-- ---------- 5. История закупочных цен: по дате документа и после отмены ----------
do $t$
declare v_sup bigint := (select v::bigint from ctx where k = 'sup'); v_a bigint; v_b bigint; v_c bigint; j jsonb;
begin
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'Мясо') is null, 'единственная подтверждённая закупка отменена — действующей цены нет (NULL), а не устаревшие 2500');
  perform pg_temp.ok((select count(*) from public.stock_price_history where product_id = pg_temp.pid('Мясо') and source = 'receipt_cancel' and price is null) = 1, 'в истории записано обнуление цены при отмене');
  -- A: 60 дней назад, цена 2000; B: 30 дней назад, цена 2600; C: задним числом 120 дней назад, цена 1000
  v_a := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, 'A', current_date - 60, null, %L::jsonb)::text$q$, pg_temp.u('pa'), v_sup, format('[{"product_id":%s,"qty":1,"unit":"кг","unit_price":2000}]', pg_temp.pid('Мясо')))), 'A') ->> 'receipt_id')::bigint;
  v_b := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, 'B', current_date - 30, null, %L::jsonb)::text$q$, pg_temp.u('pb'), v_sup, format('[{"product_id":%s,"qty":1,"unit":"кг","unit_price":2600}]', pg_temp.pid('Мясо')))), 'B') ->> 'receipt_id')::bigint;
  v_c := (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, 'C', current_date - 120, null, %L::jsonb)::text$q$, pg_temp.u('pc'), v_sup, format('[{"product_id":%s,"qty":1,"unit":"кг","unit_price":1000}]', pg_temp.pid('Мясо')))), 'C') ->> 'receipt_id')::bigint;
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_a)), 'подтверждение A');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'Мясо') = 2000, 'после A цена 2000');
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_b)), 'подтверждение B');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'Мясо') = 2600, 'после B цена 2600');
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_c)), 'подтверждение C задним числом');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'Мясо') = 2600, 'задним числом цена не перезаписывается более поздней');
  perform pg_temp.ok((select count(*) from public.stock_price_history where receipt_id = v_c and price = 1000) = 1, 'но в истории запись есть');
  -- отмена B: цена возвращается к цене самой свежей действующей закупки (A, 60 дней назад)
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, 'не принято')::text$q$, v_b)), 'отмена B');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'Мясо') = 2000, 'после отмены B цена 2000');
  perform pg_temp.ok((select count(*) from public.stock_price_history where receipt_id = v_b and source = 'receipt_cancel' and price = 2000) = 1, 'отмена записана в историю цен');
  -- ручная цена: причина обязательна, история пишется
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_purchase_price(%s, 3000, '')::text$q$, pg_temp.pid('Мясо'))), 'REASON_REQUIRED', 'ручная цена без причины');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_purchase_price(%s, -1, 'ошибка')::text$q$, pg_temp.pid('Мясо'))), 'INVALID_DATA', 'отрицательная цена');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_set_purchase_price(999999, 1, 'нет товара')::text$q$), 'PRODUCT_NOT_FOUND', 'нет товара');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_purchase_price(%s, 3000.12345, 'новая ценовая политика')::text$q$, pg_temp.pid('Мясо'))), 'ручная цена');
  perform pg_temp.ok((select purchase_price from public.stock_products where name = 'Мясо') = 3000.12345, 'ручная цена хранится с точностью до 8 знаков (без потери)');
  j := pg_temp.good(pg_temp.adm(format('select public.stock_price_history_list(%s)::text', pg_temp.pid('Мясо'))), 'история цен');
  perform pg_temp.ok(jsonb_array_length(j) >= 6 and j -> 0 ->> 'source' = 'manual', 'история цен: записей не меньше 6, последняя — ручная');
  -- история только дополняется
  begin update public.stock_price_history set price = 1; raise exception 'FAIL: история цен правится'; exception when others then perform pg_temp.ok(sqlerrm = 'HISTORY_IS_APPEND_ONLY', 'UPDATE истории: ' || sqlerrm); end;
  begin delete from public.stock_price_history; raise exception 'FAIL: история цен удалена'; exception when others then perform pg_temp.ok(sqlerrm = 'HISTORY_IS_APPEND_ONLY', 'DELETE истории: ' || sqlerrm); end;
  begin truncate public.stock_price_history; raise exception 'FAIL: история цен очищена'; exception when others then perform pg_temp.ok(sqlerrm = 'HISTORY_IS_APPEND_ONLY', 'TRUNCATE истории: ' || sqlerrm); end;
  raise notice 'ТЕСТ 5 (история закупочных цен): OK';
end $t$;

-- ---------- 6. Деньги: точные типы и округление; сводка по поставщику ----------
do $t$
declare v_sup bigint := (select v::bigint from ctx where k = 'sup'); j jsonb; v_id bigint;
begin
  perform pg_temp.ok(not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name in ('stock_receipts', 'stock_receipt_lines', 'stock_price_history', 'stock_products', 'stock_movements')
                                  and column_name in ('total', 'unit_price', 'line_total', 'price_storage', 'price', 'purchase_price', 'unit_cost', 'qty', 'qty_storage', 'stock', 'delta', 'balance_after', 'min_stock')
                                  and data_type <> 'numeric'), 'денежные и количественные столбцы — только numeric (без float)');
  -- 3 × 0.3333 = 0.9999 → строка 1.00 (округление один раз, в конце строки)
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('money'), v_sup,
        format('[{"product_id":%s,"qty":3,"unit":"г","unit_price":0.3333}]', pg_temp.pid('Сыр')))), 'накладная с копейками');
  v_id := (j ->> 'receipt_id')::bigint;
  perform pg_temp.ok((j ->> 'total')::numeric = 1.00 and (select line_total from public.stock_receipt_lines where receipt_id = v_id) = 1.00, 'сумма строки округлена до копеек');
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', v_id)), 'подтверждение');
  -- сводка: считаются только подтверждённые и не отменённые накладные
  j := pg_temp.good(pg_temp.adm(format('select public.supplier_summary(%s)::text', v_sup)), 'сводка');
  perform pg_temp.ok((j ->> 'purchases_total')::numeric = 2000 + 1000 + 1.00 + 0, 'сумма закупок: A 2000 + C 1000 + 1.00; отменённые B и ошибочная не входят: ' || (j ->> 'purchases_total'));
  perform pg_temp.bad(pg_temp.adm('select public.supplier_summary(999999)::text'), 'SUPPLIER_NOT_FOUND', 'сводка несуществующего поставщика');
  perform pg_temp.ok(jsonb_array_length(pg_temp.good(pg_temp.adm('select public.admin_receipts_list(null, ''confirmed'')::text'), 'список')) = 3, 'подтверждённых накладных 3 (A, C, 1.00)');
  perform pg_temp.bad(pg_temp.adm('select public.admin_receipts_list(null, ''bogus'')::text'), 'INVALID_DATA', 'неверный статус в фильтре');
  perform pg_temp.ok(jsonb_array_length(pg_temp.good(pg_temp.adm(format('select public.admin_receipt_get(%s)::text', v_id)), 'документ') -> 'lines') = 1, 'документ с одной строкой');
  raise notice 'ТЕСТ 6 (деньги, сводка по поставщику): OK';
end $t$;

-- ---------- 7. Права ----------
do $t$
declare q text; v_id bigint := (select v::bigint from ctx where k = 'r1');
begin
  foreach q in array array[format('select public.admin_confirm_receipt(%s)::text', v_id), format($q$select public.admin_cancel_receipt(%s, 'причина')::text$q$, v_id),
                           'select public.admin_receipts_list()::text', format('select public.admin_receipt_get(%s)::text', v_id),
                           format($q$select public.admin_set_purchase_price(%s, 1, 'причина')::text$q$, pg_temp.pid('Мясо')),
                           format('select public.stock_price_history_list(%s)::text', pg_temp.pid('Мясо')), 'select public.supplier_summary(1)::text',
                           format($q$select public.admin_create_receipt(%L::uuid, 1, null, null, null, '[]'::jsonb)::text$q$, pg_temp.u('x'))] loop
    perform pg_temp.denied(pg_temp.anon(q), 'anon: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.cas(q), 'ADMIN_REQUIRED', 'кассир: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.kit(q), 'ADMIN_REQUIRED', 'кухня: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.bar(q), 'ADMIN_REQUIRED', 'бар: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.ina(q), 'ADMIN_REQUIRED', 'неактивный админ: ' || left(q, 50));
  end loop;
  perform pg_temp.denied(pg_temp.adm('select count(*)::text from public.stock_receipts'), 'администратор читает накладные напрямую');
  perform pg_temp.denied(pg_temp.anon('select count(*)::text from public.stock_price_history'), 'anon читает историю цен');
  perform pg_temp.denied(pg_temp.adm('select public._receipt_set_lines(1, ''[]''::jsonb)::text'), 'внутренняя функция доступна администратору через API');
  raise notice 'ТЕСТ 7 (права): OK';
end $t$;

-- ---------- 8. Охрана смены единицы товара: минимальный остаток, закупочная цена, история цен (H1; замена функции из миграции 19) ----------
do $t$
declare
  v_sup bigint := (select v::bigint from ctx where k = 'sup'); v_p bigint; v_snap text; j jsonb; v_d bigint;
begin
  -- 1. разрешено: нет движений, минимального остатка, цены, истории цен, рецептур и черновиков
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"H1-свободный","unit":"кг"}'::jsonb)::text$q$), 'товар H1-свободный');
  v_p := pg_temp.pid('H1-свободный');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'смена единицы свободного товара');
  perform pg_temp.ok((select unit from public.stock_products where id = v_p) = 'г', 'единица свободного товара изменилась на «г»');
  -- та же единица (в другом написании) со всеми зависимостями — не смена и не блокируется
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":" Г "}'::jsonb)::text$q$, v_p)), 'та же единица в другом написании');

  -- 2. запрещено при min_stock > 0 (UNIT_IN_USE); отказ не меняет товар
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"H1-минимум","unit":"кг","min_stock":2}'::jsonb)::text$q$), 'товар H1-минимум');
  v_p := pg_temp.pid('H1-минимум');
  v_snap := (select row_to_json(x)::text from public.stock_products x where x.id = v_p);
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'UNIT_IN_USE', 'смена единицы при минимальном остатке');
  perform pg_temp.ok((select row_to_json(x)::text from public.stock_products x where x.id = v_p) = v_snap, 'отказ при минимальном остатке не изменил строку товара (единица, минимум, остаток, цена, updated_at)');
  begin update public.stock_products set unit = 'г' where id = v_p; raise exception 'FAIL: прямой UPDATE единицы прошёл при min_stock > 0';
  exception when others then perform pg_temp.ok(sqlerrm = 'UNIT_IN_USE', 'прямой UPDATE при min_stock > 0: ' || sqlerrm); end;
  perform pg_temp.ok((select row_to_json(x)::text from public.stock_products x where x.id = v_p) = v_snap, 'после прямого UPDATE товар не изменился');
  -- после обнуления минимального остатка (отдельным действием) смена возможна: охрана смотрит на текущее состояние
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"min_stock":0}'::jsonb)::text$q$, v_p)), 'обнуление минимального остатка');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'смена единицы после обнуления минимума');
  perform pg_temp.ok((select unit from public.stock_products where id = v_p) = 'г', 'после обнуления минимума единица изменилась');

  -- 3. запрещено при заданной закупочной цене (цена выставлена напрямую владельцем — изолирует правило от истории цен)
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"H1-цена","unit":"кг"}'::jsonb)::text$q$), 'товар H1-цена');
  v_p := pg_temp.pid('H1-цена');
  update public.stock_products set purchase_price = 2500 where id = v_p;
  perform pg_temp.ok(not exists (select 1 from public.stock_price_history where product_id = v_p) and (select min_stock from public.stock_products where id = v_p) = 0, 'условия теста: только цена, без истории и минимума');
  v_snap := (select row_to_json(x)::text from public.stock_products x where x.id = v_p);
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'UNIT_IN_USE', 'смена единицы при закупочной цене');
  perform pg_temp.ok((select row_to_json(x)::text from public.stock_products x where x.id = v_p) = v_snap and (select purchase_price from public.stock_products where id = v_p) = 2500, 'отказ при цене не изменил товар: цена 2500 за кг осталась за кг');

  -- 4. запрещено при наличии истории цен, даже если текущая цена пуста (запись истории осталась)
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"H1-история","unit":"кг"}'::jsonb)::text$q$), 'товар H1-история');
  v_p := pg_temp.pid('H1-история');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_purchase_price(%s, 100, 'ручная цена')::text$q$, v_p)), 'ручная цена создаёт запись истории');
  update public.stock_products set purchase_price = null where id = v_p;        -- цена пуста, история осталась
  perform pg_temp.ok((select purchase_price is null and min_stock = 0 from public.stock_products where id = v_p) and exists (select 1 from public.stock_price_history where product_id = v_p), 'условия теста: цена пуста, минимум 0, история есть');
  v_snap := (select row_to_json(x)::text from public.stock_products x where x.id = v_p);
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'UNIT_IN_USE', 'смена единицы при истории цен');
  perform pg_temp.ok((select row_to_json(x)::text from public.stock_products x where x.id = v_p) = v_snap, 'отказ при истории цен не изменил товар');
  perform pg_temp.ok((select count(*) from public.stock_price_history where product_id = v_p) = 1, 'история цен после отказа не изменилась (одна запись)');

  -- 4а. граница: закупочная цена 0 (не NULL) тоже блокирует смену единицы
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"H1-ноль","unit":"кг"}'::jsonb)::text$q$), 'товар H1-ноль');
  v_p := pg_temp.pid('H1-ноль');
  update public.stock_products set purchase_price = 0 where id = v_p;
  perform pg_temp.ok((select purchase_price = 0 and min_stock = 0 from public.stock_products where id = v_p) and not exists (select 1 from public.stock_price_history where product_id = v_p), 'условия теста: цена ровно 0, минимум 0, истории нет');
  v_snap := (select row_to_json(x)::text from public.stock_products x where x.id = v_p);
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'UNIT_IN_USE', 'цена 0 — это заданная цена (IS NOT NULL), единицу менять нельзя');
  perform pg_temp.ok((select row_to_json(x)::text from public.stock_products x where x.id = v_p) = v_snap, 'отказ при цене 0 не изменил товар');

  -- 4б. граница: минимальный остаток 0.000001 (наименьшее положительное значение при 6 знаках)
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"H1-микро","unit":"кг","min_stock":0.000001}'::jsonb)::text$q$), 'товар H1-микро');
  v_p := pg_temp.pid('H1-микро');
  perform pg_temp.ok((select min_stock = 0.000001 from public.stock_products where id = v_p), 'минимум сохранён как 0.000001');
  v_snap := (select row_to_json(x)::text from public.stock_products x where x.id = v_p);
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'UNIT_IN_USE', 'минимум 0.000001 > 0 — смена единицы запрещена');
  perform pg_temp.ok((select row_to_json(x)::text from public.stock_products x where x.id = v_p) = v_snap, 'отказ при минимуме 0.000001 не изменил товар');

  -- 4в. прямой UPDATE (в обход функции) не обходит защиту: при цене и при истории цен (товары из пунктов 3 и 4)
  v_p := pg_temp.pid('H1-цена');
  v_snap := (select row_to_json(x)::text from public.stock_products x where x.id = v_p);
  begin update public.stock_products set unit = 'г' where id = v_p; raise exception 'FAIL: прямой UPDATE единицы прошёл при цене';
  exception when others then perform pg_temp.ok(sqlerrm = 'UNIT_IN_USE', 'прямой UPDATE при цене: ' || sqlerrm); end;
  perform pg_temp.ok((select row_to_json(x)::text from public.stock_products x where x.id = v_p) = v_snap, 'после прямого UPDATE при цене товар не изменился');
  v_p := pg_temp.pid('H1-история');
  v_snap := (select row_to_json(x)::text from public.stock_products x where x.id = v_p);
  begin update public.stock_products set unit = 'г' where id = v_p; raise exception 'FAIL: прямой UPDATE единицы прошёл при истории цен';
  exception when others then perform pg_temp.ok(sqlerrm = 'UNIT_IN_USE', 'прямой UPDATE при истории цен: ' || sqlerrm); end;
  perform pg_temp.ok((select row_to_json(x)::text from public.stock_products x where x.id = v_p) = v_snap, 'после прямого UPDATE при истории цен товар не изменился');

  -- 4г. отдельное поведение: единица и обнуление минимума ОДНИМ вызовом. Охрана читает старое состояние строки (old.min_stock), поэтому вызов отклоняется целиком;
  --     изменение разрешено только в два шага (сначала минимум, потом единица). Ожидаемое поведение не менялось этим этапом.
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"H1-совместно","unit":"кг","min_stock":2}'::jsonb)::text$q$), 'товар H1-совместно');
  v_p := pg_temp.pid('H1-совместно');
  v_snap := (select row_to_json(x)::text from public.stock_products x where x.id = v_p);
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г","min_stock":0}'::jsonb)::text$q$, v_p)), 'UNIT_IN_USE', 'единица и min_stock = 0 одним вызовом: отклоняется по старому состоянию');
  perform pg_temp.ok((select row_to_json(x)::text from public.stock_products x where x.id = v_p) = v_snap and (select unit = 'кг' and min_stock = 2 from public.stock_products where id = v_p), 'вызов отклонён целиком: единица осталась «кг», минимум 2 (не обнулился)');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"min_stock":0}'::jsonb)::text$q$, v_p)), 'шаг 1: обнуление минимума');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'шаг 2: смена единицы');
  perform pg_temp.ok((select unit = 'г' and min_stock = 0 from public.stock_products where id = v_p), 'в два шага единица изменилась');

  -- 5. прежние проверки миграции 19 сохранены: движения (UNIT_LOCKED имеет приоритет над остальными), черновик накладной (UNIT_IN_USE), отменённый черновик больше не мешает
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"H1-движение","unit":"кг","min_stock":1}'::jsonb)::text$q$), 'товар H1-движение');
  v_p := pg_temp.pid('H1-движение');
  perform public._stock_post(v_p, 5, 'count', null, null, null, 'начальный остаток (тест)', null);
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'UNIT_LOCKED', 'движения важнее: UNIT_LOCKED, а не UNIT_IN_USE');
  perform pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"H1-черновик","unit":"кг"}'::jsonb)::text$q$), 'товар H1-черновик');
  v_p := pg_temp.pid('H1-черновик');
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('h1-draft'), v_sup,
          format('[{"product_id":%s,"qty":1,"unit":"кг","unit_price":10}]', v_p))), 'черновик накладной');
  v_d := (j ->> 'receipt_id')::bigint;
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'UNIT_IN_USE', 'смена единицы при черновике накладной (проверка из миграции 19 сохранена)');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, 'не нужна')::text$q$, v_d)), 'отмена черновика');
  perform pg_temp.good(pg_temp.adm(format($q$select public.admin_save_stock_product(%s, '{"unit":"г"}'::jsonb)::text$q$, v_p)), 'после отмены черновика смена возможна');

  -- 6. функция заменена, а не продублирована: одна перегрузка, права клиентам не выданы
  perform pg_temp.ok((select count(*) from pg_proc where pronamespace = 'public'::regnamespace and proname = '_product_unit_guard') = 1, 'ровно одна функция _product_unit_guard');
  perform pg_temp.ok(not has_function_privilege('authenticated', 'public._product_unit_guard()', 'execute') and not has_function_privilege('anon', 'public._product_unit_guard()', 'execute')
                     and not exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where p.proname = '_product_unit_guard' and p.pronamespace = 'public'::regnamespace and a.grantee = 0), 'охранная функция недоступна authenticated, anon и PUBLIC (права миграции 19 сохранены)');
  raise notice 'ТЕСТ 8 (охрана смены единицы: min_stock, цена, история цен): OK';
end $t$;

select 'ВСЕ ПРОВЕРКИ МИГРАЦИИ 20 ПРОЙДЕНЫ';
rollback;
