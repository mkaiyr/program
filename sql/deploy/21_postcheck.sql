-- =====================================================================
-- POST-CHECK миграции 21 (рецептуры и списание при продаже) — ТОЛЬКО для состояния «применены миграции 19, 20 и 21; миграция 22 ещё НЕ применялась».
-- Только чтение: один SELECT; ничего не создаёт, не меняет и не удаляет, не вызывает функции склада и не трогает последовательности.
-- Данные таблиц читаются через query_to_xml (отсутствие таблицы даёт строку FAIL, а не ошибку скрипта).
-- Результат: «OK», «FAIL» (с пояснением), «INFO» (справка, на итог не влияет) и последняя строка «ИТОГ: PASS …» или «ИТОГ: FAIL …».
-- PASS — только если ВСЕ обязательные проверки прошли (проверка, вернувшая NULL, считается FAIL). Любой FAIL — остановиться.
-- ВАЖНО: после миграции 22 этот файл НЕ используйте (проверка «объектов 22 ещё нет» даст FAIL, изменятся числа) — для полного состояния есть deploy/19_22_postcheck.sql.
-- Миграции 23–25 в репозитории ещё не написаны: их объекты перечислить нельзя (см. строку INFO в конце).
-- Файл НЕ ЗАПУСКАЛСЯ автором (запуск SQL не разрешён); его текст проверяют статические тесты tests/test_warehouse_static.py — это проверка текста, а не работы в PostgreSQL.
-- =====================================================================
with
tabs(t) as (values
    ('recipe_lines'),
    ('order_stock_ops')),
fns(sig, nm, secdef, client) as (values
    ('public._require_staff()', '_require_staff', true, false),
    ('public._recipe_state(bigint)', '_recipe_state', true, false),
    ('public._need(jsonb)', '_need', true, false),
    ('public._order_pairs(bigint)', '_order_pairs', true, false),
    ('public._stock_apply_sale(bigint)', '_stock_apply_sale', true, false),
    ('public._stock_cancel_before_cooking(bigint)', '_stock_cancel_before_cooking', true, false),
    ('public._trg_order_items_stock()', '_trg_order_items_stock', true, false),
    ('public._trg_order_void_stock()', '_trg_order_void_stock', true, false),
    ('public._trg_station_cooking_mark()', '_trg_station_cooking_mark', true, false),
    ('public._cooking_mark_guard()', '_cooking_mark_guard', false, false),
    ('public._order_items_lock_guard()', '_order_items_lock_guard', true, false),
    ('public._web_station_guard()', '_web_station_guard', true, false),
    ('public._order_source_guard()', '_order_source_guard', false, false),
    ('public.stock_check_items(jsonb)', 'stock_check_items', true, true),
    ('public.order_stock_info(bigint)', 'order_stock_info', true, true),
    ('public.admin_set_recipe(bigint,jsonb)', 'admin_set_recipe', true, true),
    ('public.admin_get_recipe(bigint)', 'admin_get_recipe', true, true),
    ('public.admin_recipe_cost(bigint)', 'admin_recipe_cost', true, true),
    ('public.stock_return_selected(bigint,uuid,jsonb,text)', 'stock_return_selected', true, true),
    ('public.stock_write_off(uuid,bigint,numeric,text,bigint)', 'stock_write_off', true, true)),
cols(t, c, typ, nn, ident, dflt) as (values
    ('recipe_lines', 'menu_item_id', 'bigint', true, '', ''),
    ('recipe_lines', 'product_id', 'bigint', true, '', ''),
    ('recipe_lines', 'qty', 'numeric(18,6)', true, '', ''),
    ('recipe_lines', 'unit', 'text', true, '', ''),
    ('recipe_lines', 'updated_at', 'timestamp with time zone', true, '', 'now()'),
    ('order_stock_ops', 'order_id', 'bigint', true, '', ''),
    ('order_stock_ops', 'kind', 'text', true, '', ''),
    ('order_stock_ops', 'warning', 'jsonb', false, '', ''),
    ('order_stock_ops', 'created_at', 'timestamp with time zone', true, '', 'now()')),
fks(t, c, ref, del, upd) as (values
    ('recipe_lines', 'menu_item_id', 'menu_items', 'c', 'a'),
    ('recipe_lines', 'product_id', 'stock_products', 'r', 'a'),
    ('recipe_lines', 'unit', 'stock_units', 'r', 'r'),
    ('order_stock_ops', 'order_id', 'orders', 'c', 'a')),
chk_cols(t, c) as (values
    ('recipe_lines', 'qty'),
    ('order_stock_ops', 'kind')),
idx(name, t, uniq, partial) as (values
    ('recipe_lines_product_idx', 'recipe_lines', false, false)),
trg(t, name, fn, typ) as (values
    ('recipe_lines', 'recipe_lines_b_touch', '_touch_updated_at', 19),
    ('order_items', 'order_items_b_stock', '_trg_order_items_stock', 4),
    ('orders', 'orders_b_void_stock', '_trg_order_void_stock', 17),
    ('order_stations', 'order_stations_a_cooking_mark', '_trg_station_cooking_mark', 17),
    ('orders', 'orders_a_guard_cooking_mark', '_cooking_mark_guard', 19),
    ('order_items', 'order_items_a_lock_ins', '_order_items_lock_guard', 7),
    ('order_items', 'order_items_a_lock_upd', '_order_items_lock_guard', 19),
    ('orders', 'orders_a_guard_source', '_order_source_guard', 19),
    ('order_stations', 'order_stations_a_web_guard', '_web_station_guard', 19)),
f19(sig, nm, client) as (values
    ('public._unit_norm(text)', '_unit_norm', false),
    ('public._unit_factor(text,text)', '_unit_factor', false),
    ('public._unit_convert(numeric,text,text,integer)', '_unit_convert', false),
    ('public._scale_ok(numeric,integer)', '_scale_ok', false),
    ('public.convert_qty(numeric,text,text)', 'convert_qty', false),
    ('public._append_only()', '_append_only', false),
    ('public._stock_post(bigint,numeric,text,bigint,bigint,uuid,text,numeric,text)', '_stock_post', false),
    ('public._op_replay(text,uuid,text)', '_op_replay', false),
    ('public._product_unit_guard()', '_product_unit_guard', false),
    ('public._json_num(jsonb,text,numeric,numeric)', '_json_num', false),
    ('public.admin_add_unit(text,text,numeric)', 'admin_add_unit', true),
    ('public.admin_list_units()', 'admin_list_units', true),
    ('public.admin_save_stock_category(bigint,jsonb)', 'admin_save_stock_category', true),
    ('public.admin_list_stock_categories()', 'admin_list_stock_categories', true),
    ('public.admin_save_stock_product(bigint,jsonb)', 'admin_save_stock_product', true),
    ('public.stock_products_list(boolean)', 'stock_products_list', true),
    ('public.stock_product_history(bigint,integer)', 'stock_product_history', true),
    ('public.stock_ledger_check()', 'stock_ledger_check', true),
    ('public.admin_save_supplier(bigint,jsonb)', 'admin_save_supplier', true),
    ('public.admin_list_suppliers()', 'admin_list_suppliers', true),
    ('public.admin_save_supplier_contact(bigint,bigint,jsonb)', 'admin_save_supplier_contact', true),
    ('public.admin_delete_supplier_contact(bigint)', 'admin_delete_supplier_contact', true)),
f20(sig, nm, client) as (values
    ('public._receipt_guard()', '_receipt_guard', false),
    ('public._receipt_lines_guard()', '_receipt_lines_guard', false),
    ('public._receipt_norm_lines(jsonb)', '_receipt_norm_lines', false),
    ('public._receipt_set_lines(bigint,jsonb)', '_receipt_set_lines', false),
    ('public._apply_receipt_price(bigint,numeric,bigint)', '_apply_receipt_price', false),
    ('public._recalc_purchase_price(bigint,bigint,boolean)', '_recalc_purchase_price', false),
    ('public.admin_create_receipt(uuid,bigint,text,date,text,jsonb)', 'admin_create_receipt', true),
    ('public.admin_update_receipt_draft(bigint,bigint,text,date,text,jsonb)', 'admin_update_receipt_draft', true),
    ('public.admin_confirm_receipt(bigint)', 'admin_confirm_receipt', true),
    ('public.admin_cancel_receipt(bigint,text)', 'admin_cancel_receipt', true),
    ('public.admin_set_purchase_price(bigint,numeric,text)', 'admin_set_purchase_price', true),
    ('public.admin_receipt_get(bigint)', 'admin_receipt_get', true),
    ('public.admin_receipts_list(bigint,text,date,date,integer)', 'admin_receipts_list', true),
    ('public.stock_price_history_list(bigint,integer)', 'stock_price_history_list', true),
    ('public.supplier_summary(bigint)', 'supplier_summary', true)),
tr19(name) as (values
    ('stock_products_b_touch'),
    ('suppliers_b_touch'),
    ('stock_units_a_no_change'),
    ('stock_units_a_no_truncate'),
    ('stock_movements_a_no_change'),
    ('stock_movements_a_no_truncate'),
    ('stock_products_a_unit_guard'),
    ('stock_receipts_a_guard'),
    ('stock_receipt_lines_a_guard'),
    ('stock_price_history_a_no_change'),
    ('stock_price_history_a_no_truncate')),
later(kind, name) as (values
    ('table', 'stock_counts'),
    ('table', 'stock_count_lines'),
    ('func', '_count_guard'),
    ('func', '_count_lines_guard'),
    ('func', 'admin_cancel_count'),
    ('func', 'admin_confirm_count'),
    ('func', 'admin_count_get'),
    ('func', 'admin_counts_list'),
    ('func', 'admin_create_count'),
    ('func', 'admin_set_count_line'),
    ('func', 'admin_stock_adjust'),
    ('trigger', 'stock_counts_a_guard'),
    ('trigger', 'stock_count_lines_a_guard'),
    ('index', 'stock_count_lines_product_idx'),
    ('index', 'stock_movements_count_once_idx')),
checks(ord, chk, ok, detail) as (
  select 1, 'таблицы миграции 21 созданы (2)',
         (select count(*) from tabs where to_regclass('public.' || t) is not null) = 2,
         coalesce((select string_agg(t, ',') from tabs where to_regclass('public.' || t) is null), '')
  union all select 2, 'у таблиц миграции 21 нет последовательностей и identity-столбцов (ключи составные)',
         not exists (select 1 from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind = 'S' and c.relname ~ '^(recipe_lines|order_stock_ops)')
         and not exists (select 1 from pg_attribute a where a.attnum > 0 and not a.attisdropped and a.attidentity::text <> '' and a.attrelid in (select to_regclass('public.' || t)::oid from tabs)), ''
  union all select 3, 'столбцы: имена, типы, NOT NULL, identity (9) и нет лишних столбцов',
         (select count(*) from cols x join pg_attribute a on a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c and a.attnum > 0 and not a.attisdropped
                 and format_type(a.atttypid, a.atttypmod) = x.typ and a.attnotnull = x.nn and a.attidentity::text = x.ident) = 9
         and (select count(*) from pg_attribute a where a.attnum > 0 and not a.attisdropped and a.attrelid in (select to_regclass('public.' || t)::oid from tabs)) = 9,
         coalesce((select string_agg(x.t || '.' || x.c, ',') from cols x where not exists (select 1 from pg_attribute a where a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c and a.attnum > 0
                 and not a.attisdropped and format_type(a.atttypid, a.atttypmod) = x.typ and a.attnotnull = x.nn and a.attidentity::text = x.ident)), '')
  union all select 4, 'значения по умолчанию столбцов новых таблиц (updated_at, created_at)',
         (select count(*) from cols x join pg_attribute a on a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c and a.attnum > 0
                 left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
                 where coalesce(pg_get_expr(d.adbin, d.adrelid), '') = x.dflt) = 9, ''
  union all select 5, 'первичные ключи на обеих таблицах (составные)',
         not exists (select 1 from pg_constraint c where c.contype = 'p' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs) and array_length(c.conkey, 1) <> 2)
         and (select count(*) from pg_constraint c where c.contype = 'p' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs)) = 2, ''
  union all select 6, 'внешние ключи: ровно 4, с ожидаемыми действиями ON DELETE / ON UPDATE',
         (select count(*) from fks x join pg_constraint c on c.contype = 'f' and c.conrelid = to_regclass('public.' || x.t)::oid and c.confrelid = to_regclass('public.' || x.ref)::oid
                 and c.confdeltype::text = x.del and c.confupdtype::text = x.upd
                 join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1] and a.attname = x.c) = 4
         and (select count(*) from pg_constraint c where c.contype = 'f' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs)) = 4, ''
  union all select 7, 'CHECK-ограничения: на двух столбцах (qty, kind), многостолбцовых нет и всего 2',
         (select count(*) from chk_cols x join pg_attribute a on a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c
                 where exists (select 1 from pg_constraint c where c.contype = 'c' and c.conrelid = a.attrelid and c.conkey = array[a.attnum])) = 2
         and (select count(*) from pg_constraint c where c.contype = 'c' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs) and array_length(c.conkey, 1) <> 1) = 0
         and (select count(*) from pg_constraint c where c.contype = 'c' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs)) = 2, ''
  union all select 8, 'orders: source (text, NOT NULL, по умолчанию pos, CHECK pos/web) и cooking_started_at (timestamptz, NULL допустим)',
         (select count(*) from pg_attribute a where a.attrelid = to_regclass('public.orders')::oid and a.attname = 'source' and a.attnum > 0 and not a.attisdropped
                 and format_type(a.atttypid, a.atttypmod) = 'text' and a.attnotnull
                 and exists (select 1 from pg_attrdef d where d.adrelid = a.attrelid and d.adnum = a.attnum and pg_get_expr(d.adbin, d.adrelid) = '''pos''::text')
                 and exists (select 1 from pg_constraint c where c.contype = 'c' and c.conrelid = a.attrelid and c.conkey = array[a.attnum] and pg_get_constraintdef(c.oid) like '%pos%' and pg_get_constraintdef(c.oid) like '%web%')) = 1
         and (select count(*) from pg_attribute a where a.attrelid = to_regclass('public.orders')::oid and a.attname = 'cooking_started_at' and a.attnum > 0 and not a.attisdropped
                 and format_type(a.atttypid, a.atttypmod) = 'timestamp with time zone' and not a.attnotnull
                 and not exists (select 1 from pg_attrdef d where d.adrelid = a.attrelid and d.adnum = a.attnum)) = 1, ''
  union all select 9, 'индексы: recipe_lines_product_idx (неуникальный), 2 первичных, всего 3',
         (select count(*) from idx x join pg_class i on i.relname = x.name and i.relnamespace = 'public'::regnamespace join pg_index p on p.indexrelid = i.oid
                 and p.indrelid = to_regclass('public.' || x.t)::oid and p.indisunique = x.uniq and (p.indpred is not null) = x.partial) = 1
         and (select count(*) from pg_index p where p.indisprimary and p.indrelid in (select to_regclass('public.' || t)::oid from tabs)) = 2
         and (select count(*) from pg_index p where p.indrelid in (select to_regclass('public.' || t)::oid from tabs)) = 3, ''
  union all select 10, 'RLS включён на обеих таблицах',
         (select count(*) from tabs join pg_class c on c.oid = to_regclass('public.' || t)::oid where c.relrowsecurity) = 2, ''
  union all select 11, 'политик на таблицах миграции 21 нет',
         (select count(*) from pg_policies where schemaname = 'public' and tablename in (select t from tabs)) = 0, ''
  union all select 12, 'таблицы: нет прав у PUBLIC, anon и authenticated (в том числе на столбцы)',
         not exists (select 1 from tabs where case when to_regclass('public.' || t) is null then false else
                       has_table_privilege('anon', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger')
                    or has_table_privilege('authenticated', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger')
                    or has_any_column_privilege('anon', 'public.' || t, 'select,insert,update,references')
                    or has_any_column_privilege('authenticated', 'public.' || t, 'select,insert,update,references')
                    or exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a where c.oid = to_regclass('public.' || t)::oid and a.grantee = 0) end), ''
  union all select 13, 'все 20 функций миграции 21 существуют с точными сигнатурами',
         (select count(*) from fns where to_regprocedure(sig) is not null) = 20,
         coalesce((select string_agg(nm, ',') from fns where to_regprocedure(sig) is null), '')
  union all select 14, 'имён функций миграции 21 ровно 20 (нет перегрузок)',
         (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and proname in (select nm from fns)) = 20, ''
  union all select 15, 'SECURITY DEFINER: 18 функций определяют права владельца, 2 охранных триггерных — нет (как задумано)',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid where p.prosecdef = f.secdef) = 20, ''
  union all select 16, 'search_path пуст у всех 20 функций',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                 where exists (select 1 from unnest(coalesce(p.proconfig, '{}'::text[])) cfg where cfg in ('search_path=""', 'search_path='))) = 20, ''
  union all select 17, 'EXECUTE: PUBLIC и anon — нет ни у одной; authenticated — только у 7 клиентских функций',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid) = 20
         and not exists (select 1 from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                          where exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0)
                             or has_function_privilege('anon', p.oid, 'execute')
                             or has_function_privilege('authenticated', p.oid, 'execute') <> f.client), ''
  union all select 18, 'проверка роли внутри: 5 администраторских функций вызывают _require_admin(), 2 кассовых — _require_staff()',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                 where f.nm in ('admin_set_recipe', 'admin_get_recipe', 'admin_recipe_cost', 'stock_return_selected', 'stock_write_off') and p.prosrc like '%public._require_admin()%') = 5
         and (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                 where f.nm in ('stock_check_items', 'order_stock_info') and p.prosrc like '%public._require_staff()%') = 2, ''
  union all select 19, 'логика: продажа — блокировка заказа и товаров, единый снимок расхода, отказ ORDER_NOT_SELLABLE; рецепт — блокировка блюда; возврат и потери — ключ с отпечатком',
         (select count(*) from pg_proc p where p.oid = to_regprocedure('public._stock_apply_sale(bigint)')::oid and p.prosrc ilike '%for update%' and p.prosrc like '%ORDER_NOT_SELLABLE%'
                 and p.prosrc like '%v_need%' and p.prosrc like '%_stock_post%' and p.prosrc like '%INSUFFICIENT_STOCK%' and p.prosrc like '%no_price%') = 1
         and (select count(*) from pg_proc p where p.oid = to_regprocedure('public.admin_set_recipe(bigint,jsonb)')::oid and p.prosrc like '%from public.menu_items where id = p_item_id for update%'
                 and p.prosrc like '%_unit_convert%') = 1
         and (select count(*) from pg_proc p where p.oid = to_regprocedure('public.stock_return_selected(bigint,uuid,jsonb,text)')::oid and p.prosrc like '%_op_replay%' and p.prosrc ilike '%for update%') = 1
         and (select count(*) from pg_proc p where p.oid = to_regprocedure('public.stock_write_off(uuid,bigint,numeric,text,bigint)')::oid and p.prosrc like '%_op_replay%' and p.prosrc ilike '%for update%') = 1
         and (select count(*) from pg_proc p where p.oid = to_regprocedure('public._stock_cancel_before_cooking(bigint)')::oid and p.prosrc ilike '%for update%' and p.prosrc like '%cancel%') = 1, ''
  union all select 20, 'триггеры: 9 ожидаемых (таблица, имя, функция, тип, включён); на recipe_lines один, на order_stock_ops нет',
         (select count(*) from trg x join pg_trigger t on t.tgrelid = to_regclass('public.' || x.t)::oid and t.tgname = x.name and not t.tgisinternal and t.tgenabled = 'O' and t.tgtype = x.typ
                 join pg_proc p on p.oid = t.tgfoid and p.proname = x.fn and p.pronamespace = 'public'::regnamespace) = 9
         and (select count(*) from pg_trigger t where not t.tgisinternal and t.tgrelid = to_regclass('public.recipe_lines')::oid) = 1
         and (select count(*) from pg_trigger t where not t.tgisinternal and t.tgrelid = to_regclass('public.order_stock_ops')::oid) = 0, ''
  union all select 21, 'триггеры 21: переходная таблица у продажи, список столбцов у аннулирования, условия WHEN у охранных',
         exists (select 1 from pg_trigger t where t.tgname = 'order_items_b_stock' and t.tgnewtable is not null and t.tgtype = 4)
         and exists (select 1 from pg_trigger t where t.tgname = 'orders_b_void_stock' and pg_get_triggerdef(t.oid) like '%UPDATE OF voided_at%' and pg_get_triggerdef(t.oid) like '%WHEN%')
         and exists (select 1 from pg_trigger t where t.tgname = 'order_items_a_lock_upd' and pg_get_triggerdef(t.oid) like '%UPDATE OF menu_item_id, quantity%' and pg_get_triggerdef(t.oid) like '%WHEN%')
         and exists (select 1 from pg_trigger t where t.tgname = 'orders_a_guard_source' and pg_get_triggerdef(t.oid) like '%UPDATE OF source%')
         and exists (select 1 from pg_trigger t where t.tgname = 'order_stations_a_web_guard' and pg_get_triggerdef(t.oid) like '%UPDATE OF status%' and pg_get_triggerdef(t.oid) like '%WHEN%'), ''
  union all select 22, 'журнал неизменяем и складские функции 21 не пишут в него напрямую: два защитных триггера включены, ни одна функция 21 не содержит insert/update в stock_movements или stock_products',
         (select count(*) from pg_trigger t where not t.tgisinternal and t.tgenabled = 'O' and t.tgrelid = to_regclass('public.stock_movements')::oid and t.tgname in ('stock_movements_a_no_change', 'stock_movements_a_no_truncate')) = 2
         and (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                 where p.prosrc ~* 'insert\s+into\s+public\.stock_movements' or p.prosrc ~* 'update\s+public\.stock_movements' or p.prosrc ~* 'delete\s+from\s+public\.stock_movements' or p.prosrc ~* 'update\s+public\.stock_products') = 0, ''
  union all select 23, 'зависимость от 19 и 20: таблицы, функции с точными сигнатурами и прежними правами, триггеры; охрана единицы — версия миграции 20 (с рецептурами, ценой и историей цен)',
         (select count(*) from (values ('stock_units'), ('stock_categories'), ('stock_products'), ('suppliers'), ('supplier_contacts'), ('stock_movements'), ('stock_receipts'), ('stock_receipt_lines'), ('stock_price_history')) v(t) where to_regclass('public.' || t) is not null) = 9
         and (select count(*) from f19 where to_regprocedure(sig) is not null) = 22
         and (select count(*) from f20 where to_regprocedure(sig) is not null) = 15
         and (select count(*) from tr19 x join pg_trigger t on t.tgname = x.name and not t.tgisinternal and t.tgenabled = 'O') = 11
         and not exists (select 1 from (select sig, client from f19 union all select sig, client from f20) f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                          where exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0)
                             or has_function_privilege('anon', p.oid, 'execute')
                             or has_function_privilege('authenticated', p.oid, 'execute') <> f.client)
         and (select count(*) from pg_proc p where p.oid = to_regprocedure('public._product_unit_guard()')::oid and p.prosrc like '%stock_price_history%' and p.prosrc like '%recipe_lines%' and p.prosrc like '%old.min_stock > 0%') = 1
         and (select count(*) from pg_proc p where p.oid = to_regprocedure('public._stock_post(bigint,numeric,text,bigint,bigint,uuid,text,numeric,text)')::oid and p.prosrc ilike '%for update%') = 1, ''
  union all select 24, 'после чистого применения таблицы миграции 21 пусты',
         case when (select count(*) from tabs where to_regclass('public.' || t) is not null) = 2
              then (xpath('/row/v/text()', query_to_xml('select (select count(*) from public.recipe_lines) + (select count(*) from public.order_stock_ops) as v', false, true, '')))[1]::text = '0'
              else false end, ''
  union all select 25, 'итоговые числа: функций public 149 (92 + 22 + 15 + 20), таблиц public 30, authenticated EXECUTE 90 (62 + 12 + 9 + 7), anon 2, PUBLIC 0',
         (select count(*) from pg_proc where pronamespace = 'public'::regnamespace) = 149
         and (select count(*) from pg_tables where schemaname = 'public') = 30
         and (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and has_function_privilege('authenticated', oid, 'execute')) = 90
         and (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and has_function_privilege('anon', oid, 'execute')) = 2
         and not exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where p.pronamespace = 'public'::regnamespace and a.grantee = 0), ''
  union all select 26, 'стадия: объектов миграции 22 ещё нет (таблицы, функции, триггеры, индексы)',
         not exists (select 1 from later where kind = 'table' and to_regclass('public.' || name) is not null)
         and not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname in (select name from later where kind = 'func'))
         and not exists (select 1 from pg_trigger where not tgisinternal and tgname in (select name from later where kind = 'trigger'))
         and not exists (select 1 from pg_class where relnamespace = 'public'::regnamespace and relname in (select name from later where kind = 'index')), ''
  union all select 27, 'нет неожиданных объектов со именами рецептур и учёта заказов (отношения и функции)',
         not exists (select 1 from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p', 'v', 'm', 'S', 'f', 'i') and c.relname ~ '^(recipe_|order_stock_)'
                       and c.relname not in ('recipe_lines', 'order_stock_ops', 'recipe_lines_product_idx', 'recipe_lines_pkey', 'order_stock_ops_pkey'))
         and not exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname ~ '^(_recipe_|_need$|_order_pairs|_stock_apply|_stock_cancel|_trg_order|_trg_station|_cooking_mark|_order_items_lock|_web_station|_order_source|_require_staff|stock_check|order_stock|admin_.*recipe|stock_return|stock_write)'
                           and p.proname not in (select nm from fns)), ''
)
select result from (
  select ord, case when ok is true then 'OK  ' else 'FAIL' end || ' | ' || chk || case when coalesce(detail, '') <> '' then ' | ' || detail else '' end as result from checks
  union all select 91, 'INFO | база: ' || current_database() || '; пользователь: ' || current_user || '; порт сервера: ' || current_setting('port') || '; PostgreSQL ' || current_setting('server_version')
         || '; кодировка: ' || (select pg_encoding_to_char(encoding) from pg_database where datname = current_database())
         || '; подключение: ' || case when inet_server_addr() is null then 'unix-сокет (какой именно — проверьте снаружи)' else 'TCP' end
  union all select 92, 'INFO | миграции 23–25 в репозитории ещё не написаны: их объекты перечислить нельзя, отсутствие проверено только для миграции 22'
  union all select 99, 'ИТОГ: ' || case when count(*) filter (where ok is not true) = 0 then 'PASS — все ' || count(*) || ' обязательных проверок миграции 21 пройдены'
                                        else 'FAIL — не прошло ' || count(*) filter (where ok is not true) || ' из ' || count(*) || ' обязательных проверок' end from checks
) x order by ord;
