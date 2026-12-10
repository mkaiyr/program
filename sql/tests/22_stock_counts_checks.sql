-- =====================================================================
-- Проверки миграции 22 (инвентаризация, решение D17, явная корректировка). НИЧЕГО НЕ СОХРАНЯЕТ: одна транзакция, в конце rollback.
-- Только ТЕСТОВАЯ база с миграциями 01–16, 18, 19, 22 (20 и 21 не обязательны). Успех: последняя строка 'ВСЕ ПРОВЕРКИ МИГРАЦИИ 22 ПРОЙДЕНЫ'.
-- =====================================================================
\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned
begin;
\ir warehouse/helpers.sql

create function pg_temp.mkcount(p_key text) returns bigint language sql as $$
  select (pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'тест')::text$q$, pg_temp.u(p_key))), 'создание инвентаризации ' || p_key) ->> 'count_id')::bigint $$;
create function pg_temp.setline(p_count bigint, p_product text, p_actual text, p_reason text) returns text language sql as $$
  select pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, p_count, pg_temp.pid(p_product), p_actual, p_reason)) $$;

select pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Булочка","unit":"шт"}'::jsonb)::text$q$), 'товар');
select pg_temp.good(pg_temp.adm($q$select public.admin_save_stock_product(null, '{"name":"Мясо","unit":"кг"}'::jsonb)::text$q$), 'товар');

-- ---------- 1. Создание, ввод факта, начальные остатки ----------
do $t$
declare j jsonb; v_c bigint; r text; n0 integer;
begin
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'начальные остатки')::text$q$, pg_temp.u('c0'))), 'создание');
  v_c := (j ->> 'count_id')::bigint;
  insert into ctx values ('c0', v_c::text);
  perform pg_temp.ok(j ->> 'status' = 'draft' and not (j ->> 'duplicate')::boolean, 'черновик создан');
  perform pg_temp.ok((pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, 'начальные остатки')::text$q$, pg_temp.u('c0'))), 'повтор') ->> 'duplicate')::boolean
                     and (select count(*) from public.stock_counts) = 1, 'повтор формы не создал второй документ');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_create_count(null, '')::text$q$), 'INVALID_DATA', 'нет идентификатора запроса');
  -- ввод факта
  perform pg_temp.bad(pg_temp.setline(v_c, 'Булочка', '-1', 'ошибка'), 'NEGATIVE_ACTUAL', 'отрицательный факт');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_count_line(%s, 999999, 1, 'x')::text$q$, v_c)), 'PRODUCT_NOT_FOUND', 'нет товара');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_set_count_line(999999, 1, 1, 'x')::text$q$), 'COUNT_NOT_FOUND', 'нет документа');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_confirm_count(%s)::text$q$, v_c)), 'COUNT_EMPTY', 'подтверждение пустого документа');
  -- начальные остатки документом инвентаризации
  j := pg_temp.good(pg_temp.setline(v_c, 'Булочка', '100', 'начальный остаток'), 'строка булочек');
  perform pg_temp.ok((j ->> 'expected_at_entry')::numeric = 0 and (j ->> 'diff')::numeric = 100, 'остаток при вводе 0, расхождение +100');
  perform pg_temp.good(pg_temp.setline(v_c, 'Мясо', '10', 'начальный остаток'), 'строка мяса');
  perform pg_temp.ok(pg_temp.stock('Булочка') = 0, 'до подтверждения остаток не менялся');
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_c)), 'подтверждение');
  perform pg_temp.ok(not (j ->> 'duplicate')::boolean and (j ->> 'adjusted')::int = 2 and pg_temp.stock('Булочка') = 100 and pg_temp.stock('Мясо') = 10, 'остатки внесены корректирующими движениями');
  perform pg_temp.ok((select count(*) from public.stock_movements where kind = 'count' and ref_id = v_c and reason = 'начальный остаток') = 2, 'два движения count с причиной и ссылкой на документ');
  perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сверка') = '[]'::jsonb, 'журнал сходится с остатками');
  -- повторное подтверждение
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_c)), 'повторное подтверждение');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0 and (j ->> 'adjusted')::int = 2, 'повтор ничего не меняет');
  raise notice 'ТЕСТ 1 (создание, ввод факта, начальные остатки): OK';
end $t$;

-- ---------- 2. Решение D17: движения после ввода факта сохраняются; конфликты; причины ----------
do $t$
declare j jsonb; v_c bigint; n0 integer; r text;
begin
  -- продажа между вводом факта и подтверждением не теряется: факт 98 при остатке 100, затем продано 5, итог = 98 − 5 = 93
  v_c := pg_temp.mkcount('c1');
  perform pg_temp.good(pg_temp.setline(v_c, 'Булочка', '98', 'бой при хранении'), 'факт 98');
  perform public._stock_post(pg_temp.pid('Булочка'), -5, 'sale', null, null, null, null, null);
  perform pg_temp.ok(pg_temp.stock('Булочка') = 95, 'после продажи 95');
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_c)), 'подтверждение');
  perform pg_temp.ok(pg_temp.stock('Булочка') = 93 and (j ->> 'adjusted')::int = 1 and (j -> 'diffs' ->> pg_temp.pid('Булочка')::text)::numeric = -2, 'итог = факт + движения после ввода: 93; корректировка −2');
  -- поступление между вводом и подтверждением тоже сохраняется
  v_c := pg_temp.mkcount('c2');
  perform pg_temp.good(pg_temp.setline(v_c, 'Булочка', '90', 'пересчёт'), 'факт 90 при остатке 93');
  perform public._stock_post(pg_temp.pid('Булочка'), 20, 'adjust', null, null, pg_temp.u('plus20'), 'поступление', null);
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_c)), 'подтверждение');
  perform pg_temp.ok(pg_temp.stock('Булочка') = 110, 'итог 90 + 20 = 110');
  -- повторный ввод строки обновляет остаток на момент ввода
  v_c := pg_temp.mkcount('c3');
  perform pg_temp.good(pg_temp.setline(v_c, 'Мясо', '9', 'первый подсчёт'), 'факт 9 при остатке 10');
  perform public._stock_post(pg_temp.pid('Мясо'), -1, 'sale', null, null, null, null, null);
  j := pg_temp.good(pg_temp.setline(v_c, 'Мясо', '8', 'после продажи'), 'повторный ввод: факт 8 при остатке 9');
  perform pg_temp.ok((j ->> 'expected_at_entry')::numeric = 9, 'остаток на момент повторного ввода обновился');
  perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_c)), 'подтверждение');
  perform pg_temp.ok(pg_temp.stock('Мясо') = 8, 'итог 8');
  perform pg_temp.ok((select count(*) from public.stock_count_lines where count_id = v_c) = 1, 'повторный ввод заменил строку, а не добавил');
  -- нет расхождения при вводе, но движения были: корректировка не создаётся
  v_c := pg_temp.mkcount('c4');
  perform pg_temp.good(pg_temp.setline(v_c, 'Мясо', '8', null), 'факт равен остатку');
  perform public._stock_post(pg_temp.pid('Мясо'), -1, 'sale', null, null, null, null, null);
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_c)), 'подтверждение');
  perform pg_temp.ok((j ->> 'adjusted')::int = 0 and pg_temp.nmov() = n0 and pg_temp.stock('Мясо') = 7, 'корректировки нет, продажа сохранена');
  -- конфликт: факт 0 при остатке 7, затем продано 5 → итог −2 → отказ, документ остаётся черновиком, ничего не проведено
  v_c := pg_temp.mkcount('c5');
  perform pg_temp.good(pg_temp.setline(v_c, 'Мясо', '0', 'ревизия'), 'факт 0');
  perform public._stock_post(pg_temp.pid('Мясо'), -5, 'sale', null, null, null, null, null);
  n0 := pg_temp.nmov();
  r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_c));
  perform pg_temp.bad(r, 'COUNT_CONFLICT', 'итог ниже нуля');
  perform pg_temp.ok(split_part(r, '|', 4) = 'Мясо', 'в сообщении названия конфликтующих товаров: ' || split_part(r, '|', 4));
  perform pg_temp.ok(pg_temp.nmov() = n0 and pg_temp.stock('Мясо') = 2 and (select status from public.stock_counts where id = v_c) = 'draft', 'при конфликте ничего не проведено, документ остался черновиком');
  -- конфликт снимается повторным вводом факта
  perform pg_temp.good(pg_temp.setline(v_c, 'Мясо', '2', null), 'повторный ввод факта равного остатку');
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_c)), 'подтверждение после исправления');
  perform pg_temp.ok((j ->> 'adjusted')::int = 0, 'без корректировок');
  -- причина обязательна при расхождении (не короче 3 знаков); всё или ничего
  v_c := pg_temp.mkcount('c6');
  perform pg_temp.good(pg_temp.setline(v_c, 'Булочка', '100', 'бой при хранении'), 'булочки с причиной');
  perform pg_temp.good(pg_temp.setline(v_c, 'Мясо', '1', 'ок'), 'мясо с короткой причиной');
  n0 := pg_temp.nmov();
  r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_c));
  perform pg_temp.bad(r, 'REASON_REQUIRED', 'причина короче 3 знаков');
  perform pg_temp.ok(split_part(r, '|', 4) = 'Мясо' and pg_temp.nmov() = n0, 'названы товары без причины; ни одна строка не проведена (всё или ничего)');
  perform pg_temp.good(pg_temp.setline(v_c, 'Мясо', '1', 'усушка при хранении'), 'причина исправлена');
  j := pg_temp.good(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_c)), 'подтверждение');
  perform pg_temp.ok((j ->> 'adjusted')::int = 2 and pg_temp.stock('Булочка') = 100 and pg_temp.stock('Мясо') = 1, 'проведены обе строки');
  perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сверка') = '[]'::jsonb, 'журнал сходится с остатками');
  raise notice 'ТЕСТ 2 (D17: движения после ввода, повторный ввод, конфликт, причины): OK';
end $t$;

-- ---------- 3. Неизменяемость подтверждённого и отменённого документа; корректирующая операция ----------
do $t$
declare v_c bigint := (select v::bigint from ctx where k = 'c0'); v_d bigint; j jsonb; n0 integer;
begin
  begin update public.stock_count_lines set actual = 1 where count_id = v_c; raise exception 'FAIL: строки подтверждённого правятся'; exception when others then perform pg_temp.ok(sqlerrm = 'COUNT_IS_FROZEN', 'UPDATE строк: ' || sqlerrm); end;
  begin delete from public.stock_count_lines where count_id = v_c; raise exception 'FAIL: строки подтверждённого удаляются'; exception when others then perform pg_temp.ok(sqlerrm = 'COUNT_IS_FROZEN', 'DELETE строк: ' || sqlerrm); end;
  begin insert into public.stock_count_lines (count_id, product_id, actual, expected_at_entry, entry_movement_id) values (v_c, pg_temp.pid('Булочка'), 1, 1, 0); raise exception 'FAIL: строка добавлена'; exception when others then perform pg_temp.ok(sqlerrm = 'COUNT_IS_FROZEN', 'INSERT строки: ' || sqlerrm); end;
  begin update public.stock_counts set note = 'правка' where id = v_c; raise exception 'FAIL: документ правится'; exception when others then perform pg_temp.ok(sqlerrm = 'COUNT_IS_FROZEN', 'UPDATE документа: ' || sqlerrm); end;
  begin delete from public.stock_counts where id = v_c; raise exception 'FAIL: документ удалён'; exception when others then perform pg_temp.ok(sqlerrm = 'COUNT_IS_PERMANENT', 'DELETE документа: ' || sqlerrm); end;
  perform pg_temp.bad(pg_temp.setline(v_c, 'Булочка', '5', 'правка'), 'COUNT_NOT_DRAFT', 'ввод факта в подтверждённый документ');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_cancel_count(%s, 'ошибка')::text$q$, v_c)), 'COUNT_CONFIRMED_IMMUTABLE', 'отмена подтверждённого документа');
  -- повторное движение по тому же документу и товару невозможно на уровне базы
  begin perform public._stock_post(pg_temp.pid('Булочка'), 1, 'count', null, v_c, null, 'повтор', null); raise exception 'FAIL: второе движение по документу прошло'; exception when unique_violation then null; end;
  -- исправление — только новой операцией
  n0 := pg_temp.nmov();
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, -3, 'исправление после инвентаризации')::text$q$, pg_temp.u('fix1'), pg_temp.pid('Булочка'))), 'корректирующая операция');
  perform pg_temp.ok(not (j ->> 'duplicate')::boolean and pg_temp.nmov() = n0 + 1 and (select kind from public.stock_movements order by id desc limit 1) = 'adjust', 'корректировка записана движением adjust');
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, -3, 'исправление после инвентаризации')::text$q$, pg_temp.u('fix1'), pg_temp.pid('Булочка'))), 'повтор корректировки');
  perform pg_temp.ok((j ->> 'duplicate')::boolean and pg_temp.nmov() = n0 + 1, 'повтор по ключу ничего не меняет');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, -100000, 'слишком много')::text$q$, pg_temp.u('fix2'), pg_temp.pid('Булочка'))), 'INSUFFICIENT_STOCK', 'корректировка ниже нуля');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, 0, 'нулевая')::text$q$, pg_temp.u('fix3'), pg_temp.pid('Булочка'))), 'INVALID_LINE', 'нулевая корректировка');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, 1, '')::text$q$, pg_temp.u('fix4'), pg_temp.pid('Булочка'))), 'REASON_REQUIRED', 'корректировка без причины');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_stock_adjust(null, 1, 1, 'причина')::text$q$), 'INVALID_LINE', 'нет ключа операции');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_stock_adjust(gen_random_uuid(), 999999, 1, 'причина')::text$q$), 'PRODUCT_NOT_FOUND', 'нет товара');
  -- отмена черновика
  v_d := pg_temp.mkcount('c7');
  perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_cancel_count(%s, '')::text$q$, v_d)), 'REASON_REQUIRED', 'отмена без причины');
  j := pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_count(%s, 'не нужна')::text$q$, v_d)), 'отмена черновика');
  perform pg_temp.ok(not (j ->> 'duplicate')::boolean and (select status from public.stock_counts where id = v_d) = 'cancelled', 'черновик отменён');
  perform pg_temp.ok((pg_temp.good(pg_temp.adm(format($q$select public.admin_cancel_count(%s, 'не нужна')::text$q$, v_d)), 'повтор') ->> 'duplicate')::boolean, 'повторная отмена ничего не меняет');
  perform pg_temp.bad(pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_d)), 'COUNT_CANCELLED', 'подтверждение отменённого');
  perform pg_temp.bad(pg_temp.setline(v_d, 'Булочка', '5', 'правка'), 'COUNT_NOT_DRAFT', 'ввод факта в отменённый');
  begin update public.stock_counts set note = 'правка' where id = v_d; raise exception 'FAIL: отменённый правится'; exception when others then perform pg_temp.ok(sqlerrm = 'COUNT_IS_FROZEN', 'правка отменённого: ' || sqlerrm); end;
  -- чтение
  j := pg_temp.good(pg_temp.adm(format('select public.admin_count_get(%s)::text', v_c)), 'документ');
  perform pg_temp.ok(jsonb_array_length(j -> 'lines') = 2 and j ->> 'status' = 'confirmed', 'в документе две строки, статус confirmed');
  perform pg_temp.ok(jsonb_array_length(pg_temp.good(pg_temp.adm($q$select public.admin_counts_list('confirmed')::text$q$), 'список подтверждённых')) = 7, 'подтверждённых документов 7 (c0–c6)');
  perform pg_temp.ok(jsonb_array_length(pg_temp.good(pg_temp.adm($q$select public.admin_counts_list('cancelled')::text$q$), 'список отменённых')) = 1, 'отменённый документ один (c7)');
  perform pg_temp.bad(pg_temp.adm($q$select public.admin_counts_list('bogus')::text$q$), 'INVALID_DATA', 'неверный статус в фильтре');
  perform pg_temp.bad(pg_temp.adm('select public.admin_count_get(999999)::text'), 'COUNT_NOT_FOUND', 'нет документа');
  raise notice 'ТЕСТ 3 (неизменяемость, корректирующая операция, отмена черновика): OK';
end $t$;

-- ---------- 4. Права ----------
do $t$
declare q text; v_c bigint := (select v::bigint from ctx where k = 'c0'); t text;
begin
  foreach q in array array[format($q$select public.admin_create_count(%L::uuid, '')::text$q$, pg_temp.u('z')), format('select public.admin_set_count_line(%s, 1, 1, null)::text', v_c),
                           format('select public.admin_confirm_count(%s)::text', v_c), format($q$select public.admin_cancel_count(%s, 'причина')::text$q$, v_c),
                           format($q$select public.admin_stock_adjust(%L::uuid, 1, 1, 'причина')::text$q$, pg_temp.u('w')), format('select public.admin_count_get(%s)::text', v_c),
                           'select public.admin_counts_list()::text'] loop
    perform pg_temp.denied(pg_temp.anon(q), 'anon: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.cas(q), 'ADMIN_REQUIRED', 'кассир не подтверждает и не корректирует: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.kit(q), 'ADMIN_REQUIRED', 'кухня: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.bar(q), 'ADMIN_REQUIRED', 'бар: ' || left(q, 50));
    perform pg_temp.bad(pg_temp.ina(q), 'ADMIN_REQUIRED', 'неактивный админ: ' || left(q, 50));
  end loop;
  foreach t in array array['stock_counts', 'stock_count_lines'] loop
    perform pg_temp.denied(pg_temp.anon('select count(*)::text from public.' || t), 'anon читает ' || t);
    perform pg_temp.denied(pg_temp.adm('select count(*)::text from public.' || t), 'администратор (authenticated) читает ' || t || ' напрямую');
    perform pg_temp.denied(pg_temp.cas('delete from public.' || t), 'кассир пишет ' || t);
  end loop;
  perform pg_temp.denied(pg_temp.adm('select public._count_guard()::text'), 'триггерная функция доступна через API');
  raise notice 'ТЕСТ 4 (права): OK';
end $t$;

select 'ВСЕ ПРОВЕРКИ МИГРАЦИИ 22 ПРОЙДЕНЫ';
rollback;
