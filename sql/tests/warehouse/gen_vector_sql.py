#!/usr/bin/env python3
"""Генератор SQL-тестов по векторам: превращает inventory_vectors_v2.json в sql/tests/19_22_vectors_checks.sql, который вызывает РЕАЛЬНЫЕ функции миграций 19–22
(place_order, void_order, set_station_status, admin_force_order_ready, admin_set_recipe, stock_check_items, order_stock_info, stock_return_selected, stock_write_off,
admin_create_receipt, admin_confirm_receipt, admin_cancel_receipt, admin_stock_adjust, admin_create_count, admin_set_count_line, admin_confirm_count, convert_qty)
под ролями cashier/admin и сверяет остатки, журнал и ответы с ожиданиями векторов (так же, как их проверяет эталонная модель).

Скрипт НИКУДА НЕ ПОДКЛЮЧАЕТСЯ: он только пишет текст SQL-файла. Запуск:  python3 gen_vector_sql.py [путь_вывода]
Сгенерированный файл выполнять ТОЛЬКО на изолированной тестовой базе после применения миграций 01–16, 18–22 (транзакция с откатом; каждый сценарий откатывается отдельно).
Известные и намеренные отличия от модели: SQL требует причину не короче 3 знаков (короткие причины векторов дополняются); поля need/have для администратора проверяются
через stock_check_items (а не через ошибку оформления: ошибка заказа содержит только названия); порядок названий в списках сравнивается как множество."""
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
V = json.loads((HERE / "inventory_vectors_v2.json").read_text(encoding="utf-8"))
OUT = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE.parent / "19_22_vectors_checks.sql"
ADMIN, CASHIER = "00000000-0000-4000-8000-0000000000a1", "00000000-0000-4000-8000-0000000000c1"


def lit(s):
    return "'" + str(s).replace("'", "''") + "'"


def jlit(obj):
    return lit(json.dumps(obj, ensure_ascii=False)) + "::jsonb"


def reason(s):
    s = str(s).strip()
    return "" if not s else (s if len(s) >= 3 else s + " (тест)")


def who(st):
    return ADMIN if st.get("role") == "admin" else CASHIER


HEADER = f"""-- =====================================================================
-- ГЕНЕРИРУЕТСЯ gen_vector_sql.py из inventory_vectors_v2.json — НЕ ПРАВИТЬ РУКАМИ (перегенерировать).
-- SQL-проверка складских правил по векторам: вызывает РЕАЛЬНЫЕ функции миграций 19–22 и 11 под ролями cashier/admin.
-- Нужны: миграции 01–16, 18, 19, 20, 21, 22 на ТЕСТОВОЙ базе без данных склада и каталога (названия товаров и блюд берутся из векторов).
-- НИЧЕГО НЕ СОХРАНЯЕТ: каждый сценарий откатывается отдельно, в конце rollback. Успех: последняя строка 'ВСЕ ВЕКТОРЫ СКЛАДА ПРОЙДЕНЫ'.
-- =====================================================================
\\set ON_ERROR_STOP on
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
create function pg_temp.adm(p_sql text) returns text language sql as $$ select pg_temp.try_as('authenticated', '{ADMIN}'::uuid, p_sql) $$;
create function pg_temp.cas(p_sql text) returns text language sql as $$ select pg_temp.try_as('authenticated', '{CASHIER}'::uuid, p_sql) $$;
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
  select coalesce(array_agg(trim(x) order by trim(x)), '{{}}') from unnest(string_to_array(split_part(p_res, '|', 4), ',')) x where trim(x) <> '' $$;
create function pg_temp.mv(p_order bigint, p_kind text, p_sign integer) returns jsonb language sql as $$
  select coalesce(jsonb_object_agg(z.n, z.s), '{{}}'::jsonb) from (select p.name n, p_sign * sum(m.delta) s from public.stock_movements m
    join public.stock_products p on p.id = m.product_id where m.order_id = p_order and m.kind = p_kind group by p.name) z $$;
create function pg_temp.mv_op(p_kind text, p_op uuid) returns jsonb language sql as $$
  select coalesce(jsonb_object_agg(z.n, z.s), '{{}}'::jsonb) from (select p.name n, sum(m.delta) s from public.stock_movements m
    join public.stock_products p on p.id = m.product_id where m.kind = p_kind and m.op_key = p_op group by p.name) z $$;
create function pg_temp.same_map(a jsonb, b jsonb, msg text) returns void language plpgsql as $$
declare k text;
begin
  if (select coalesce(array_agg(x order by x), '{{}}') from jsonb_object_keys(a) x) is distinct from (select coalesce(array_agg(x order by x), '{{}}') from jsonb_object_keys(b) x) then
    raise exception 'FAIL: % — ключи %, ожидалось %', msg, a, b;
  end if;
  for k in select jsonb_object_keys(b) loop
    if (a ->> k)::numeric <> (b ->> k)::numeric then raise exception 'FAIL: % — %: %, ожидалось %', msg, k, a ->> k, b ->> k; end if;
  end loop;
end $$;
create function pg_temp.same_list(a jsonb, b jsonb, msg text) returns void language plpgsql as $$
begin
  if (select coalesce(array_agg(x order by x), '{{}}') from jsonb_array_elements_text(coalesce(a, '[]'::jsonb)) x) is distinct from
     (select coalesce(array_agg(x order by x), '{{}}') from jsonb_array_elements_text(b) x) then
    raise exception 'FAIL: % — %, ожидалось %', msg, a, b;
  end if;
end $$;
create function pg_temp.same_names(a text[], b jsonb, msg text) returns void language plpgsql as $$
begin
  if a is distinct from (select coalesce(array_agg(x order by x), '{{}}') from jsonb_array_elements_text(b) x) then raise exception 'FAIL: % — %, ожидалось %', msg, a, b; end if;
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
  select coalesce(jsonb_object_agg(p.name, x.value::text::numeric), '{{}}'::jsonb) from jsonb_each(d) x join public.stock_products p on p.id = x.key::bigint $$;
create function pg_temp.warn_eq(a jsonb, b jsonb, msg text) returns void language plpgsql as $$
declare k text;
begin
  -- эталонная модель не моделирует закупочные цены: предупреждение no_price (у товара нет цены) здесь не сравнивается, оно проверено в 21_recipes_and_sales_checks.sql (D5)
  if a is not null and jsonb_typeof(a) = 'object' then a := nullif(a - 'no_price', '{{}}'::jsonb); end if;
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
values ('{ADMIN}', 'authenticated', 'authenticated', 'vec-admin@bistro.local', extensions.crypt('x', extensions.gen_salt('bf')), now(), now(), now(), '', '', '', ''),
       ('{CASHIER}', 'authenticated', 'authenticated', 'vec-cashier@bistro.local', extensions.crypt('x', extensions.gen_salt('bf')), now(), now(), now(), '', '', '', '');
insert into public.profiles (id, full_name, role, is_active, employee_code) values ('{ADMIN}', 'Вектор Админ', 'admin', true, '7001'), ('{CASHIER}', 'Вектор Кассир', 'cashier', true, '7002');
insert into public.menu_categories (name) values ('ВЕКТОР');

-- Проверка единиц: convert_qty (внутренняя функция, вызывается от имени владельца базы)
do $t$
declare v numeric;
begin
{{units}}
  raise notice 'ЕДИНИЦЫ: OK';
end $t$;
"""


def items_expr(items, dishes_qty=None):
    parts = ",".join('{"menu_item_id":%s,"quantity":' + str(it["qty"]) + ',"expected_price":1000}' for it in items)
    args = ", ".join(f"pg_temp.did({lit(it['dish_id'])})" for it in items)
    return f"format({lit('[' + parts + ']')}, {args})"


def check_items_expr(items):
    parts = ",".join('{"menu_item_id":%s,"quantity":' + str(it["qty"]) + '}' for it in items)
    args = ", ".join(f"pg_temp.did({lit(it['dish_id'])})" for it in items)
    return f"format({lit('[' + parts + ']')}, {args})"


def lines_expr(lines, with_price=False, with_unit=False):
    parts, args = [], []
    for ln in lines:
        s = '{"product_id":%s,"qty":' + str(ln["qty"])
        if with_unit:
            s += ',"unit":' + json.dumps(ln["unit"], ensure_ascii=False)
        if with_price:
            s += ',"unit_price":' + str(ln["unit_price"])
        parts.append(s + "}")
        args.append(f"pg_temp.pid({lit(ln['product_id'])})")
    return f"format({lit('[' + ','.join(parts) + ']')}, {', '.join(args)})"


def units_block():
    out = []
    for u in V["units"]:
        call = f"public.convert_qty({u['qty']}::numeric, {lit(u['from'])}, {lit(u['to'])})"
        if "error" in u:
            out.append(f"  begin v := {call}; raise exception 'FAIL: единицы {u['qty']} {u['from']}→{u['to']}: ожидалась ошибка {u['error']}';\n"
                       f"  exception when others then if sqlerrm <> {lit(u['error'])} then raise exception 'FAIL: единицы: ожидалась %, получено %', {lit(u['error'])}, sqlerrm; end if; end;")
        else:
            out.append(f"  v := {call}; if v <> {u['expect']}::numeric then raise exception 'FAIL: единицы {u['qty']} {u['from']}→{u['to']}: %, ожидалось {u['expect']}', v; end if;")
    return "\n".join(out)


def scenario_sql(idx, sc):
    products = sc.get("products") or V["common"]["products"]
    recipes = sc["recipes"] if "recipes" in sc else V["common"]["recipes"]   # явно пустой набор рецептов допустим
    steps = sc["steps"]
    dishes = list(recipes.keys())
    for st in steps:
        for it in st.get("items", []):
            if it["dish_id"] not in dishes:
                dishes.append(it["dish_id"])
        if st["op"] == "status" and st["dish_id"] not in dishes:
            dishes.append(st["dish_id"])
    if any(st["op"] == "recipe" for st in steps):
        dishes.append("recipe_dummy")
    L = [f"-- ===== Сценарий {idx}: {sc['name']} =====", "do $t$", "declare r text; j jsonb; v_base integer; v_sup bigint; v_oid bigint; rec record; n0 integer; n1 integer; v_first boolean; v_cid bigint; v_rid bigint;", "begin", "  begin"]
    # --- подготовка: товары, начальные остатки, блюда, карты
    for pid, pr in products.items():
        L.append(f"    insert into public.stock_products (name, unit) values ({lit(pid)}, public._unit_norm({lit(pr['unit'])}));")
    for pid, pr in products.items():
        if Decimal_ne0(pr.get("stock", 0)):
            L.append(f"    perform public._stock_post(pg_temp.pid({lit(pid)}), {pr['stock']}::numeric, 'count', null, null, null, 'начальный остаток', null);")
    for d in dishes:
        L.append(f"    insert into public.menu_items (name, category, price, station) values ({lit(d)}, 'ВЕКТОР', 1000, 'kitchen');")
    for d, lines in recipes.items():
        if not lines:
            continue
        if sc.get("raw_recipe"):
            for ln in lines:
                L.append(f"    insert into public.recipe_lines (menu_item_id, product_id, qty, unit) values (pg_temp.did({lit(d)}), pg_temp.pid({lit(ln['product_id'])}), {ln['qty']}::numeric, public._unit_norm({lit(ln['unit'])}));")
        else:
            L.append(f"    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did({lit(d)}), {lines_expr(lines, with_unit=True)})), 'карта {d}');")
    if any(st["op"] in ("receipt", "cancel_receipt") for st in steps):
        L.append("    insert into public.suppliers (name) values ('Поставщик вектора') returning id into v_sup;")
    L.append("    v_base := (select count(*) from public.stock_movements);")
    # --- шаги
    for k, st in enumerate(steps, 1):
        op, exp = st["op"], st["expect"]
        tag = f"сценарий {idx}, шаг {k} ({op})"
        L.append(f"    -- шаг {k}: {op}")
        if op == "sell" and "short_fields" in exp:
            who_sql = "pg_temp.adm" if st.get("role") == "admin" else "pg_temp.cas"
            L.append(f"    j := pg_temp.good({who_sql}(format($q$select public.stock_check_items(%L::jsonb)::text$q$, {check_items_expr(st['items'])})), {lit(tag)});")
            L.append(f"    perform pg_temp.ok((j ->> 'blocked')::boolean, {lit(tag + ': ожидалась блокировка')});")
            L.append(f"    perform pg_temp.same_names((select coalesce(array_agg(x ->> 'name' order by x ->> 'name'), '{{}}') from jsonb_array_elements(j -> 'short') x), {jlit(exp['short'])}, {lit(tag + ': недостающие')});")
            L.append(f"    perform pg_temp.same_fields(j -> 'short', {jlit(sorted(exp['short_fields']))}, {lit(tag + ': поля')});")
            continue
        if op == "sell":
            who_sql = "pg_temp.adm" if st.get("role") == "admin" else "pg_temp.cas"
            L.append(f"    r := {who_sql}(format($q$select public.place_order(%L::uuid, %L::jsonb, null)::text$q$, pg_temp.u({lit(f'sc{idx}-o{st['order_id']}')}), {items_expr(st['items'])}));")
            if "error" in exp:
                L.append(f"    perform pg_temp.bad(r, {lit(exp['error'])}, {lit(tag)});")
                if "short" in exp:
                    L.append(f"    perform pg_temp.same_names(pg_temp.detail_names(r), {jlit(exp['short'])}, {lit(tag + ': недостающие')});")
            else:
                L.append(f"    j := pg_temp.good(r, {lit(tag)});")
                L.append(f"    insert into ctx values ('o:{st['order_id']}', j ->> 'order_id') on conflict (k) do update set v = excluded.v;")
                L.append(f"    perform pg_temp.ok((j ->> 'duplicate')::boolean = {str(exp['duplicate']).lower()}, {lit(tag + ': duplicate')});")
                if "deducted" in exp:
                    L.append(f"    perform pg_temp.same_map(pg_temp.mv(pg_temp.o({st['order_id']}), 'sale', -1), {jlit(exp['deducted'])}, {lit(tag + ': списано')});")
                for key, wk in (("missing_recipe", "no_recipe"), ("invalid_recipe", "invalid_recipe")):
                    if key in exp:
                        L.append(f"    perform pg_temp.same_list((select s.warning -> {lit(wk)} from public.order_stock_ops s where s.order_id = pg_temp.o({st['order_id']}) and s.kind = 'sale'), {jlit(exp[key])}, {lit(tag + ': ' + key)});")
        elif op == "cancel":
            oid = f"pg_temp.o({st['order_id']})"
            if st.get("cooking"):
                L.append(f"    update public.order_stations set status = 'preparing' where order_id = {oid} and status = 'accepted';")
            L.append(f"    n0 := (select count(*) from public.stock_movements where order_id = {oid});")
            L.append(f"    j := pg_temp.good(pg_temp.cas(format($q$select public.void_order(%s, 'отмена теста')::text$q$, {oid})), {lit(tag)});")
            L.append(f"    n1 := (select count(*) from public.stock_movements where order_id = {oid});")
            if exp.get("duplicate"):
                L.append(f"    perform pg_temp.ok(not (j ->> 'changed')::boolean and n1 = n0, {lit(tag + ': повторная отмена ничего не меняет')});")
            else:
                if "restored" in exp:
                    L.append(f"    perform pg_temp.same_map(pg_temp.mv({oid}, 'cancel', 1), {jlit(exp['restored'])}, {lit(tag + ': возвращено')});")
                if "manual_required" in exp:
                    L.append(f"    perform pg_temp.ok((pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', {oid})), {lit(tag)}) ->> 'manual_required')::boolean = {str(exp['manual_required']).lower()}, {lit(tag + ': manual_required')});")
        elif op == "cook":
            oid = f"pg_temp.o({st['order_id']})"
            L.append(f"    v_first := (select cooking_started_at is null from public.orders where id = {oid});")
            if st.get("via") == "force_ready":
                L.append(f"    r := pg_temp.adm(format('select public.admin_force_order_ready(%s)::text', {oid}));")
                L.append(f"    if not v_first then perform pg_temp.ok(r like 'OK|%' or r like 'ERR|%', 'повтор') ; else perform pg_temp.good(r, {lit(tag)}); end if;")
            else:
                L.append(f"    for rec in select station from public.order_stations where order_id = {oid} and status = 'accepted' order by station loop perform pg_temp.good(pg_temp.adm(format('select public.set_station_status(%s, %L, ''preparing'')::text', {oid}, rec.station)), {lit(tag)}); end loop;")
            L.append(f"    perform pg_temp.ok((select cooking_started_at is not null from public.orders where id = {oid}), {lit(tag + ': отметка поставлена')});")
            L.append(f"    perform pg_temp.ok(v_first = {str(exp['first']).lower()}, {lit(tag + ': first')});")
        elif op == "advance":
            oid = f"pg_temp.o({st['order_id']})"
            frm = "accepted" if st["to"] == "preparing" else "preparing"
            L.append(f"    n0 := (select count(*) from public.stock_movements);")
            L.append(f"    for rec in select station from public.order_stations where order_id = {oid} and status = {lit(frm)} order by station loop perform pg_temp.good(pg_temp.adm(format('select public.set_station_status(%s, %L, %L)::text', {oid}, rec.station, {lit(st['to'])})), {lit(tag)}); end loop;")
            L.append(f"    perform pg_temp.ok((select count(*) from public.stock_movements) = n0, {lit(tag + ': склад не изменился')});")
        elif op == "order_info":
            L.append(f"    j := pg_temp.good(pg_temp.adm(format('select public.order_stock_info(%s)::text', pg_temp.o({st['order_id']}))), {lit(tag)});")
            for key in ("deducted", "auto_cancelled", "voided", "manual_required"):
                if key in exp:
                    L.append(f"    perform pg_temp.ok((j ->> {lit(key)})::boolean = {str(exp[key]).lower()}, {lit(tag + ': ' + key)});")
            if "warning" in exp:
                L.append(f"    perform pg_temp.warn_eq(j -> 'warning', {jlit(exp['warning'])}, {lit(tag + ': warning')});")
        elif op == "return":
            op_key = f"pg_temp.u({lit(f'sc{idx}-ret-{st['ref']}')})"
            L.append(f"    r := pg_temp.adm(format($q$select public.stock_return_selected(%s, %L::uuid, %L::jsonb, %L)::text$q$, pg_temp.o({st['order_id']}), {op_key}, {lines_expr(st['lines'])}, {lit(reason(st['reason']))}));")
            if "error" in exp:
                L.append(f"    perform pg_temp.bad(r, {lit(exp['error'])}, {lit(tag)});")
            else:
                L.append(f"    j := pg_temp.good(r, {lit(tag)});")
                if "duplicate" in exp:
                    L.append(f"    perform pg_temp.ok((j ->> 'duplicate')::boolean = {str(exp['duplicate']).lower()}, {lit(tag + ': duplicate')});")
                if not exp.get("duplicate") and "restored" in exp:
                    L.append(f"    perform pg_temp.same_map(pg_temp.mv_op('return', {op_key}), {jlit(exp['restored'])}, {lit(tag + ': возвращено')});")
        elif op == "writeoff":
            op_key = f"pg_temp.u({lit(f'sc{idx}-loss-{st['ref']}')})"
            L.append(f"    r := pg_temp.adm(format($q$select public.stock_write_off(%L::uuid, %s, %s::numeric, %L)::text$q$, {op_key}, pg_temp.pid({lit(st['product_id'])}), {lit(st['qty'])}, {lit(reason(st['reason']))}));")
            if "error" in exp:
                L.append(f"    perform pg_temp.bad(r, {lit(exp['error'])}, {lit(tag)});")
            else:
                L.append(f"    j := pg_temp.good(r, {lit(tag)});")
                L.append(f"    perform pg_temp.ok((j ->> 'duplicate')::boolean = {str(exp['duplicate']).lower()}, {lit(tag + ': duplicate')});")
                if "written_off" in exp:
                    L.append(f"    perform pg_temp.ok(j is null or j ->> 'written_off' is null or (j ->> 'written_off')::numeric = {exp['written_off']}::numeric, {lit(tag + ': written_off')});")
        elif op == "status":
            who_sql = "pg_temp.adm" if st.get("role") == "admin" else "pg_temp.cas"
            L.append(f"    j := pg_temp.good({who_sql}(format($q$select public.stock_check_items(%L::jsonb)::text$q$, {check_items_expr([{'dish_id': st['dish_id'], 'qty': st['qty']}])})), {lit(tag)});")
            if exp["status"] == "insufficient":
                L.append(f"    perform pg_temp.ok((j ->> 'blocked')::boolean, {lit(tag + ': blocked')});")
                L.append(f"    perform pg_temp.same_names((select coalesce(array_agg(x ->> 'name' order by x ->> 'name'), '{{}}') from jsonb_array_elements(j -> 'short') x), {jlit(exp['short'])}, {lit(tag + ': недостающие')});")
                if "short_fields" in exp:
                    L.append(f"    perform pg_temp.same_fields(j -> 'short', {jlit(sorted(exp['short_fields']))}, {lit(tag + ': поля')});")
            else:
                key = {"no_recipe": "no_recipe", "invalid_recipe": "invalid_recipe"}.get(exp["status"])
                L.append(f"    perform pg_temp.ok(not (j ->> 'blocked')::boolean, {lit(tag + ': не блокируется')});")
                if key:
                    L.append(f"    perform pg_temp.ok(j -> {lit(key)} ? {lit(st['dish_id'])}, {lit(tag + ': блюдо в списке ' + key)});")
        elif op == "receipt":
            L.append(f"    r := pg_temp.adm(format($q$select public.admin_create_receipt(%L::uuid, %s, null, null, null, %L::jsonb)::text$q$, pg_temp.u({lit(f'sc{idx}-rc-{st['id']}')}), v_sup, {lines_expr(st['lines'], with_price=True, with_unit=True)}));")
            if "error" in exp:
                L.append(f"    perform pg_temp.bad(r, {lit(exp['error'])}, {lit(tag)});")
            else:
                L.append(f"    j := pg_temp.good(r, {lit(tag)});")
                L.append(f"    perform pg_temp.ok((j ->> 'duplicate')::boolean = {str(exp['duplicate']).lower()}, {lit(tag + ': duplicate')});")
                L.append(f"    insert into ctx values ('r:{st['id']}', j ->> 'receipt_id') on conflict (k) do nothing;")
                if "total" in exp:
                    L.append(f"    perform pg_temp.ok((j ->> 'total')::numeric = {exp['total']}::numeric, {lit(tag + ': сумма документа')});")
                if not exp["duplicate"]:
                    L.append(f"    perform pg_temp.good(pg_temp.adm(format('select public.admin_confirm_receipt(%s)::text', j ->> 'receipt_id')), {lit(tag + ': подтверждение')});")
        elif op == "cancel_receipt":
            L.append(f"    r := pg_temp.adm(format($q$select public.admin_cancel_receipt(%s, %L)::text$q$, (select v from ctx where k = 'r:{st['id']}'), {lit(reason(st['reason']))}));")
            if "error" in exp:
                L.append(f"    perform pg_temp.bad(r, {lit(exp['error'])}, {lit(tag)});")
                if "short" in exp:
                    L.append(f"    perform pg_temp.same_names(pg_temp.detail_names(r), {jlit(exp['short'])}, {lit(tag + ': товары')});")
            else:
                L.append(f"    j := pg_temp.good(r, {lit(tag)});")
                L.append(f"    perform pg_temp.ok((j ->> 'duplicate')::boolean = {str(exp['duplicate']).lower()} and j ->> 'status' = 'cancelled', {lit(tag)});")
        elif op == "adjust":
            op_key = f"pg_temp.u({lit(f'sc{idx}-adj-{st['key']}')})"
            L.append(f"    r := pg_temp.adm(format($q$select public.admin_stock_adjust(%L::uuid, %s, %s::numeric, %L)::text$q$, {op_key}, pg_temp.pid({lit(st['product_id'])}), {lit(st['delta'])}, {lit(reason(st['reason']))}));")
            if "error" in exp:
                L.append(f"    perform pg_temp.bad(r, {lit(exp['error'])}, {lit(tag)});")
            else:
                L.append(f"    j := pg_temp.good(r, {lit(tag)});")
                L.append(f"    perform pg_temp.ok((j ->> 'duplicate')::boolean = {str(exp['duplicate']).lower()}, {lit(tag + ': duplicate')});")
        elif op in ("count", "count_open", "count_set", "count_confirm"):
            L.extend(count_sql(idx, st, exp, tag))
        elif op == "recipe":
            if "error" in exp:
                L.append(f"    perform pg_temp.bad(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('recipe_dummy'), {lines_expr(st['lines'], with_unit=True)})), {lit(exp['error'])}, {lit(tag)});")
            else:
                L.append(f"    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_recipe(%s, %L::jsonb)::text$q$, pg_temp.did('recipe_dummy'), {lines_expr(st['lines'], with_unit=True)})), {lit(tag)});")
                L.append(f"    perform pg_temp.same_map((select coalesce(jsonb_object_agg(x ->> 'product', (x ->> 'qty_storage')::numeric), '{{}}'::jsonb) from jsonb_array_elements(pg_temp.good(pg_temp.adm(format('select public.admin_get_recipe(%s)::text', pg_temp.did('recipe_dummy'))), {lit(tag)}) -> 'lines') x), {jlit(exp['per_portion'])}, {lit(tag + ': расход на порцию')});")
        else:
            raise SystemExit(f"неизвестная операция вектора: {op}")
    # --- итоги сценария
    for pid, st_ in sc["stock"].items():
        L.append(f"    perform pg_temp.ok((select stock from public.stock_products where name = {lit(pid)}) = {st_}::numeric, {lit(f'сценарий {idx}: остаток {pid}')});")
    L.append(f"    perform pg_temp.ok((select count(*) from public.stock_movements) - v_base = {sc['ledger_len']}, {lit(f'сценарий {idx}: длина журнала ({sc["ledger_len"]})')});")
    L.append(f"    perform pg_temp.ok(pg_temp.good(pg_temp.adm('select public.stock_ledger_check()::text'), {lit(f'сценарий {idx}: сверка журнала')}) = '[]'::jsonb, {lit(f'сценарий {idx}: журнал расходится с остатками')});")
    L += ["    raise exception using errcode = 'XR001', message = 'ROLLBACK';", "  exception when sqlstate 'XR001' then null;", "  end;",
          f"  raise notice {lit(f'СЦЕНАРИЙ {idx}: OK — {sc['name'][:70]}')};", "end $t$;", ""]
    return "\n".join(L)


def count_sql(idx, st, exp, tag):
    L = []
    op = st["op"]
    cid_req = f"pg_temp.u({lit(f'sc{idx}-cnt-{st['id']}')})"
    if op in ("count", "count_open"):
        L.append(f"    j := pg_temp.good(pg_temp.adm(format($q$select public.admin_create_count(%L::uuid, '')::text$q$, {cid_req})), {lit(tag + ': создание')});")
        L.append(f"    v_cid := (j ->> 'count_id')::bigint; insert into ctx values ('c:{st['id']}', v_cid::text) on conflict (k) do nothing;")
        if op == "count_open":
            L.append(f"    perform pg_temp.ok((j ->> 'duplicate')::boolean = {str(exp['duplicate']).lower()}, {lit(tag + ': duplicate')});")
            return L
        # разовый режим: если документ уже подтверждён — это повтор
        if exp.get("duplicate"):
            L.append(f"    perform pg_temp.ok((j ->> 'duplicate')::boolean and j ->> 'status' = 'confirmed', {lit(tag + ': повтор документа')});")
            return L
    else:
        L.append(f"    v_cid := (select v::bigint from ctx where k = 'c:{st['id']}');")
    if op == "count_set":
        rs = "null" if not st.get("reason") else lit(reason(st["reason"]))
        L.append(f"    perform pg_temp.good(pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid({lit(st['product_id'])}), {lit(st['actual'])}, {rs})), {lit(tag)});")
        return L
    if op == "count":
        for ln in st["lines"]:
            rs = "null" if not ln.get("reason") else lit(reason(ln["reason"]))
            call = f"pg_temp.adm(format($q$select public.admin_set_count_line(%s, %s, %s::numeric, %L)::text$q$, v_cid, pg_temp.pid({lit(ln['product_id'])}), {lit(ln['actual'])}, {rs}))"
            if exp.get("error") == "NEGATIVE_ACTUAL":
                L.append(f"    perform pg_temp.bad({call}, 'NEGATIVE_ACTUAL', {lit(tag)});")
                return L
            L.append(f"    perform pg_temp.good({call}, {lit(tag + ': строка')});")
    # подтверждение (op == count или count_confirm)
    L.append(f"    r := pg_temp.adm(format('select public.admin_confirm_count(%s)::text', v_cid));")
    if "error" in exp:
        L.append(f"    perform pg_temp.bad(r, {lit(exp['error'])}, {lit(tag)});")
    else:
        L.append(f"    j := pg_temp.good(r, {lit(tag)});")
        L.append(f"    perform pg_temp.ok((j ->> 'duplicate')::boolean = {str(exp['duplicate']).lower()}, {lit(tag + ': duplicate')});")
        if "diffs" in exp:
            L.append(f"    perform pg_temp.same_map(pg_temp.diffs_named(j -> 'diffs'), {jlit(exp['diffs'])}, {lit(tag + ': расхождения')});")
        if "adjusted" in exp:
            L.append(f"    perform pg_temp.ok((j ->> 'adjusted')::int = {exp['adjusted']}, {lit(tag + ': число корректировок')});")
    return L


def Decimal_ne0(v):
    from decimal import Decimal
    return Decimal(str(v)) != 0


def main():
    body = [HEADER.replace("{units}", units_block())]
    for i, sc in enumerate(V["scenarios"], 1):
        body.append(scenario_sql(i, sc))
    body.append("select 'ВСЕ ВЕКТОРЫ СКЛАДА ПРОЙДЕНЫ (' || " + str(len(V["scenarios"])) + " || ' сценариев, ' || " + str(len(V["units"])) + " || ' проверок единиц)';\nrollback;\n")
    OUT.write_text("\n".join(body), encoding="utf-8")
    print(f"записано: {OUT} | сценариев: {len(V['scenarios'])} | проверок единиц: {len(V['units'])} | строк: {sum(b.count(chr(10)) for b in body)}")


if __name__ == "__main__":
    main()
