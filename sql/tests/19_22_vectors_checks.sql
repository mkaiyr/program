-- =====================================================================
-- ГЕНЕРИРУЕТСЯ gen_vector_sql.py из inventory_vectors_v2.json — НЕ ПРАВИТЬ РУКАМИ (перегенерировать).
-- SQL-проверка складских правил по векторам: вызывает РЕАЛЬНЫЕ функции миграций 19–22 и 11 под ролями cashier/admin.
-- Нужны: миграции 01–16, 18, 19, 20, 21, 22 на ТЕСТОВОЙ базе без данных склада и каталога (названия товаров и блюд берутся из векторов).
-- НИЧЕГО НЕ СОХРАНЯЕТ: каждый сценарий откатывается отдельно, в конце rollback. Успех: последняя строка 'ВСЕ ВЕКТОРЫ СКЛАДА ПРОЙДЕНЫ'.
-- =====================================================================
\set ON_ERROR_STOP on
begin;

create function pg_temp.try_as(p_role text, p_uid uuid, p_sql text) returns text language plpgsql as $$
declare v text; d text;
begin
  perform set_config('request.jwt.claims', case when p_uid is null then json_build_object('role', p_role)::text else json_build_object('sub', p_uid::text, 'role', p_role)::text end, true);
  execute format('set local role %I', p_role);
  begin
    execute p_sql into v;
    execute 'reset role';
    return 'OK|' || coalesce(v, '');
  exception when others then
    get stacked diagnostics d = pg_exception_detail;
    execute 'reset role';
    return 'ERR|' || sqlstate || '|' || sqlerrm || '|' || coalesce(d, '');
  end;
end $$;
create temp table ctx (k text primary key, v text);
create function pg_temp.adm(p_sql text) returns text language sql as $$ select pg_temp.try_as('authenticated', '00000000-0000-4000-8000-0000000000a1'::uuid, p_sql) $$;
create function pg_temp.cas(p_sql text) returns text language sql as $$ select pg_temp.try_as('authenticated', '00000000-0000-4000-8000-0000000000c1'::uuid, p_sql) $$;
create function pg_temp.ok(p_cond boolean, p_msg text) returns void language plpgsql as $$ begin if p_cond is not true then raise exception 'FAIL: %', p_msg; end if; end $$;
create function pg_temp.good(p_res text, p_msg text) returns jsonb language plpgsql as $$
begin
  if p_res not like 'OK|%' then raise exception 'FAIL: % — ожидался успех, получено %', p_msg, p_res; end if;
  return nullif(substr(p_res, 4), '')::jsonb;
end $$;
create function pg_temp.bad(p_res text, p_code text, p_msg text) returns void language plpgsql as $$
begin
  if p_res not like 'ERR|%' or split_part(p_res, '|', 3) <> p_code then raise exception 'FAIL: % — ожидалась ошибка %, получено %', p_msg, p_code, p_res; end if;
end $$;
create function pg_temp.pid(n text) returns bigint language sql as $$ select id from public.stock_products where name = n $$;
create function pg_temp.did(n text) returns bigint language sql as $$ select id from public.menu_items where name = n and rejected_at is null $$;
create function pg_temp.o(vec integer) returns bigint language sql as $$ select v::bigint from ctx where k = 'o:' || vec $$;
create function pg_temp.u(s text) returns uuid language sql as $$ select md5(s)::uuid $$;
create function pg_temp.detail_names(p_res text) returns text[] language sql as $$
  select coalesce(array_agg(trim(x) order by trim(x)), '{}') from unnest(string_to_array(split_part(p_res, '|', 4), ',')) x where trim(x) <> '' $$;
create function pg_temp.mv(p_order bigint, p_kind text, p_sign integer) returns jsonb language sql as $$
  select coalesce(jsonb_object_agg(z.n, z.s), '{}'::jsonb) from (select p.name n, p_sign * sum(m.delta) s from public.stock_movements m
    join public.stock_products p on p.id = m.product_id where m.order_id = p_order and m.kind = p_kind group by p.name) z $$;
create function pg_temp.mv_op(p_kind text, p_op uuid) returns jsonb language sql as $$
  select coalesce(jsonb_object_agg(z.n, z.s), '{}'::jsonb) from (select p.name n, sum(m.delta) s from public.stock_movements m
    join public.stock_products p on p.id = m.product_id where m.kind = p_kind and m.op_key = p_op group by p.name) z $$;
create function pg_temp.same_map(a jsonb, b jsonb, msg text) returns void language plpgsql as $$
declare k text;
begin
  if (select coalesce(array_agg(x order by x), '{}') from jsonb_object_keys(a) x) is distinct from (select coalesce(array_agg(x order by x), '{}') from jsonb_object_keys(b) x) then
    raise exception 'FAIL: % — ключи %, ожидалось %', msg, a, b;
  end if;
  for k in select jsonb_object_keys(b) loop
    if (a ->> k)::numeric <> (b ->> k)::numeric then raise exception 'FAIL: % — %: %, ожидалось %', msg, k, a ->> k, b ->> k; end if;
  end loop;
end $$;
create function pg_temp.same_list(a jsonb, b jsonb, msg text) returns void language plpgsql as $$
begin
  if (select coalesce(array_agg(x order by x), '{}') from jsonb_array_elements_text(coalesce(a, '[]'::jsonb)) x) is distinct from
     (select coalesce(array_agg(x order by x), '{}') from jsonb_array_elements_text(b) x) then
    raise exception 'FAIL: % — %, ожидалось %', msg, a, b;
  end if;
end $$;
create function pg_temp.same_names(a text[], b jsonb, msg text) returns void language plpgsql as $$
begin
  if a is distinct from (select coalesce(array_agg(x order by x), '{}') from jsonb_array_elements_text(b) x) then raise exception 'FAIL: % — %, ожидалось %', msg, a, b; end if;
end $$;
create function pg_temp.same_fields(arr jsonb, expected jsonb, msg text) returns void language plpgsql as $$
declare e jsonb;
begin
  for e in select x from jsonb_array_elements(arr) x loop
    if (select array_agg(k order by k) from jsonb_object_keys(e) k) is distinct from (select array_agg(x order by x) from jsonb_array_elements_text(expected) x) then
      raise exception 'FAIL: % — поля %, ожидалось %', msg, e, expected;
    end if;
  end loop;
end $$;
create function pg_temp.diffs_named(d jsonb) returns jsonb language sql as $$
  select coalesce(jsonb_object_agg(p.name, x.value::text::numeric), '{}'::jsonb) from jsonb_each(d) x join public.stock_products p on p.id = x.key::bigint $$;
create function pg_temp.warn_eq(a jsonb, b jsonb, msg text) returns void language plpgsql as $$
declare k text;
begin
  if b is null or b = 'null'::jsonb then
    if a is not null and a <> 'null'::jsonb then raise exception 'FAIL: % — ожидалось отсутствие предупреждения, получено %', msg, a; end if;
    return;
  end if;
  if a is null or a = 'null'::jsonb then raise exception 'FAIL: % — предупреждения нет, ожидалось %', msg, b; end if;
  if (select array_agg(x order by x) from jsonb_object_keys(a) x) is distinct from (select array_agg(x order by x) from jsonb_object_keys(b) x) then
    raise exception 'FAIL: % — ключи предупреждения %, ожидалось %', msg, a, b;
  end if;
  for k in select jsonb_object_keys(b) loop perform pg_temp.same_list(a -> k, b -> k, msg || ' / ' || k); end loop;
end $$;

insert into auth.users (id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, confirmation_token, recovery_token, email_change_token_new, email_change)
values ('00000000-0000-4000-8000-0000000000a1', 'authenticated', 'authenticated', 'vec-admin@bistro.local', extensions.crypt('x', extensions.gen_salt('bf')), now(), now(), now(), '', '', '', ''),
       ('00000000-0000-4000-8000-0000000000c1', 'authenticated', 'authenticated', 'vec-cashier@bistro.local', extensions.crypt('x', extensions.gen_salt('bf')), now(), now(), now(), '', '', '', '');
insert into public.profiles (id, full_name, role, is_active, employee_code) values ('00000000-0000-4000-8000-0000000000a1', 'Вектор Админ', 'admin', true, '7001'), ('00000000-0000-4000-8000-0000000000c1', 'Вектор Кассир', 'cashier', true, '7002');
insert into public.menu_categories (name) values ('ВЕКТОР');

-- Проверка единиц: convert_qty (внутренняя функция, вызывается от имени владельца базы)
do $t$
declare v numeric;
begin
  v := public.convert_qty(1.5::numeric, 'кг', 'г'); if v <> 1500.000000::numeric then raise exception 'FAIL: единицы 1.5 кг→г: %, ожидалось 1500.000000', v; end if;
  v := public.convert_qty(250::numeric, 'мл', 'л'); if v <> 0.250000::numeric then raise exception 'FAIL: единицы 250 мл→л: %, ожидалось 0.250000', v; end if;
  v := public.convert_qty(3::numeric, 'шт', 'шт.'); if v <> 3.000000::numeric then raise exception 'FAIL: единицы 3 шт→шт.: %, ожидалось 3.000000', v; end if;
  v := public.convert_qty(0.0004::numeric, 'кг', 'г'); if v <> 0.400000::numeric then raise exception 'FAIL: единицы 0.0004 кг→г: %, ожидалось 0.400000', v; end if;
  begin v := public.convert_qty(1::numeric, 'кг', 'шт'); raise exception 'FAIL: единицы 1 кг→шт: ожидалась ошибка UNIT_MISMATCH';
  exception when others then if sqlerrm <> 'UNIT_MISMATCH' then raise exception 'FAIL: единицы: ожидалась %, получено %', 'UNIT_MISMATCH', sqlerrm; end if; end;
  begin v := public.convert_qty(1::numeric, 'л', 'г'); raise exception 'FAIL: единицы 1 л→г: ожидалась ошибка UNIT_MISMATCH';
  exception when others then if sqlerrm <> 'UNIT_MISMATCH' then raise exception 'FAIL: единицы: ожидалась %, получено %', 'UNIT_MISMATCH', sqlerrm; end if; end;
  begin v := public.convert_qty(1::numeric, 'фунт', 'г'); raise exception 'FAIL: единицы 1 фунт→г: ожидалась ошибка UNKNOWN_UNIT';
  exception when others then if sqlerrm <> 'UNKNOWN_UNIT' then raise exception 'FAIL: единицы: ожидалась %, получено %', 'UNKNOWN_UNIT', sqlerrm; end if; end;
  v := public.convert_qty(0.4::numeric, 'г', 'кг'); if v <> 0.000400::numeric then raise exception 'FAIL: единицы 0.4 г→кг: %, ожидалось 0.000400', v; end if;
  v := public.convert_qty(0.0004::numeric, 'г', 'кг'); if v <> 0.000000::numeric then raise exception 'FAIL: единицы 0.0004 г→кг: %, ожидалось 0.000000', v; end if;
  v := public.convert_qty(0.0005::numeric, 'г', 'кг'); if v <> 0.000001::numeric then raise exception 'FAIL: единицы 0.0005 г→кг: %, ожидалось 0.000001', v; end if;
  v := public.convert_qty(1.2345675::numeric, 'кг', 'кг'); if v <> 1.234568::numeric then raise exception 'FAIL: единицы 1.2345675 кг→кг: %, ожидалось 1.234568', v; end if;
  raise notice 'ЕДИНИЦЫ: OK';
end $t$;

-- ===== Сценарий 1: продажа списывает по карте с пересчётом единиц =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc1-o1'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 1, шаг 1 (sell)');
    insert into ctx values ('o:1', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 1, шаг 1 (sell): duplicate');
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(1), 'sale', -1), '{"bun": "2.000000", "meat": "0.300000", "cheese": "40.000000", "sauce": "60.000000"}'::jsonb, 'сценарий 1, шаг 1 (sell): списано');
    perform pg_temp.same_list((select s.warning -> 'no_recipe' from public.order_stock_ops s where s.order_id = pg_temp.o(1) and s.kind = 'sale'), '[]'::jsonb, 'сценарий 1, шаг 1 (sell): missing_recipe');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 98.000000::numeric, 'сценарий 1: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.700000::numeric, 'сценарий 1: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1960.000000::numeric, 'сценарий 1: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4940.000000::numeric, 'сценарий 1: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 1: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 1: сверка журнала') = '[]'::jsonb, 'сценарий 1: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 1: OK — продажа списывает по карте с пересчётом единиц';
end $t$;

-- ===== Сценарий 2: повторная обработка заказа не списывает второй раз =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc2-o7'), format('[{"menu_item_id":%s,"quantity":1,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 2, шаг 1 (sell)');
    insert into ctx values ('o:7', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 2, шаг 1 (sell): duplicate');
    -- шаг 2: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc2-o7'), format('[{"menu_item_id":%s,"quantity":1,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 2, шаг 2 (sell)');
    insert into ctx values ('o:7', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 2, шаг 2 (sell): duplicate');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 99.000000::numeric, 'сценарий 2: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.850000::numeric, 'сценарий 2: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1980.000000::numeric, 'сценарий 2: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4970.000000::numeric, 'сценарий 2: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 2: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 2: сверка журнала') = '[]'::jsonb, 'сценарий 2: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 2: OK — повторная обработка заказа не списывает второй раз';
end $t$;

-- ===== Сценарий 3: нехватка одного продукта отклоняет заказ целиком =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 0.2::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc3-o2'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    perform pg_temp.bad(r, 'INSUFFICIENT_STOCK', 'сценарий 3, шаг 1 (sell)');
    perform pg_temp.same_names(pg_temp.detail_names(r), '["meat"]'::jsonb, 'сценарий 3, шаг 1 (sell): недостающие');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 3: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 0.200000::numeric, 'сценарий 3: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 3: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 3: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 0, 'сценарий 3: длина журнала (0)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 3: сверка журнала') = '[]'::jsonb, 'сценарий 3: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 3: OK — нехватка одного продукта отклоняет заказ целиком';
end $t$;

-- ===== Сценарий 4: блюдо без технологической карты ничего не списывает и попадает в предупреждение =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('unknown', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc4-o3'), format('[{"menu_item_id":%s,"quantity":3,"expected_price":1000},{"menu_item_id":%s,"quantity":1,"expected_price":1000},{"menu_item_id":%s,"quantity":1,"expected_price":1000}]', pg_temp.did('tea'), pg_temp.did('burger'), pg_temp.did('unknown'))));
    j := pg_temp.good(r, 'сценарий 4, шаг 1 (sell)');
    insert into ctx values ('o:3', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 4, шаг 1 (sell): duplicate');
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(3), 'sale', -1), '{"bun": "1.000000", "meat": "0.150000", "cheese": "20.000000", "sauce": "30.000000"}'::jsonb, 'сценарий 4, шаг 1 (sell): списано');
    perform pg_temp.same_list((select s.warning -> 'no_recipe' from public.order_stock_ops s where s.order_id = pg_temp.o(3) and s.kind = 'sale'), '["tea", "unknown"]'::jsonb, 'сценарий 4, шаг 1 (sell): missing_recipe');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 99.000000::numeric, 'сценарий 4: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.850000::numeric, 'сценарий 4: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1980.000000::numeric, 'сценарий 4: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4970.000000::numeric, 'сценарий 4: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 4: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 4: сверка журнала') = '[]'::jsonb, 'сценарий 4: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 4: OK — блюдо без технологической карты ничего не списывает и попадает в преду';
end $t$;

-- ===== Сценарий 5: поступление увеличивает остаток один раз, суммирует строки =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    insert into public.suppliers (name) values ('Поставщик вектора') returning id into v_sup;
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: receipt
    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('sc5-rc-10'), v_sup, format('[{"product_id":%s,"qty":5,"unit":"кг","unit_price":2500},{"product_id":%s,"qty":500,"unit":"г","unit_price":4.5}]', pg_temp.pid('meat'), pg_temp.pid('cheese'))));
    j := pg_temp.good(r, 'сценарий 5, шаг 1 (receipt)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 5, шаг 1 (receipt): duplicate');
    insert into ctx values ('r:10', j ->> 'receipt_id') on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'total')::numeric = 14750.00::numeric, 'сценарий 5, шаг 1 (receipt): сумма документа');
    perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', j ->> 'receipt_id')), 'сценарий 5, шаг 1 (receipt): подтверждение');
    -- шаг 2: receipt
    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('sc5-rc-10'), v_sup, format('[{"product_id":%s,"qty":5,"unit":"кг","unit_price":2500},{"product_id":%s,"qty":500,"unit":"г","unit_price":4.5}]', pg_temp.pid('meat'), pg_temp.pid('cheese'))));
    j := pg_temp.good(r, 'сценарий 5, шаг 2 (receipt)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 5, шаг 2 (receipt): duplicate');
    insert into ctx values ('r:10', j ->> 'receipt_id') on conflict (k) do nothing;
    -- шаг 3: receipt
    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('sc5-rc-10'), v_sup, format('[{"product_id":%s,"qty":6,"unit":"кг","unit_price":2500}]', pg_temp.pid('meat'))));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 5, шаг 3 (receipt)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 5: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 15.000000::numeric, 'сценарий 5: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2500.000000::numeric, 'сценарий 5: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 5: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 2, 'сценарий 5: длина журнала (2)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 5: сверка журнала') = '[]'::jsonb, 'сценарий 5: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 5: OK — поступление увеличивает остаток один раз, суммирует строки';
end $t$;

-- ===== Сценарий 6: поступление в другой единице пересчитывается в единицу склада =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    insert into public.suppliers (name) values ('Поставщик вектора') returning id into v_sup;
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: receipt
    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('sc6-rc-11'), v_sup, format('[{"product_id":%s,"qty":2,"unit":"кг","unit_price":3000}]', pg_temp.pid('cheese'))));
    j := pg_temp.good(r, 'сценарий 6, шаг 1 (receipt)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 6, шаг 1 (receipt): duplicate');
    insert into ctx values ('r:11', j ->> 'receipt_id') on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'total')::numeric = 6000.00::numeric, 'сценарий 6, шаг 1 (receipt): сумма документа');
    perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', j ->> 'receipt_id')), 'сценарий 6, шаг 1 (receipt): подтверждение');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 6: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.000000::numeric, 'сценарий 6: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 4000.000000::numeric, 'сценарий 6: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 6: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 1, 'сценарий 6: длина журнала (1)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 6: сверка журнала') = '[]'::jsonb, 'сценарий 6: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 6: OK — поступление в другой единице пересчитывается в единицу склада';
end $t$;

-- ===== Сценарий 7: поступление с неверной строкой отклоняется целиком =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    insert into public.suppliers (name) values ('Поставщик вектора') returning id into v_sup;
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: receipt
    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('sc7-rc-12'), v_sup, format('[{"product_id":%s,"qty":1,"unit":"кг","unit_price":100},{"product_id":%s,"qty":-5,"unit":"г","unit_price":1}]', pg_temp.pid('meat'), pg_temp.pid('cheese'))));
    perform pg_temp.bad(r, 'INVALID_LINE', 'сценарий 7, шаг 1 (receipt)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 7: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.000000::numeric, 'сценарий 7: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 7: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 7: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 0, 'сценарий 7: длина журнала (0)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 7: сверка журнала') = '[]'::jsonb, 'сценарий 7: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 7: OK — поступление с неверной строкой отклоняется целиком';
end $t$;

-- ===== Сценарий 8: инвентаризация пишет корректировку с причиной и не повторяется =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: count
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, '')::text$q$, pg_temp.u('sc8-cnt-20'))), 'сценарий 8, шаг 1 (count): создание');
    v_cid := (j ->> 'count_id')::bigint; insert into ctx values ('c:20', v_cid::text) on conflict (k) do nothing;
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('bun'), '98', 'бой при хранении')), 'сценарий 8, шаг 1 (count): строка');
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('meat'), '10', null)), 'сценарий 8, шаг 1 (count): строка');
    r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_cid));
    j := pg_temp.good(r, 'сценарий 8, шаг 1 (count)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 8, шаг 1 (count): duplicate');
    perform pg_temp.same_map(pg_temp.diffs_named(j -> 'diffs'), '{"bun": "-2.000000", "meat": "0.000000"}'::jsonb, 'сценарий 8, шаг 1 (count): расхождения');
    -- шаг 2: count
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, '')::text$q$, pg_temp.u('sc8-cnt-20'))), 'сценарий 8, шаг 2 (count): создание');
    v_cid := (j ->> 'count_id')::bigint; insert into ctx values ('c:20', v_cid::text) on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'duplicate')::boolean and j ->> 'status' = 'confirmed', 'сценарий 8, шаг 2 (count): повтор документа');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 98.000000::numeric, 'сценарий 8: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.000000::numeric, 'сценарий 8: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 8: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 8: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 1, 'сценарий 8: длина журнала (1)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 8: сверка журнала') = '[]'::jsonb, 'сценарий 8: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 8: OK — инвентаризация пишет корректировку с причиной и не повторяется';
end $t$;

-- ===== Сценарий 9: расхождение без причины и отрицательный факт отклоняются =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: count
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, '')::text$q$, pg_temp.u('sc9-cnt-21'))), 'сценарий 9, шаг 1 (count): создание');
    v_cid := (j ->> 'count_id')::bigint; insert into ctx values ('c:21', v_cid::text) on conflict (k) do nothing;
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('bun'), '90', null)), 'сценарий 9, шаг 1 (count): строка');
    r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_cid));
    perform pg_temp.bad(r, 'REASON_REQUIRED', 'сценарий 9, шаг 1 (count)');
    -- шаг 2: count
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, '')::text$q$, pg_temp.u('sc9-cnt-22'))), 'сценарий 9, шаг 2 (count): создание');
    v_cid := (j ->> 'count_id')::bigint; insert into ctx values ('c:22', v_cid::text) on conflict (k) do nothing;
    perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('bun'), '-1', 'ошибка')), 'NEGATIVE_ACTUAL', 'сценарий 9, шаг 2 (count)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 9: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.000000::numeric, 'сценарий 9: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 9: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 9: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 0, 'сценарий 9: длина журнала (0)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 9: сверка журнала') = '[]'::jsonb, 'сценарий 9: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 9: OK — расхождение без причины и отрицательный факт отклоняются';
end $t$;

-- ===== Сценарий 10: после продажи остаток можно довести до нуля, но не ниже =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 2::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 0.3::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 40::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 60::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc10-o5'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 10, шаг 1 (sell)');
    insert into ctx values ('o:5', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 10, шаг 1 (sell): duplicate');
    -- шаг 2: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc10-o6'), format('[{"menu_item_id":%s,"quantity":1,"expected_price":1000}]', pg_temp.did('burger'))));
    perform pg_temp.bad(r, 'INSUFFICIENT_STOCK', 'сценарий 10, шаг 2 (sell)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 0.000000::numeric, 'сценарий 10: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 0.000000::numeric, 'сценарий 10: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 0.000000::numeric, 'сценарий 10: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 0.000000::numeric, 'сценарий 10: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 10: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 10: сверка журнала') = '[]'::jsonb, 'сценарий 10: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 10: OK — после продажи остаток можно довести до нуля, но не ниже';
end $t$;

-- ===== Сценарий 11: принятие заказа сайта списывает один раз; повторное принятие ничего не списывает =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc11-o30'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 11, шаг 1 (sell)');
    insert into ctx values ('o:30', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 11, шаг 1 (sell): duplicate');
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(30), 'sale', -1), '{"bun": "2.000000", "meat": "0.300000", "cheese": "40.000000", "sauce": "60.000000"}'::jsonb, 'сценарий 11, шаг 1 (sell): списано');
    -- шаг 2: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc11-o30'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 11, шаг 2 (sell)');
    insert into ctx values ('o:30', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 11, шаг 2 (sell): duplicate');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 98.000000::numeric, 'сценарий 11: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.700000::numeric, 'сценарий 11: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1960.000000::numeric, 'сценарий 11: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4940.000000::numeric, 'сценарий 11: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 11: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 11: сверка журнала') = '[]'::jsonb, 'сценарий 11: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 11: OK — принятие заказа сайта списывает один раз; повторное принятие ничего не';
end $t$;

-- ===== Сценарий 12: отмена до начала приготовления возвращает всё списанное один раз =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc12-o4'), format('[{"menu_item_id":%s,"quantity":3,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 12, шаг 1 (sell)');
    insert into ctx values ('o:4', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 12, шаг 1 (sell): duplicate');
    -- шаг 2: cancel
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(4));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(4))), 'сценарий 12, шаг 2 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(4));
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(4), 'cancel', 1), '{"bun": "3.000000", "meat": "0.450000", "cheese": "60.000000", "sauce": "90.000000"}'::jsonb, 'сценарий 12, шаг 2 (cancel): возвращено');
    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(4))), 'сценарий 12, шаг 2 (cancel)') ->> 'manual_required')::boolean = false, 'сценарий 12, шаг 2 (cancel): manual_required');
    -- шаг 3: cancel
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(4));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(4))), 'сценарий 12, шаг 3 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(4));
    perform pg_temp.ok(not (j ->> 'changed')::boolean and n1 = n0, 'сценарий 12, шаг 3 (cancel): повторная отмена ничего не меняет');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 12: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.000000::numeric, 'сценарий 12: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 12: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 12: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 8, 'сценарий 12: длина журнала (8)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 12: сверка журнала') = '[]'::jsonb, 'сценарий 12: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 12: OK — отмена до начала приготовления возвращает всё списанное один раз';
end $t$;

-- ===== Сценарий 13: отмена после начала приготовления ничего не возвращает автоматически =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc13-o5'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 13, шаг 1 (sell)');
    insert into ctx values ('o:5', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 13, шаг 1 (sell): duplicate');
    -- шаг 2: cancel
    update public.order_stations set status = 'preparing' where order_id = pg_temp.o(5) and status = 'accepted';
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(5));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(5))), 'сценарий 13, шаг 2 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(5));
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(5), 'cancel', 1), '{}'::jsonb, 'сценарий 13, шаг 2 (cancel): возвращено');
    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(5))), 'сценарий 13, шаг 2 (cancel)') ->> 'manual_required')::boolean = true, 'сценарий 13, шаг 2 (cancel): manual_required');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 98.000000::numeric, 'сценарий 13: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.700000::numeric, 'сценарий 13: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1960.000000::numeric, 'сценарий 13: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4940.000000::numeric, 'сценарий 13: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 13: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 13: сверка журнала') = '[]'::jsonb, 'сценарий 13: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 13: OK — отмена после начала приготовления ничего не возвращает автоматически';
end $t$;

-- ===== Сценарий 14: после начала приготовления возвращаются только указанные пригодные продукты, с причиной и в пределах списанного =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc14-o6'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 14, шаг 1 (sell)');
    insert into ctx values ('o:6', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 14, шаг 1 (sell): duplicate');
    -- шаг 2: cancel
    update public.order_stations set status = 'preparing' where order_id = pg_temp.o(6) and status = 'accepted';
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(6));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(6))), 'сценарий 14, шаг 2 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(6));
    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(6))), 'сценарий 14, шаг 2 (cancel)') ->> 'manual_required')::boolean = true, 'сценарий 14, шаг 2 (cancel): manual_required');
    -- шаг 3: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(6), pg_temp.u('sc14-ret-r1'), format('[{"product_id":%s,"qty":2},{"product_id":%s,"qty":40}]', pg_temp.pid('bun'), pg_temp.pid('sauce')), 'булочки не вскрыты'));
    j := pg_temp.good(r, 'сценарий 14, шаг 3 (return)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 14, шаг 3 (return): duplicate');
    perform pg_temp.same_map(pg_temp.mv_op('return', pg_temp.u('sc14-ret-r1')), '{"bun": "2.000000", "sauce": "40.000000"}'::jsonb, 'сценарий 14, шаг 3 (return): возвращено');
    -- шаг 4: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(6), pg_temp.u('sc14-ret-r1'), format('[{"product_id":%s,"qty":2},{"product_id":%s,"qty":40}]', pg_temp.pid('bun'), pg_temp.pid('sauce')), 'булочки не вскрыты'));
    j := pg_temp.good(r, 'сценарий 14, шаг 4 (return)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 14, шаг 4 (return): duplicate');
    -- шаг 5: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(6), pg_temp.u('sc14-ret-r1'), format('[{"product_id":%s,"qty":2}]', pg_temp.pid('bun')), 'булочки не вскрыты'));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 14, шаг 5 (return)');
    -- шаг 6: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(6), pg_temp.u('sc14-ret-r1'), format('[{"product_id":%s,"qty":2},{"product_id":%s,"qty":40}]', pg_temp.pid('bun'), pg_temp.pid('sauce')), 'другая причина'));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 14, шаг 6 (return)');
    -- шаг 7: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(6), pg_temp.u('sc14-ret-r2'), format('[{"product_id":%s,"qty":30}]', pg_temp.pid('sauce')), 'ещё'));
    perform pg_temp.bad(r, 'RETURN_EXCEEDS', 'сценарий 14, шаг 7 (return)');
    -- шаг 8: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(6), pg_temp.u('sc14-ret-r3'), format('[{"product_id":%s,"qty":1}]', pg_temp.pid('bun')), ''));
    perform pg_temp.bad(r, 'REASON_REQUIRED', 'сценарий 14, шаг 8 (return)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 14: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.700000::numeric, 'сценарий 14: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1960.000000::numeric, 'сценарий 14: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4980.000000::numeric, 'сценарий 14: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 6, 'сценарий 14: длина журнала (6)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 14: сверка журнала') = '[]'::jsonb, 'сценарий 14: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 14: OK — после начала приготовления возвращаются только указанные пригодные про';
end $t$;

-- ===== Сценарий 15: возврат готового заказа: без автоматического возврата продуктов, только по явной операции =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc15-o7'), format('[{"menu_item_id":%s,"quantity":1,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 15, шаг 1 (sell)');
    insert into ctx values ('o:7', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 15, шаг 1 (sell): duplicate');
    -- шаг 2: cancel
    update public.order_stations set status = 'preparing' where order_id = pg_temp.o(7) and status = 'accepted';
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(7));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(7))), 'сценарий 15, шаг 2 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(7));
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(7), 'cancel', 1), '{}'::jsonb, 'сценарий 15, шаг 2 (cancel): возвращено');
    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(7))), 'сценарий 15, шаг 2 (cancel)') ->> 'manual_required')::boolean = true, 'сценарий 15, шаг 2 (cancel): manual_required');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 99.000000::numeric, 'сценарий 15: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.850000::numeric, 'сценарий 15: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1980.000000::numeric, 'сценарий 15: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4970.000000::numeric, 'сценарий 15: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 15: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 15: сверка журнала') = '[]'::jsonb, 'сценарий 15: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 15: OK — возврат готового заказа: без автоматического возврата продуктов, тольк';
end $t$;

-- ===== Сценарий 16: возврат не может превысить списанное, даже по нескольким операциям =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc16-o8'), format('[{"menu_item_id":%s,"quantity":1,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 16, шаг 1 (sell)');
    insert into ctx values ('o:8', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 16, шаг 1 (sell): duplicate');
    -- шаг 2: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(8), pg_temp.u('sc16-ret-a'), format('[{"product_id":%s,"qty":1}]', pg_temp.pid('bun')), 'ок (тест)'));
    j := pg_temp.good(r, 'сценарий 16, шаг 2 (return)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 16, шаг 2 (return): duplicate');
    -- шаг 3: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(8), pg_temp.u('sc16-ret-b'), format('[{"product_id":%s,"qty":1}]', pg_temp.pid('bun')), 'ок (тест)'));
    perform pg_temp.bad(r, 'RETURN_EXCEEDS', 'сценарий 16, шаг 3 (return)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 16: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.850000::numeric, 'сценарий 16: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1980.000000::numeric, 'сценарий 16: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4970.000000::numeric, 'сценарий 16: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 5, 'сценарий 16: длина журнала (5)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 16: сверка журнала') = '[]'::jsonb, 'сценарий 16: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 16: OK — возврат не может превысить списанное, даже по нескольким операциям';
end $t$;

-- ===== Сценарий 17: после возврата отмена до приготовления возвращает только остаток списанного =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc17-o9'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 17, шаг 1 (sell)');
    insert into ctx values ('o:9', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 17, шаг 1 (sell): duplicate');
    -- шаг 2: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(9), pg_temp.u('sc17-ret-a'), format('[{"product_id":%s,"qty":1}]', pg_temp.pid('bun')), 'ок (тест)'));
    j := pg_temp.good(r, 'сценарий 17, шаг 2 (return)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 17, шаг 2 (return): duplicate');
    -- шаг 3: cancel
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(9));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(9))), 'сценарий 17, шаг 3 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(9));
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(9), 'cancel', 1), '{"bun": "1.000000", "meat": "0.300000", "cheese": "40.000000", "sauce": "60.000000"}'::jsonb, 'сценарий 17, шаг 3 (cancel): возвращено');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 17: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.000000::numeric, 'сценарий 17: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 17: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 17: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 9, 'сценарий 17: длина журнала (9)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 17: сверка журнала') = '[]'::jsonb, 'сценарий 17: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 17: OK — после возврата отмена до приготовления возвращает только остаток списа';
end $t$;

-- ===== Сценарий 18: списание потерь: причина обязательна, не больше остатка, повтор по ключу не меняет =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: writeoff
    r := pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc18-loss-w1'), pg_temp.pid('meat'), '1.5', 'испортилось'));
    j := pg_temp.good(r, 'сценарий 18, шаг 1 (writeoff)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 18, шаг 1 (writeoff): duplicate');
    perform pg_temp.ok(j is null or j ->> 'written_off' is null or (j ->> 'written_off')::numeric = 1.500000::numeric, 'сценарий 18, шаг 1 (writeoff): written_off');
    -- шаг 2: writeoff
    r := pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc18-loss-w1'), pg_temp.pid('meat'), '1.5', 'испортилось'));
    j := pg_temp.good(r, 'сценарий 18, шаг 2 (writeoff)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 18, шаг 2 (writeoff): duplicate');
    -- шаг 3: writeoff
    r := pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc18-loss-w2'), pg_temp.pid('meat'), '0.5', ''));
    perform pg_temp.bad(r, 'REASON_REQUIRED', 'сценарий 18, шаг 3 (writeoff)');
    -- шаг 4: writeoff
    r := pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc18-loss-w3'), pg_temp.pid('meat'), '99', 'ошибка'));
    perform pg_temp.bad(r, 'INSUFFICIENT_STOCK', 'сценарий 18, шаг 4 (writeoff)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 18: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 8.500000::numeric, 'сценарий 18: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 18: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 18: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 1, 'сценарий 18: длина журнала (1)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 18: сверка журнала') = '[]'::jsonb, 'сценарий 18: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 18: OK — списание потерь: причина обязательна, не больше остатка, повтор по клю';
end $t$;

-- ===== Сценарий 19: складской статус блюда для кассы: хватает, не хватает, нет карты =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 0.1::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('unknown', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: status
    j := pg_temp.good(pg_temp.cas(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":1}]', pg_temp.did('burger')))), 'сценарий 19, шаг 1 (status)');
    perform pg_temp.ok((j ->> 'blocked')::boolean, 'сценарий 19, шаг 1 (status): blocked');
    perform pg_temp.same_names((select coalesce(array_agg(x ->> 'name' order by x ->> 'name'), '{}') from jsonb_array_elements(j -> 'short') x), '["meat"]'::jsonb, 'сценарий 19, шаг 1 (status): недостающие');
    -- шаг 2: status
    j := pg_temp.good(pg_temp.cas(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":1}]', pg_temp.did('tea')))), 'сценарий 19, шаг 2 (status)');
    perform pg_temp.ok(not (j ->> 'blocked')::boolean, 'сценарий 19, шаг 2 (status): не блокируется');
    perform pg_temp.ok(j -> 'no_recipe' ? 'tea', 'сценарий 19, шаг 2 (status): блюдо в списке no_recipe');
    -- шаг 3: status
    j := pg_temp.good(pg_temp.cas(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":1}]', pg_temp.did('unknown')))), 'сценарий 19, шаг 3 (status)');
    perform pg_temp.ok(not (j ->> 'blocked')::boolean, 'сценарий 19, шаг 3 (status): не блокируется');
    perform pg_temp.ok(j -> 'no_recipe' ? 'unknown', 'сценарий 19, шаг 3 (status): блюдо в списке no_recipe');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 19: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 0.100000::numeric, 'сценарий 19: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 19: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 19: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 0, 'сценарий 19: длина журнала (0)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 19: сверка журнала') = '[]'::jsonb, 'сценарий 19: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 19: OK — складской статус блюда для кассы: хватает, не хватает, нет карты';
end $t$;

-- ===== Сценарий 20: D14: малый расход в крупной единице суммируется без потери (0.4 г × 3 = 0.001200 кг) =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('salt', public._unit_norm('кг'));
    perform public._stock_post(pg_temp.pid('salt'), 1::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('dish_salt', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('dish_salt'), format('[{"product_id":%s,"qty":0.4,"unit":"г"}]', pg_temp.pid('salt')))), 'карта dish_salt');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc20-o40'), format('[{"menu_item_id":%s,"quantity":3,"expected_price":1000}]', pg_temp.did('dish_salt'))));
    j := pg_temp.good(r, 'сценарий 20, шаг 1 (sell)');
    insert into ctx values ('o:40', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 20, шаг 1 (sell): duplicate');
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(40), 'sale', -1), '{"salt": "0.001200"}'::jsonb, 'сценарий 20, шаг 1 (sell): списано');
    perform pg_temp.same_list((select s.warning -> 'no_recipe' from public.order_stock_ops s where s.order_id = pg_temp.o(40) and s.kind = 'sale'), '[]'::jsonb, 'сценарий 20, шаг 1 (sell): missing_recipe');
    perform pg_temp.ok((select stock from public.stock_products where name = 'salt') = 0.998800::numeric, 'сценарий 20: остаток salt');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 1, 'сценарий 20: длина журнала (1)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 20: сверка журнала') = '[]'::jsonb, 'сценарий 20: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 20: OK — D14: малый расход в крупной единице суммируется без потери (0.4 г × 3 ';
end $t$;

-- ===== Сценарий 21: D14: перевод единиц один раз после суммирования (0.3335 г × 3 → 0.001001 кг, а не 0.001002) =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('flour', public._unit_norm('кг'));
    perform public._stock_post(pg_temp.pid('flour'), 1::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('bread', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('bread'), format('[{"product_id":%s,"qty":0.3335,"unit":"г"}]', pg_temp.pid('flour')))), 'карта bread');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc21-o41'), format('[{"menu_item_id":%s,"quantity":3,"expected_price":1000}]', pg_temp.did('bread'))));
    j := pg_temp.good(r, 'сценарий 21, шаг 1 (sell)');
    insert into ctx values ('o:41', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 21, шаг 1 (sell): duplicate');
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(41), 'sale', -1), '{"flour": "0.001001"}'::jsonb, 'сценарий 21, шаг 1 (sell): списано');
    perform pg_temp.same_list((select s.warning -> 'no_recipe' from public.order_stock_ops s where s.order_id = pg_temp.o(41) and s.kind = 'sale'), '[]'::jsonb, 'сценарий 21, шаг 1 (sell): missing_recipe');
    perform pg_temp.ok((select stock from public.stock_products where name = 'flour') = 0.998999::numeric, 'сценарий 21: остаток flour');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 1, 'сценарий 21: длина журнала (1)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 21: сверка журнала') = '[]'::jsonb, 'сценарий 21: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 21: OK — D14: перевод единиц один раз после суммирования (0.3335 г × 3 → 0.0010';
end $t$;

-- ===== Сценарий 22: D14: проверка строки технологической карты (слишком малое количество, разные величины, неизвестная единица) =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('salt', public._unit_norm('кг'));
    perform public._stock_post(pg_temp.pid('salt'), 1::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('recipe_dummy', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: recipe
    perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('recipe_dummy'), format('[{"product_id":%s,"qty":0.0004,"unit":"г"}]', pg_temp.pid('salt')))), 'RECIPE_QTY_TOO_SMALL', 'сценарий 22, шаг 1 (recipe)');
    -- шаг 2: recipe
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('recipe_dummy'), format('[{"product_id":%s,"qty":0.0005,"unit":"г"}]', pg_temp.pid('salt')))), 'сценарий 22, шаг 2 (recipe)');
    perform pg_temp.same_map((select coalesce(jsonb_object_agg(x ->> 'product', (x ->> 'qty_storage')::numeric), '{}'::jsonb) from jsonb_array_elements(pg_temp.good(pg_temp.adm(format('select public.admin_get_recipe(%s)::text', pg_temp.did('recipe_dummy'))), 'сценарий 22, шаг 2 (recipe)') -> 'lines') x), '{"salt": "0.000001"}'::jsonb, 'сценарий 22, шаг 2 (recipe): расход на порцию');
    -- шаг 3: recipe
    perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('recipe_dummy'), format('[{"product_id":%s,"qty":1,"unit":"шт"}]', pg_temp.pid('salt')))), 'UNIT_MISMATCH', 'сценарий 22, шаг 3 (recipe)');
    -- шаг 4: recipe
    perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('recipe_dummy'), format('[{"product_id":%s,"qty":1,"unit":"фунт"}]', pg_temp.pid('salt')))), 'UNKNOWN_UNIT', 'сценарий 22, шаг 4 (recipe)');
    -- шаг 5: recipe
    perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('recipe_dummy'), format('[{"product_id":%s,"qty":0,"unit":"г"}]', pg_temp.pid('salt')))), 'INVALID_LINE', 'сценарий 22, шаг 5 (recipe)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'salt') = 1.000000::numeric, 'сценарий 22: остаток salt');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 0, 'сценарий 22: длина журнала (0)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 22: сверка журнала') = '[]'::jsonb, 'сценарий 22: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 22: OK — D14: проверка строки технологической карты (слишком малое количество, ';
end $t$;

-- ===== Сценарий 23: Q8: кассир видит только названия ВСЕХ недостающих продуктов, администратор — ещё и количества =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 0.1::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 5::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    j := pg_temp.good(pg_temp.cas(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":1}]', pg_temp.did('burger')))), 'сценарий 23, шаг 1 (sell)');
    perform pg_temp.ok((j ->> 'blocked')::boolean, 'сценарий 23, шаг 1 (sell): ожидалась блокировка');
    perform pg_temp.same_names((select coalesce(array_agg(x ->> 'name' order by x ->> 'name'), '{}') from jsonb_array_elements(j -> 'short') x), '["cheese", "meat"]'::jsonb, 'сценарий 23, шаг 1 (sell): недостающие');
    perform pg_temp.same_fields(j -> 'short', '["name", "product_id"]'::jsonb, 'сценарий 23, шаг 1 (sell): поля');
    -- шаг 2: sell
    j := pg_temp.good(pg_temp.adm(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":1}]', pg_temp.did('burger')))), 'сценарий 23, шаг 2 (sell)');
    perform pg_temp.ok((j ->> 'blocked')::boolean, 'сценарий 23, шаг 2 (sell): ожидалась блокировка');
    perform pg_temp.same_names((select coalesce(array_agg(x ->> 'name' order by x ->> 'name'), '{}') from jsonb_array_elements(j -> 'short') x), '["cheese", "meat"]'::jsonb, 'сценарий 23, шаг 2 (sell): недостающие');
    perform pg_temp.same_fields(j -> 'short', '["have", "name", "need", "product_id"]'::jsonb, 'сценарий 23, шаг 2 (sell): поля');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 23: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 0.100000::numeric, 'сценарий 23: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 5.000000::numeric, 'сценарий 23: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 23: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 0, 'сценарий 23: длина журнала (0)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 23: сверка журнала') = '[]'::jsonb, 'сценарий 23: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 23: OK — Q8: кассир видит только названия ВСЕХ недостающих продуктов, администр';
end $t$;

-- ===== Сценарий 24: Q8: складской статус блюда — кассиру без количеств, администратору с количествами =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 0.1::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 5::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: status
    j := pg_temp.good(pg_temp.cas(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":1}]', pg_temp.did('burger')))), 'сценарий 24, шаг 1 (status)');
    perform pg_temp.ok((j ->> 'blocked')::boolean, 'сценарий 24, шаг 1 (status): blocked');
    perform pg_temp.same_names((select coalesce(array_agg(x ->> 'name' order by x ->> 'name'), '{}') from jsonb_array_elements(j -> 'short') x), '["cheese", "meat"]'::jsonb, 'сценарий 24, шаг 1 (status): недостающие');
    perform pg_temp.same_fields(j -> 'short', '["name", "product_id"]'::jsonb, 'сценарий 24, шаг 1 (status): поля');
    -- шаг 2: status
    j := pg_temp.good(pg_temp.adm(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":1}]', pg_temp.did('burger')))), 'сценарий 24, шаг 2 (status)');
    perform pg_temp.ok((j ->> 'blocked')::boolean, 'сценарий 24, шаг 2 (status): blocked');
    perform pg_temp.same_names((select coalesce(array_agg(x ->> 'name' order by x ->> 'name'), '{}') from jsonb_array_elements(j -> 'short') x), '["cheese", "meat"]'::jsonb, 'сценарий 24, шаг 2 (status): недостающие');
    perform pg_temp.same_fields(j -> 'short', '["have", "name", "need", "product_id"]'::jsonb, 'сценарий 24, шаг 2 (status): поля');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 24: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 0.100000::numeric, 'сценарий 24: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 5.000000::numeric, 'сценарий 24: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 24: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 0, 'сценарий 24: длина журнала (0)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 24: сверка журнала') = '[]'::jsonb, 'сценарий 24: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 24: OK — Q8: складской статус блюда — кассиру без количеств, администратору с к';
end $t$;

-- ===== Сценарий 25: D16: manual_required — аннулирован, приготовление началось, есть невозвращённое списание; после ручного возврата снимается =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc25-o50'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 25, шаг 1 (sell)');
    insert into ctx values ('o:50', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 25, шаг 1 (sell): duplicate');
    -- шаг 2: cook
    v_first := (select cooking_started_at is null from public.orders where id = pg_temp.o(50));
    for rec in select station from public.order_stations where order_id = pg_temp.o(50) and status = 'accepted' order by station loop perform pg_temp.good(pg_temp.adm(format('select public.set_station_status(%s, %L, ''preparing'')::text', pg_temp.o(50), rec.station)), 'сценарий 25, шаг 2 (cook)'); end loop;
    perform pg_temp.ok((select cooking_started_at is not null from public.orders where id = pg_temp.o(50)), 'сценарий 25, шаг 2 (cook): отметка поставлена');
    perform pg_temp.ok(v_first = true, 'сценарий 25, шаг 2 (cook): first');
    -- шаг 3: cancel
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(50));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(50))), 'сценарий 25, шаг 3 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(50));
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(50), 'cancel', 1), '{}'::jsonb, 'сценарий 25, шаг 3 (cancel): возвращено');
    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(50))), 'сценарий 25, шаг 3 (cancel)') ->> 'manual_required')::boolean = true, 'сценарий 25, шаг 3 (cancel): manual_required');
    -- шаг 4: order_info
    j := pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(50))), 'сценарий 25, шаг 4 (order_info)');
    perform pg_temp.ok((j ->> 'deducted')::boolean = true, 'сценарий 25, шаг 4 (order_info): deducted');
    perform pg_temp.ok((j ->> 'auto_cancelled')::boolean = false, 'сценарий 25, шаг 4 (order_info): auto_cancelled');
    perform pg_temp.ok((j ->> 'voided')::boolean = true, 'сценарий 25, шаг 4 (order_info): voided');
    perform pg_temp.ok((j ->> 'manual_required')::boolean = true, 'сценарий 25, шаг 4 (order_info): manual_required');
    perform pg_temp.warn_eq(j -> 'warning', 'null'::jsonb, 'сценарий 25, шаг 4 (order_info): warning');
    -- шаг 5: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(50), pg_temp.u('sc25-ret-r1'), format('[{"product_id":%s,"qty":2},{"product_id":%s,"qty":0.3},{"product_id":%s,"qty":40},{"product_id":%s,"qty":60}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')), 'не вскрыто'));
    j := pg_temp.good(r, 'сценарий 25, шаг 5 (return)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 25, шаг 5 (return): duplicate');
    perform pg_temp.same_map(pg_temp.mv_op('return', pg_temp.u('sc25-ret-r1')), '{"bun": "2", "meat": "0.3", "cheese": "40", "sauce": "60"}'::jsonb, 'сценарий 25, шаг 5 (return): возвращено');
    -- шаг 6: order_info
    j := pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(50))), 'сценарий 25, шаг 6 (order_info)');
    perform pg_temp.ok((j ->> 'deducted')::boolean = true, 'сценарий 25, шаг 6 (order_info): deducted');
    perform pg_temp.ok((j ->> 'auto_cancelled')::boolean = false, 'сценарий 25, шаг 6 (order_info): auto_cancelled');
    perform pg_temp.ok((j ->> 'voided')::boolean = true, 'сценарий 25, шаг 6 (order_info): voided');
    perform pg_temp.ok((j ->> 'manual_required')::boolean = false, 'сценарий 25, шаг 6 (order_info): manual_required');
    perform pg_temp.warn_eq(j -> 'warning', 'null'::jsonb, 'сценарий 25, шаг 6 (order_info): warning');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 25: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.000000::numeric, 'сценарий 25: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 25: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 25: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 8, 'сценарий 25: длина журнала (8)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 25: сверка журнала') = '[]'::jsonb, 'сценарий 25: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 25: OK — D16: manual_required — аннулирован, приготовление началось, есть невоз';
end $t$;

-- ===== Сценарий 26: D16: автовозврат до начала — manual_required = false и auto_cancelled = true =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc26-o53'), format('[{"menu_item_id":%s,"quantity":1,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 26, шаг 1 (sell)');
    insert into ctx values ('o:53', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 26, шаг 1 (sell): duplicate');
    -- шаг 2: cancel
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(53));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(53))), 'сценарий 26, шаг 2 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(53));
    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(53))), 'сценарий 26, шаг 2 (cancel)') ->> 'manual_required')::boolean = false, 'сценарий 26, шаг 2 (cancel): manual_required');
    -- шаг 3: order_info
    j := pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(53))), 'сценарий 26, шаг 3 (order_info)');
    perform pg_temp.ok((j ->> 'deducted')::boolean = true, 'сценарий 26, шаг 3 (order_info): deducted');
    perform pg_temp.ok((j ->> 'auto_cancelled')::boolean = true, 'сценарий 26, шаг 3 (order_info): auto_cancelled');
    perform pg_temp.ok((j ->> 'voided')::boolean = true, 'сценарий 26, шаг 3 (order_info): voided');
    perform pg_temp.ok((j ->> 'manual_required')::boolean = false, 'сценарий 26, шаг 3 (order_info): manual_required');
    perform pg_temp.warn_eq(j -> 'warning', 'null'::jsonb, 'сценарий 26, шаг 3 (order_info): warning');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 26: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.000000::numeric, 'сценарий 26: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 26: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 26: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 8, 'сценарий 26: длина журнала (8)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 26: сверка журнала') = '[]'::jsonb, 'сценарий 26: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 26: OK — D16: автовозврат до начала — manual_required = false и auto_cancelled ';
end $t$;

-- ===== Сценарий 27: Отметка начала приготовления необратима: принудительная выдача ставит её, повторная отметка ничего не меняет, отмена с cooking=false всё равно без автовозврата =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc27-o51'), format('[{"menu_item_id":%s,"quantity":1,"expected_price":1000}]', pg_temp.did('tea'))));
    j := pg_temp.good(r, 'сценарий 27, шаг 1 (sell)');
    insert into ctx values ('o:51', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 27, шаг 1 (sell): duplicate');
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(51), 'sale', -1), '{}'::jsonb, 'сценарий 27, шаг 1 (sell): списано');
    perform pg_temp.same_list((select s.warning -> 'no_recipe' from public.order_stock_ops s where s.order_id = pg_temp.o(51) and s.kind = 'sale'), '["tea"]'::jsonb, 'сценарий 27, шаг 1 (sell): missing_recipe');
    -- шаг 2: cook
    v_first := (select cooking_started_at is null from public.orders where id = pg_temp.o(51));
    r := pg_temp.adm(format('select public.admin_force_order_ready(%s)::text', pg_temp.o(51)));
    if not v_first then perform pg_temp.ok(r like 'OK|%' or r like 'ERR|%', 'повтор') ; else perform pg_temp.good(r, 'сценарий 27, шаг 2 (cook)'); end if;
    perform pg_temp.ok((select cooking_started_at is not null from public.orders where id = pg_temp.o(51)), 'сценарий 27, шаг 2 (cook): отметка поставлена');
    perform pg_temp.ok(v_first = true, 'сценарий 27, шаг 2 (cook): first');
    -- шаг 3: cancel
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(51));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(51))), 'сценарий 27, шаг 3 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(51));
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(51), 'cancel', 1), '{}'::jsonb, 'сценарий 27, шаг 3 (cancel): возвращено');
    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(51))), 'сценарий 27, шаг 3 (cancel)') ->> 'manual_required')::boolean = false, 'сценарий 27, шаг 3 (cancel): manual_required');
    -- шаг 4: order_info
    j := pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(51))), 'сценарий 27, шаг 4 (order_info)');
    perform pg_temp.ok((j ->> 'deducted')::boolean = true, 'сценарий 27, шаг 4 (order_info): deducted');
    perform pg_temp.ok((j ->> 'auto_cancelled')::boolean = false, 'сценарий 27, шаг 4 (order_info): auto_cancelled');
    perform pg_temp.ok((j ->> 'voided')::boolean = true, 'сценарий 27, шаг 4 (order_info): voided');
    perform pg_temp.ok((j ->> 'manual_required')::boolean = false, 'сценарий 27, шаг 4 (order_info): manual_required');
    perform pg_temp.warn_eq(j -> 'warning', '{"no_recipe": ["tea"]}'::jsonb, 'сценарий 27, шаг 4 (order_info): warning');
    -- шаг 5: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc27-o52'), format('[{"menu_item_id":%s,"quantity":1,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 27, шаг 5 (sell)');
    insert into ctx values ('o:52', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 27, шаг 5 (sell): duplicate');
    -- шаг 6: cook
    v_first := (select cooking_started_at is null from public.orders where id = pg_temp.o(52));
    for rec in select station from public.order_stations where order_id = pg_temp.o(52) and status = 'accepted' order by station loop perform pg_temp.good(pg_temp.adm(format('select public.set_station_status(%s, %L, ''preparing'')::text', pg_temp.o(52), rec.station)), 'сценарий 27, шаг 6 (cook)'); end loop;
    perform pg_temp.ok((select cooking_started_at is not null from public.orders where id = pg_temp.o(52)), 'сценарий 27, шаг 6 (cook): отметка поставлена');
    perform pg_temp.ok(v_first = true, 'сценарий 27, шаг 6 (cook): first');
    -- шаг 7: cook
    v_first := (select cooking_started_at is null from public.orders where id = pg_temp.o(52));
    for rec in select station from public.order_stations where order_id = pg_temp.o(52) and status = 'accepted' order by station loop perform pg_temp.good(pg_temp.adm(format('select public.set_station_status(%s, %L, ''preparing'')::text', pg_temp.o(52), rec.station)), 'сценарий 27, шаг 7 (cook)'); end loop;
    perform pg_temp.ok((select cooking_started_at is not null from public.orders where id = pg_temp.o(52)), 'сценарий 27, шаг 7 (cook): отметка поставлена');
    perform pg_temp.ok(v_first = false, 'сценарий 27, шаг 7 (cook): first');
    -- шаг 8: cancel
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(52));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(52))), 'сценарий 27, шаг 8 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(52));
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(52), 'cancel', 1), '{}'::jsonb, 'сценарий 27, шаг 8 (cancel): возвращено');
    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(52))), 'сценарий 27, шаг 8 (cancel)') ->> 'manual_required')::boolean = true, 'сценарий 27, шаг 8 (cancel): manual_required');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 99.000000::numeric, 'сценарий 27: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.850000::numeric, 'сценарий 27: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1980.000000::numeric, 'сценарий 27: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4970.000000::numeric, 'сценарий 27: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 27: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 27: сверка журнала') = '[]'::jsonb, 'сценарий 27: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 27: OK — Отметка начала приготовления необратима: принудительная выдача ставит ';
end $t$;

-- ===== Сценарий 28: D17: продажа между вводом факта и подтверждением сохраняется (итог = факт + движения после ввода) =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: count_open
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, '')::text$q$, pg_temp.u('sc28-cnt-30'))), 'сценарий 28, шаг 1 (count_open): создание');
    v_cid := (j ->> 'count_id')::bigint; insert into ctx values ('c:30', v_cid::text) on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 28, шаг 1 (count_open): duplicate');
    -- шаг 2: count_set
    v_cid := (select v::bigint from ctx where k = 'c:30');
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('bun'), '98', 'бой при хранении')), 'сценарий 28, шаг 2 (count_set)');
    -- шаг 3: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc28-o54'), format('[{"menu_item_id":%s,"quantity":5,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 28, шаг 3 (sell)');
    insert into ctx values ('o:54', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 28, шаг 3 (sell): duplicate');
    -- шаг 4: count_confirm
    v_cid := (select v::bigint from ctx where k = 'c:30');
    r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_cid));
    j := pg_temp.good(r, 'сценарий 28, шаг 4 (count_confirm)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 28, шаг 4 (count_confirm): duplicate');
    perform pg_temp.same_map(pg_temp.diffs_named(j -> 'diffs'), '{"bun": "-2"}'::jsonb, 'сценарий 28, шаг 4 (count_confirm): расхождения');
    perform pg_temp.ok((j ->> 'adjusted')::int = 1, 'сценарий 28, шаг 4 (count_confirm): число корректировок');
    -- шаг 5: count_confirm
    v_cid := (select v::bigint from ctx where k = 'c:30');
    r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_cid));
    j := pg_temp.good(r, 'сценарий 28, шаг 5 (count_confirm)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 28, шаг 5 (count_confirm): duplicate');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 93.000000::numeric, 'сценарий 28: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.250000::numeric, 'сценарий 28: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1900.000000::numeric, 'сценарий 28: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4850.000000::numeric, 'сценарий 28: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 5, 'сценарий 28: длина журнала (5)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 28: сверка журнала') = '[]'::jsonb, 'сценарий 28: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 28: OK — D17: продажа между вводом факта и подтверждением сохраняется (итог = ф';
end $t$;

-- ===== Сценарий 29: D17: повторный ввод строки обновляет остаток на момент ввода =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: count_open
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, '')::text$q$, pg_temp.u('sc29-cnt-31'))), 'сценарий 29, шаг 1 (count_open): создание');
    v_cid := (j ->> 'count_id')::bigint; insert into ctx values ('c:31', v_cid::text) on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 29, шаг 1 (count_open): duplicate');
    -- шаг 2: count_set
    v_cid := (select v::bigint from ctx where k = 'c:31');
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('bun'), '98', 'первый подсчёт')), 'сценарий 29, шаг 2 (count_set)');
    -- шаг 3: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc29-o55'), format('[{"menu_item_id":%s,"quantity":5,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 29, шаг 3 (sell)');
    insert into ctx values ('o:55', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 29, шаг 3 (sell): duplicate');
    -- шаг 4: count_set
    v_cid := (select v::bigint from ctx where k = 'c:31');
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('bun'), '90', 'пересчёт после продажи')), 'сценарий 29, шаг 4 (count_set)');
    -- шаг 5: count_confirm
    v_cid := (select v::bigint from ctx where k = 'c:31');
    r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_cid));
    j := pg_temp.good(r, 'сценарий 29, шаг 5 (count_confirm)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 29, шаг 5 (count_confirm): duplicate');
    perform pg_temp.same_map(pg_temp.diffs_named(j -> 'diffs'), '{"bun": "-5"}'::jsonb, 'сценарий 29, шаг 5 (count_confirm): расхождения');
    perform pg_temp.ok((j ->> 'adjusted')::int = 1, 'сценарий 29, шаг 5 (count_confirm): число корректировок');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 90.000000::numeric, 'сценарий 29: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.250000::numeric, 'сценарий 29: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1900.000000::numeric, 'сценарий 29: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4850.000000::numeric, 'сценарий 29: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 5, 'сценарий 29: длина журнала (5)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 29: сверка журнала') = '[]'::jsonb, 'сценарий 29: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 29: OK — D17: повторный ввод строки обновляет остаток на момент ввода';
end $t$;

-- ===== Сценарий 30: D17: если после ввода продажи уводят итог ниже нуля — COUNT_CONFLICT, ничего не проведено, документ остаётся черновиком =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: count_open
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, '')::text$q$, pg_temp.u('sc30-cnt-32'))), 'сценарий 30, шаг 1 (count_open): создание');
    v_cid := (j ->> 'count_id')::bigint; insert into ctx values ('c:32', v_cid::text) on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 30, шаг 1 (count_open): duplicate');
    -- шаг 2: count_set
    v_cid := (select v::bigint from ctx where k = 'c:32');
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('bun'), '0', 'ревизия')), 'сценарий 30, шаг 2 (count_set)');
    -- шаг 3: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc30-o56'), format('[{"menu_item_id":%s,"quantity":5,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 30, шаг 3 (sell)');
    insert into ctx values ('o:56', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 30, шаг 3 (sell): duplicate');
    -- шаг 4: count_confirm
    v_cid := (select v::bigint from ctx where k = 'c:32');
    r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_cid));
    perform pg_temp.bad(r, 'COUNT_CONFLICT', 'сценарий 30, шаг 4 (count_confirm)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 5.000000::numeric, 'сценарий 30: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.250000::numeric, 'сценарий 30: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1900.000000::numeric, 'сценарий 30: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4850.000000::numeric, 'сценарий 30: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 30: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 30: сверка журнала') = '[]'::jsonb, 'сценарий 30: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 30: OK — D17: если после ввода продажи уводят итог ниже нуля — COUNT_CONFLICT, ';
end $t$;

-- ===== Сценарий 31: D17: расхождения при вводе нет, но движения были — корректировка не создаётся =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: count_open
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, '')::text$q$, pg_temp.u('sc31-cnt-33'))), 'сценарий 31, шаг 1 (count_open): создание');
    v_cid := (j ->> 'count_id')::bigint; insert into ctx values ('c:33', v_cid::text) on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 31, шаг 1 (count_open): duplicate');
    -- шаг 2: count_set
    v_cid := (select v::bigint from ctx where k = 'c:33');
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('bun'), '100', null)), 'сценарий 31, шаг 2 (count_set)');
    -- шаг 3: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc31-o57'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 31, шаг 3 (sell)');
    insert into ctx values ('o:57', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 31, шаг 3 (sell): duplicate');
    -- шаг 4: count_confirm
    v_cid := (select v::bigint from ctx where k = 'c:33');
    r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_cid));
    j := pg_temp.good(r, 'сценарий 31, шаг 4 (count_confirm)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 31, шаг 4 (count_confirm): duplicate');
    perform pg_temp.same_map(pg_temp.diffs_named(j -> 'diffs'), '{"bun": "0"}'::jsonb, 'сценарий 31, шаг 4 (count_confirm): расхождения');
    perform pg_temp.ok((j ->> 'adjusted')::int = 0, 'сценарий 31, шаг 4 (count_confirm): число корректировок');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 98.000000::numeric, 'сценарий 31: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.700000::numeric, 'сценарий 31: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1960.000000::numeric, 'сценарий 31: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4940.000000::numeric, 'сценарий 31: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 31: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 31: сверка журнала') = '[]'::jsonb, 'сценарий 31: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 31: OK — D17: расхождения при вводе нет, но движения были — корректировка не со';
end $t$;

-- ===== Сценарий 32: D17: всё или ничего — пока у одной строки нет причины, не проводится ни одна; после добавления причины документ подтверждается =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: count_open
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, '')::text$q$, pg_temp.u('sc32-cnt-34'))), 'сценарий 32, шаг 1 (count_open): создание');
    v_cid := (j ->> 'count_id')::bigint; insert into ctx values ('c:34', v_cid::text) on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 32, шаг 1 (count_open): duplicate');
    -- шаг 2: count_set
    v_cid := (select v::bigint from ctx where k = 'c:34');
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('bun'), '98', 'бой')), 'сценарий 32, шаг 2 (count_set)');
    -- шаг 3: count_set
    v_cid := (select v::bigint from ctx where k = 'c:34');
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('meat'), '9', null)), 'сценарий 32, шаг 3 (count_set)');
    -- шаг 4: count_confirm
    v_cid := (select v::bigint from ctx where k = 'c:34');
    r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_cid));
    perform pg_temp.bad(r, 'REASON_REQUIRED', 'сценарий 32, шаг 4 (count_confirm)');
    -- шаг 5: count_set
    v_cid := (select v::bigint from ctx where k = 'c:34');
    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid('meat'), '9', 'усушка')), 'сценарий 32, шаг 5 (count_set)');
    -- шаг 6: count_confirm
    v_cid := (select v::bigint from ctx where k = 'c:34');
    r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_cid));
    j := pg_temp.good(r, 'сценарий 32, шаг 6 (count_confirm)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 32, шаг 6 (count_confirm): duplicate');
    perform pg_temp.same_map(pg_temp.diffs_named(j -> 'diffs'), '{"bun": "-2", "meat": "-1"}'::jsonb, 'сценарий 32, шаг 6 (count_confirm): расхождения');
    perform pg_temp.ok((j ->> 'adjusted')::int = 2, 'сценарий 32, шаг 6 (count_confirm): число корректировок');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 98.000000::numeric, 'сценарий 32: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.000000::numeric, 'сценарий 32: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 32: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 32: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 2, 'сценарий 32: длина журнала (2)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 32: сверка журнала') = '[]'::jsonb, 'сценарий 32: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 32: OK — D17: всё или ничего — пока у одной строки нет причины, не проводится н';
end $t$;

-- ===== Сценарий 33: 19–22: отмена поступления возвращает остаток, если товар не израсходован; повторная отмена ничего не меняет =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    insert into public.suppliers (name) values ('Поставщик вектора') returning id into v_sup;
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: receipt
    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('sc33-rc-10'), v_sup, format('[{"product_id":%s,"qty":5,"unit":"кг","unit_price":2500}]', pg_temp.pid('meat'))));
    j := pg_temp.good(r, 'сценарий 33, шаг 1 (receipt)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 33, шаг 1 (receipt): duplicate');
    insert into ctx values ('r:10', j ->> 'receipt_id') on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'total')::numeric = 12500.00::numeric, 'сценарий 33, шаг 1 (receipt): сумма документа');
    perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', j ->> 'receipt_id')), 'сценарий 33, шаг 1 (receipt): подтверждение');
    -- шаг 2: cancel_receipt
    r := pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, %L)::text$q$, (select v from ctx where k = 'r:10'), 'ошибочная накладная'));
    j := pg_temp.good(r, 'сценарий 33, шаг 2 (cancel_receipt)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false and j ->> 'status' = 'cancelled', 'сценарий 33, шаг 2 (cancel_receipt)');
    -- шаг 3: cancel_receipt
    r := pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, %L)::text$q$, (select v from ctx where k = 'r:10'), 'ошибочная накладная'));
    j := pg_temp.good(r, 'сценарий 33, шаг 3 (cancel_receipt)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true and j ->> 'status' = 'cancelled', 'сценарий 33, шаг 3 (cancel_receipt)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 100.000000::numeric, 'сценарий 33: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.000000::numeric, 'сценарий 33: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 33: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 33: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 2, 'сценарий 33: длина журнала (2)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 33: сверка журнала') = '[]'::jsonb, 'сценарий 33: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 33: OK — 19–22: отмена поступления возвращает остаток, если товар не израсходов';
end $t$;

-- ===== Сценарий 34: 19–22: отмена поступления отклоняется, если товар уже израсходован (RECEIPT_CANNOT_CANCEL) =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 0.1::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    insert into public.suppliers (name) values ('Поставщик вектора') returning id into v_sup;
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: receipt
    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('sc34-rc-10'), v_sup, format('[{"product_id":%s,"qty":5,"unit":"кг","unit_price":2500}]', pg_temp.pid('meat'))));
    j := pg_temp.good(r, 'сценарий 34, шаг 1 (receipt)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 34, шаг 1 (receipt): duplicate');
    insert into ctx values ('r:10', j ->> 'receipt_id') on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'total')::numeric = 12500.00::numeric, 'сценарий 34, шаг 1 (receipt): сумма документа');
    perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', j ->> 'receipt_id')), 'сценарий 34, шаг 1 (receipt): подтверждение');
    -- шаг 2: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc34-o70'), format('[{"menu_item_id":%s,"quantity":30,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 34, шаг 2 (sell)');
    insert into ctx values ('o:70', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 34, шаг 2 (sell): duplicate');
    -- шаг 3: cancel_receipt
    r := pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, %L)::text$q$, (select v from ctx where k = 'r:10'), 'ошибочная накладная'));
    perform pg_temp.bad(r, 'RECEIPT_CANNOT_CANCEL', 'сценарий 34, шаг 3 (cancel_receipt)');
    perform pg_temp.same_names(pg_temp.detail_names(r), '["meat"]'::jsonb, 'сценарий 34, шаг 3 (cancel_receipt): товары');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 70.000000::numeric, 'сценарий 34: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 0.600000::numeric, 'сценарий 34: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1400.000000::numeric, 'сценарий 34: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4100.000000::numeric, 'сценарий 34: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 5, 'сценарий 34: длина журнала (5)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 34: сверка журнала') = '[]'::jsonb, 'сценарий 34: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 34: OK — 19–22: отмена поступления отклоняется, если товар уже израсходован (RE';
end $t$;

-- ===== Сценарий 35: 19–22: некорректная карта (несовместимые единицы, слишком малое количество) ничего не списывает и попадает в предупреждение invalid_recipe =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('odd', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tiny', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.recipe_lines (menu_item_id, product_id, qty, unit) values (pg_temp.did('burger'), pg_temp.pid('bun'), 1::numeric, public._unit_norm('шт'));
    insert into public.recipe_lines (menu_item_id, product_id, qty, unit) values (pg_temp.did('burger'), pg_temp.pid('meat'), 150::numeric, public._unit_norm('г'));
    insert into public.recipe_lines (menu_item_id, product_id, qty, unit) values (pg_temp.did('burger'), pg_temp.pid('cheese'), 20::numeric, public._unit_norm('г'));
    insert into public.recipe_lines (menu_item_id, product_id, qty, unit) values (pg_temp.did('burger'), pg_temp.pid('sauce'), 30::numeric, public._unit_norm('мл'));
    insert into public.recipe_lines (menu_item_id, product_id, qty, unit) values (pg_temp.did('odd'), pg_temp.pid('meat'), 1::numeric, public._unit_norm('шт'));
    insert into public.recipe_lines (menu_item_id, product_id, qty, unit) values (pg_temp.did('tiny'), pg_temp.pid('meat'), 0.0004::numeric, public._unit_norm('г'));
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc35-o71'), format('[{"menu_item_id":%s,"quantity":1,"expected_price":1000},{"menu_item_id":%s,"quantity":1,"expected_price":1000},{"menu_item_id":%s,"quantity":1,"expected_price":1000}]', pg_temp.did('odd'), pg_temp.did('tiny'), pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 35, шаг 1 (sell)');
    insert into ctx values ('o:71', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 35, шаг 1 (sell): duplicate');
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(71), 'sale', -1), '{"bun": "1", "meat": "0.15", "cheese": "20", "sauce": "30"}'::jsonb, 'сценарий 35, шаг 1 (sell): списано');
    perform pg_temp.same_list((select s.warning -> 'no_recipe' from public.order_stock_ops s where s.order_id = pg_temp.o(71) and s.kind = 'sale'), '[]'::jsonb, 'сценарий 35, шаг 1 (sell): missing_recipe');
    perform pg_temp.same_list((select s.warning -> 'invalid_recipe' from public.order_stock_ops s where s.order_id = pg_temp.o(71) and s.kind = 'sale'), '["odd", "tiny"]'::jsonb, 'сценарий 35, шаг 1 (sell): invalid_recipe');
    -- шаг 2: order_info
    j := pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(71))), 'сценарий 35, шаг 2 (order_info)');
    perform pg_temp.ok((j ->> 'deducted')::boolean = true, 'сценарий 35, шаг 2 (order_info): deducted');
    perform pg_temp.ok((j ->> 'auto_cancelled')::boolean = false, 'сценарий 35, шаг 2 (order_info): auto_cancelled');
    perform pg_temp.ok((j ->> 'voided')::boolean = false, 'сценарий 35, шаг 2 (order_info): voided');
    perform pg_temp.ok((j ->> 'manual_required')::boolean = false, 'сценарий 35, шаг 2 (order_info): manual_required');
    perform pg_temp.warn_eq(j -> 'warning', '{"invalid_recipe": ["odd", "tiny"]}'::jsonb, 'сценарий 35, шаг 2 (order_info): warning');
    -- шаг 3: status
    j := pg_temp.good(pg_temp.cas(format($q$select public.stock_check_items(%L::jsonb)::text$q$, format('[{"menu_item_id":%s,"quantity":1}]', pg_temp.did('odd')))), 'сценарий 35, шаг 3 (status)');
    perform pg_temp.ok(not (j ->> 'blocked')::boolean, 'сценарий 35, шаг 3 (status): не блокируется');
    perform pg_temp.ok(j -> 'invalid_recipe' ? 'odd', 'сценарий 35, шаг 3 (status): блюдо в списке invalid_recipe');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 99.000000::numeric, 'сценарий 35: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.850000::numeric, 'сценарий 35: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1980.000000::numeric, 'сценарий 35: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4970.000000::numeric, 'сценарий 35: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 35: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 35: сверка журнала') = '[]'::jsonb, 'сценарий 35: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 35: OK — 19–22: некорректная карта (несовместимые единицы, слишком малое количе';
end $t$;

-- ===== Сценарий 36: 19–22: явная корректировка остатка (adjust): причина обязательна, не ниже нуля, повтор по ключу ничего не меняет =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: adjust
    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc36-adj-a1'), pg_temp.pid('bun'), '-2', 'бой при хранении'));
    j := pg_temp.good(r, 'сценарий 36, шаг 1 (adjust)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 36, шаг 1 (adjust): duplicate');
    -- шаг 2: adjust
    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc36-adj-a1'), pg_temp.pid('bun'), '-2', 'бой при хранении'));
    j := pg_temp.good(r, 'сценарий 36, шаг 2 (adjust)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 36, шаг 2 (adjust): duplicate');
    -- шаг 3: adjust
    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc36-adj-a2'), pg_temp.pid('bun'), '-999', 'ошибка ввода'));
    perform pg_temp.bad(r, 'INSUFFICIENT_STOCK', 'сценарий 36, шаг 3 (adjust)');
    -- шаг 4: adjust
    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc36-adj-a3'), pg_temp.pid('bun'), '0', 'нулевая поправка'));
    perform pg_temp.bad(r, 'INVALID_LINE', 'сценарий 36, шаг 4 (adjust)');
    -- шаг 5: adjust
    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc36-adj-a4'), pg_temp.pid('bun'), '1', ''));
    perform pg_temp.bad(r, 'REASON_REQUIRED', 'сценарий 36, шаг 5 (adjust)');
    -- шаг 6: adjust
    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc36-adj-a5'), pg_temp.pid('meat'), '0.5', 'излишек при пересчёте'));
    j := pg_temp.good(r, 'сценарий 36, шаг 6 (adjust)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 36, шаг 6 (adjust): duplicate');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 98.000000::numeric, 'сценарий 36: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.500000::numeric, 'сценарий 36: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 2000.000000::numeric, 'сценарий 36: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 5000.000000::numeric, 'сценарий 36: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 2, 'сценарий 36: длина журнала (2)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 36: сверка журнала') = '[]'::jsonb, 'сценарий 36: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 36: OK — 19–22: явная корректировка остатка (adjust): причина обязательна, не н';
end $t$;

-- ===== Сценарий 37: 19–22: смена статуса станции (preparing, ready) не меняет склад; после начала приготовления отмена не возвращает продукты автоматически =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc37-o72'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 37, шаг 1 (sell)');
    insert into ctx values ('o:72', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 37, шаг 1 (sell): duplicate');
    -- шаг 2: advance
    n0 := (select count(*) from public.stock_movements);
    for rec in select station from public.order_stations where order_id = pg_temp.o(72) and status = 'accepted' order by station loop perform pg_temp.good(pg_temp.adm(format('select public.set_station_status(%s, %L, %L)::text', pg_temp.o(72), rec.station, 'preparing')), 'сценарий 37, шаг 2 (advance)'); end loop;
    perform pg_temp.ok((select count(*) from public.stock_movements) = n0, 'сценарий 37, шаг 2 (advance): склад не изменился');
    -- шаг 3: advance
    n0 := (select count(*) from public.stock_movements);
    for rec in select station from public.order_stations where order_id = pg_temp.o(72) and status = 'preparing' order by station loop perform pg_temp.good(pg_temp.adm(format('select public.set_station_status(%s, %L, %L)::text', pg_temp.o(72), rec.station, 'ready')), 'сценарий 37, шаг 3 (advance)'); end loop;
    perform pg_temp.ok((select count(*) from public.stock_movements) = n0, 'сценарий 37, шаг 3 (advance): склад не изменился');
    -- шаг 4: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc37-o72'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 37, шаг 4 (sell)');
    insert into ctx values ('o:72', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 37, шаг 4 (sell): duplicate');
    -- шаг 5: cancel
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(72));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(72))), 'сценарий 37, шаг 5 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(72));
    perform pg_temp.same_map(pg_temp.mv(pg_temp.o(72), 'cancel', 1), '{}'::jsonb, 'сценарий 37, шаг 5 (cancel): возвращено');
    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(72))), 'сценарий 37, шаг 5 (cancel)') ->> 'manual_required')::boolean = true, 'сценарий 37, шаг 5 (cancel): manual_required');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 98.000000::numeric, 'сценарий 37: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 9.700000::numeric, 'сценарий 37: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1960.000000::numeric, 'сценарий 37: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4940.000000::numeric, 'сценарий 37: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 4, 'сценарий 37: длина журнала (4)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 37: сверка журнала') = '[]'::jsonb, 'сценарий 37: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 37: OK — 19–22: смена статуса станции (preparing, ready) не меняет склад; после';
end $t$;

-- ===== Сценарий 38: 19–22: ключ идемпотентности привязан к содержимому (D8): то же содержимое — повтор, другое — IDEMPOTENCY_KEY_REUSED =====
do $t$
declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;
begin
  begin
    insert into public.stock_products (name, unit) values ('bun', public._unit_norm('шт'));
    insert into public.stock_products (name, unit) values ('meat', public._unit_norm('кг'));
    insert into public.stock_products (name, unit) values ('cheese', public._unit_norm('г'));
    insert into public.stock_products (name, unit) values ('sauce', public._unit_norm('мл'));
    perform public._stock_post(pg_temp.pid('bun'), 100::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('meat'), 10::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('cheese'), 2000::numeric, 'count', null, null, null, 'начальный остаток', null);
    perform public._stock_post(pg_temp.pid('sauce'), 5000::numeric, 'count', null, null, null, 'начальный остаток', null);
    insert into public.menu_items (name, category, price, station) values ('burger', 'ВЕКТОР', 1000, 'kitchen');
    insert into public.menu_items (name, category, price, station) values ('tea', 'ВЕКТОР', 1000, 'kitchen');
    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('burger'), format('[{"product_id":%s,"qty":1,"unit":"шт"},{"product_id":%s,"qty":150,"unit":"г"},{"product_id":%s,"qty":20,"unit":"г"},{"product_id":%s,"qty":30,"unit":"мл"}]', pg_temp.pid('bun'), pg_temp.pid('meat'), pg_temp.pid('cheese'), pg_temp.pid('sauce')))), 'карта burger');
    insert into public.suppliers (name) values ('Поставщик вектора') returning id into v_sup;
    v_base := (select count(*) from public.stock_movements);
    -- шаг 1: sell
    r := pg_temp.cas(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u('sc38-o80'), format('[{"menu_item_id":%s,"quantity":2,"expected_price":1000}]', pg_temp.did('burger'))));
    j := pg_temp.good(r, 'сценарий 38, шаг 1 (sell)');
    insert into ctx values ('o:80', j ->> 'order_id') on conflict (k) do update set v = excluded.v;
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 38, шаг 1 (sell): duplicate');
    -- шаг 2: cancel
    update public.order_stations set status = 'preparing' where order_id = pg_temp.o(80) and status = 'accepted';
    n0 := (select count(*) from public.stock_movements where order_id = pg_temp.o(80));
    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, pg_temp.o(80))), 'сценарий 38, шаг 2 (cancel)');
    n1 := (select count(*) from public.stock_movements where order_id = pg_temp.o(80));
    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o(80))), 'сценарий 38, шаг 2 (cancel)') ->> 'manual_required')::boolean = true, 'сценарий 38, шаг 2 (cancel): manual_required');
    -- шаг 3: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(80), pg_temp.u('sc38-ret-k1'), format('[{"product_id":%s,"qty":1}]', pg_temp.pid('bun')), 'булочки не вскрыты'));
    j := pg_temp.good(r, 'сценарий 38, шаг 3 (return)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 38, шаг 3 (return): duplicate');
    perform pg_temp.same_map(pg_temp.mv_op('return', pg_temp.u('sc38-ret-k1')), '{"bun": "1.000000"}'::jsonb, 'сценарий 38, шаг 3 (return): возвращено');
    -- шаг 4: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(80), pg_temp.u('sc38-ret-k1'), format('[{"product_id":%s,"qty":1}]', pg_temp.pid('bun')), 'булочки не вскрыты'));
    j := pg_temp.good(r, 'сценарий 38, шаг 4 (return)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 38, шаг 4 (return): duplicate');
    -- шаг 5: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(80), pg_temp.u('sc38-ret-k1'), format('[{"product_id":%s,"qty":2}]', pg_temp.pid('bun')), 'булочки не вскрыты'));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 38, шаг 5 (return)');
    -- шаг 6: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(80), pg_temp.u('sc38-ret-k1'), format('[{"product_id":%s,"qty":1}]', pg_temp.pid('bun')), 'другая причина'));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 38, шаг 6 (return)');
    -- шаг 7: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(80), pg_temp.u('sc38-ret-k1'), format('[{"product_id":%s,"qty":10}]', pg_temp.pid('sauce')), 'булочки не вскрыты'));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 38, шаг 7 (return)');
    -- шаг 8: return
    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o(80), pg_temp.u('sc38-ret-k2'), format('[{"product_id":%s,"qty":0.0000004}]', pg_temp.pid('bun')), 'слишком точно'));
    perform pg_temp.bad(r, 'INVALID_LINE', 'сценарий 38, шаг 8 (return)');
    -- шаг 9: writeoff
    r := pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc38-loss-w1'), pg_temp.pid('meat'), '0.1', 'порча партии'));
    j := pg_temp.good(r, 'сценарий 38, шаг 9 (writeoff)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 38, шаг 9 (writeoff): duplicate');
    perform pg_temp.ok(j is null or j ->> 'written_off' is null or (j ->> 'written_off')::numeric = 0.1::numeric, 'сценарий 38, шаг 9 (writeoff): written_off');
    -- шаг 10: writeoff
    r := pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc38-loss-w1'), pg_temp.pid('meat'), '0.1', 'порча партии'));
    j := pg_temp.good(r, 'сценарий 38, шаг 10 (writeoff)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 38, шаг 10 (writeoff): duplicate');
    -- шаг 11: writeoff
    r := pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc38-loss-w1'), pg_temp.pid('meat'), '0.2', 'порча партии'));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 38, шаг 11 (writeoff)');
    -- шаг 12: writeoff
    r := pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc38-loss-w1'), pg_temp.pid('cheese'), '0.1', 'порча партии'));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 38, шаг 12 (writeoff)');
    -- шаг 13: writeoff
    r := pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc38-loss-w1'), pg_temp.pid('meat'), '0.1', 'иная причина'));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 38, шаг 13 (writeoff)');
    -- шаг 14: adjust
    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc38-adj-a1'), pg_temp.pid('bun'), '5', 'найден остаток'));
    j := pg_temp.good(r, 'сценарий 38, шаг 14 (adjust)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 38, шаг 14 (adjust): duplicate');
    -- шаг 15: adjust
    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc38-adj-a1'), pg_temp.pid('bun'), '5', 'найден остаток'));
    j := pg_temp.good(r, 'сценарий 38, шаг 15 (adjust)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 38, шаг 15 (adjust): duplicate');
    -- шаг 16: adjust
    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc38-adj-a1'), pg_temp.pid('bun'), '6', 'найден остаток'));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 38, шаг 16 (adjust)');
    -- шаг 17: adjust
    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, pg_temp.u('sc38-adj-a1'), pg_temp.pid('meat'), '5', 'найден остаток'));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 38, шаг 17 (adjust)');
    -- шаг 18: receipt
    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('sc38-rc-10'), v_sup, format('[{"product_id":%s,"qty":1,"unit":"кг","unit_price":100}]', pg_temp.pid('meat'))));
    j := pg_temp.good(r, 'сценарий 38, шаг 18 (receipt)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = false, 'сценарий 38, шаг 18 (receipt): duplicate');
    insert into ctx values ('r:10', j ->> 'receipt_id') on conflict (k) do nothing;
    perform pg_temp.ok((j ->> 'total')::numeric = 100.00::numeric, 'сценарий 38, шаг 18 (receipt): сумма документа');
    perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', j ->> 'receipt_id')), 'сценарий 38, шаг 18 (receipt): подтверждение');
    -- шаг 19: receipt
    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('sc38-rc-10'), v_sup, format('[{"product_id":%s,"qty":1,"unit":"кг","unit_price":100}]', pg_temp.pid('meat'))));
    j := pg_temp.good(r, 'сценарий 38, шаг 19 (receipt)');
    perform pg_temp.ok((j ->> 'duplicate')::boolean = true, 'сценарий 38, шаг 19 (receipt): duplicate');
    insert into ctx values ('r:10', j ->> 'receipt_id') on conflict (k) do nothing;
    -- шаг 20: receipt
    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u('sc38-rc-10'), v_sup, format('[{"product_id":%s,"qty":2,"unit":"кг","unit_price":100}]', pg_temp.pid('meat'))));
    perform pg_temp.bad(r, 'IDEMPOTENCY_KEY_REUSED', 'сценарий 38, шаг 20 (receipt)');
    perform pg_temp.ok((select stock from public.stock_products where name = 'bun') = 104.000000::numeric, 'сценарий 38: остаток bun');
    perform pg_temp.ok((select stock from public.stock_products where name = 'meat') = 10.600000::numeric, 'сценарий 38: остаток meat');
    perform pg_temp.ok((select stock from public.stock_products where name = 'cheese') = 1960.000000::numeric, 'сценарий 38: остаток cheese');
    perform pg_temp.ok((select stock from public.stock_products where name = 'sauce') = 4940.000000::numeric, 'сценарий 38: остаток sauce');
    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = 8, 'сценарий 38: длина журнала (8)');
    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), 'сценарий 38: сверка журнала') = '[]'::jsonb, 'сценарий 38: журнал расходится с остатками');
    raise exception using errcode = 'XR001', message = 'ROLLBACK';
  exception when sqlstate 'XR001' then null;
  end;
  raise notice 'СЦЕНАРИЙ 38: OK — 19–22: ключ идемпотентности привязан к содержимому (D8): то же содержи';
end $t$;

select 'ВСЕ ВЕКТОРЫ СКЛАДА ПРОЙДЕНЫ (' || 38 || ' сценариев, ' || 11 || ' проверок единиц)';
rollback;
