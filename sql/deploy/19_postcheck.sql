-- =====================================================================
-- POST-CHECK миграции 19 (складское ядро) — ТОЛЬКО для состояния «применена миграция 19, миграции 20–22 ещё НЕ применялись».
-- ТОЛЬКО ЧТЕНИЕ: один оператор SELECT; ничего не создаёт, не изменяет и не удаляет; не вызывает функции склада и не трогает последовательности (nextval/setval не используются).
-- Данные таблиц читаются только запросами count/string_agg через query_to_xml (так отсутствие таблицы даёт строку FAIL, а не ошибку скрипта).
-- Результат: строки «OK», «FAIL» (с пояснением), «INFO» (справка, на итог не влияет) и последняя строка «ИТОГ: PASS …» или «ИТОГ: FAIL …».
-- PASS — только если ВСЕ обязательные проверки прошли (проверка, вернувшая NULL, считается FAIL). Любой FAIL — остановить работу и не продолжать.
-- ВАЖНО: после миграций 20–22 этот файл НЕ используйте (в нём проверка стадии «объектов 20–22 ещё нет» даст FAIL, а число индексов и триггеров изменится) — для полного состояния есть deploy/19_22_postcheck.sql.
-- Файл НЕ ЗАПУСКАЛСЯ автором (запуск SQL не разрешён); статически его проверяет tests/test_warehouse_static.py — это проверка текста, а не работы в PostgreSQL.
-- =====================================================================
with
tabs(t) as (values
    ('stock_units'),
    ('stock_categories'),
    ('stock_products'),
    ('suppliers'),
    ('supplier_contacts'),
    ('stock_movements')),
seqs(s) as (values
    ('stock_categories_id_seq'),
    ('stock_products_id_seq'),
    ('suppliers_id_seq'),
    ('supplier_contacts_id_seq'),
    ('stock_movements_id_seq')),
fns(sig, nm, secdef, client) as (values
    ('public._unit_norm(text)', '_unit_norm', false, false),
    ('public._unit_factor(text,text)', '_unit_factor', true, false),
    ('public._unit_convert(numeric,text,text,integer)', '_unit_convert', true, false),
    ('public._scale_ok(numeric,integer)', '_scale_ok', false, false),
    ('public.convert_qty(numeric,text,text)', 'convert_qty', true, false),
    ('public._append_only()', '_append_only', false, false),
    ('public._stock_post(bigint,numeric,text,bigint,bigint,uuid,text,numeric,text)', '_stock_post', true, false),
    ('public._op_replay(text,uuid,text)', '_op_replay', true, false),
    ('public._product_unit_guard()', '_product_unit_guard', true, false),
    ('public._json_num(jsonb,text,numeric,numeric)', '_json_num', false, false),
    ('public.admin_add_unit(text,text,numeric)', 'admin_add_unit', true, true),
    ('public.admin_list_units()', 'admin_list_units', true, true),
    ('public.admin_save_stock_category(bigint,jsonb)', 'admin_save_stock_category', true, true),
    ('public.admin_list_stock_categories()', 'admin_list_stock_categories', true, true),
    ('public.admin_save_stock_product(bigint,jsonb)', 'admin_save_stock_product', true, true),
    ('public.stock_products_list(boolean)', 'stock_products_list', true, true),
    ('public.stock_product_history(bigint,integer)', 'stock_product_history', true, true),
    ('public.stock_ledger_check()', 'stock_ledger_check', true, true),
    ('public.admin_save_supplier(bigint,jsonb)', 'admin_save_supplier', true, true),
    ('public.admin_list_suppliers()', 'admin_list_suppliers', true, true),
    ('public.admin_save_supplier_contact(bigint,bigint,jsonb)', 'admin_save_supplier_contact', true, true),
    ('public.admin_delete_supplier_contact(bigint)', 'admin_delete_supplier_contact', true, true)),
cols(t, c, typ, nn, ident, dflt) as (values
    ('stock_units', 'code', 'text', true, '', ''),
    ('stock_units', 'dimension', 'text', true, '', ''),
    ('stock_units', 'to_base', 'numeric(20,9)', true, '', ''),
    ('stock_units', 'sort', 'integer', true, '', '0'),
    ('stock_categories', 'id', 'bigint', true, 'a', ''),
    ('stock_categories', 'name', 'text', true, '', ''),
    ('stock_categories', 'sort', 'integer', true, '', '0'),
    ('stock_categories', 'active', 'boolean', true, '', 'true'),
    ('stock_categories', 'created_at', 'timestamp with time zone', true, '', 'now()'),
    ('stock_products', 'id', 'bigint', true, 'a', ''),
    ('stock_products', 'name', 'text', true, '', ''),
    ('stock_products', 'category_id', 'bigint', false, '', ''),
    ('stock_products', 'unit', 'text', true, '', ''),
    ('stock_products', 'purchase_price', 'numeric(18,8)', false, '', ''),
    ('stock_products', 'min_stock', 'numeric(18,6)', true, '', '0'),
    ('stock_products', 'stock', 'numeric(18,6)', true, '', '0'),
    ('stock_products', 'active', 'boolean', true, '', 'true'),
    ('stock_products', 'catalog_ingredient_id', 'text', false, '', ''),
    ('stock_products', 'note', 'text', true, '', '''''::text'),
    ('stock_products', 'created_at', 'timestamp with time zone', true, '', 'now()'),
    ('stock_products', 'updated_at', 'timestamp with time zone', true, '', 'now()'),
    ('suppliers', 'id', 'bigint', true, 'a', ''),
    ('suppliers', 'name', 'text', true, '', ''),
    ('suppliers', 'comment', 'text', true, '', '''''::text'),
    ('suppliers', 'active', 'boolean', true, '', 'true'),
    ('suppliers', 'created_at', 'timestamp with time zone', true, '', 'now()'),
    ('suppliers', 'updated_at', 'timestamp with time zone', true, '', 'now()'),
    ('supplier_contacts', 'id', 'bigint', true, 'a', ''),
    ('supplier_contacts', 'supplier_id', 'bigint', true, '', ''),
    ('supplier_contacts', 'kind', 'text', true, '', ''),
    ('supplier_contacts', 'value', 'text', true, '', ''),
    ('supplier_contacts', 'note', 'text', true, '', '''''::text'),
    ('supplier_contacts', 'created_at', 'timestamp with time zone', true, '', 'now()'),
    ('stock_movements', 'id', 'bigint', true, 'a', ''),
    ('stock_movements', 'product_id', 'bigint', true, '', ''),
    ('stock_movements', 'delta', 'numeric(18,6)', true, '', ''),
    ('stock_movements', 'balance_after', 'numeric(18,6)', true, '', ''),
    ('stock_movements', 'kind', 'text', true, '', ''),
    ('stock_movements', 'order_id', 'bigint', false, '', ''),
    ('stock_movements', 'ref_id', 'bigint', false, '', ''),
    ('stock_movements', 'op_key', 'uuid', false, '', ''),
    ('stock_movements', 'reason', 'text', true, '', ''),
    ('stock_movements', 'unit_cost', 'numeric(18,8)', false, '', ''),
    ('stock_movements', 'actor', 'uuid', false, '', ''),
    ('stock_movements', 'actor_kind', 'text', true, '', ''),
    ('stock_movements', 'op_hash', 'text', false, '', ''),
    ('stock_movements', 'created_at', 'timestamp with time zone', true, '', 'now()')),
fks(t, c, ref, del, upd) as (values
    ('stock_products', 'category_id', 'stock_categories', 'n', 'a'),
    ('stock_products', 'unit', 'stock_units', 'r', 'r'),
    ('stock_products', 'catalog_ingredient_id', 'ingredients', 'n', 'a'),
    ('supplier_contacts', 'supplier_id', 'suppliers', 'c', 'a'),
    ('stock_movements', 'product_id', 'stock_products', 'r', 'a')),
chk_cols(t, c) as (values
    ('stock_units', 'code'),
    ('stock_units', 'dimension'),
    ('stock_units', 'to_base'),
    ('stock_categories', 'name'),
    ('stock_categories', 'sort'),
    ('stock_products', 'name'),
    ('stock_products', 'purchase_price'),
    ('stock_products', 'min_stock'),
    ('stock_products', 'stock'),
    ('stock_products', 'note'),
    ('suppliers', 'name'),
    ('suppliers', 'comment'),
    ('supplier_contacts', 'kind'),
    ('supplier_contacts', 'value'),
    ('supplier_contacts', 'note'),
    ('stock_movements', 'delta'),
    ('stock_movements', 'balance_after'),
    ('stock_movements', 'kind'),
    ('stock_movements', 'reason'),
    ('stock_movements', 'unit_cost'),
    ('stock_movements', 'actor_kind')),
idx(name, t, uniq, partial) as (values
    ('stock_units_base_idx', 'stock_units', true, true),
    ('stock_categories_name_key', 'stock_categories', true, false),
    ('stock_products_name_key', 'stock_products', true, false),
    ('stock_products_category_idx', 'stock_products', false, false),
    ('stock_products_ingredient_idx', 'stock_products', false, true),
    ('suppliers_name_key', 'suppliers', true, false),
    ('supplier_contacts_supplier_idx', 'supplier_contacts', false, false),
    ('stock_movements_product_idx', 'stock_movements', false, false),
    ('stock_movements_order_idx', 'stock_movements', false, true),
    ('stock_movements_ref_idx', 'stock_movements', false, true),
    ('stock_movements_op_key_idx', 'stock_movements', true, true)),
trg(t, name, fn, typ) as (values
    ('stock_units', 'stock_units_a_no_change', '_append_only', 27),
    ('stock_units', 'stock_units_a_no_truncate', '_append_only', 34),
    ('stock_movements', 'stock_movements_a_no_change', '_append_only', 27),
    ('stock_movements', 'stock_movements_a_no_truncate', '_append_only', 34),
    ('stock_products', 'stock_products_b_touch', '_touch_updated_at', 19),
    ('stock_products', 'stock_products_a_unit_guard', '_product_unit_guard', 19),
    ('suppliers', 'suppliers_b_touch', '_touch_updated_at', 19)),
later(kind, name) as (values
    ('table', 'stock_receipts'),
    ('table', 'stock_receipt_lines'),
    ('table', 'stock_price_history'),
    ('table', 'recipe_lines'),
    ('table', 'order_stock_ops'),
    ('table', 'stock_counts'),
    ('table', 'stock_count_lines'),
    ('func', '_apply_receipt_price'),
    ('func', '_cooking_mark_guard'),
    ('func', '_count_guard'),
    ('func', '_count_lines_guard'),
    ('func', '_need'),
    ('func', '_order_items_lock_guard'),
    ('func', '_order_pairs'),
    ('func', '_order_source_guard'),
    ('func', '_recalc_purchase_price'),
    ('func', '_receipt_guard'),
    ('func', '_receipt_lines_guard'),
    ('func', '_receipt_norm_lines'),
    ('func', '_receipt_set_lines'),
    ('func', '_recipe_state'),
    ('func', '_require_staff'),
    ('func', '_stock_apply_sale'),
    ('func', '_stock_cancel_before_cooking'),
    ('func', '_trg_order_items_stock'),
    ('func', '_trg_order_void_stock'),
    ('func', '_trg_station_cooking_mark'),
    ('func', '_web_station_guard'),
    ('func', 'admin_cancel_count'),
    ('func', 'admin_cancel_receipt'),
    ('func', 'admin_confirm_count'),
    ('func', 'admin_confirm_receipt'),
    ('func', 'admin_count_get'),
    ('func', 'admin_counts_list'),
    ('func', 'admin_create_count'),
    ('func', 'admin_create_receipt'),
    ('func', 'admin_get_recipe'),
    ('func', 'admin_receipt_get'),
    ('func', 'admin_receipts_list'),
    ('func', 'admin_recipe_cost'),
    ('func', 'admin_set_count_line'),
    ('func', 'admin_set_purchase_price'),
    ('func', 'admin_set_recipe'),
    ('func', 'admin_stock_adjust'),
    ('func', 'admin_update_receipt_draft'),
    ('func', 'order_stock_info'),
    ('func', 'stock_check_items'),
    ('func', 'stock_price_history_list'),
    ('func', 'stock_return_selected'),
    ('func', 'stock_write_off'),
    ('func', 'supplier_summary')),
checks(ord, chk, ok, detail) as (
  select 1, 'таблицы миграции 19 созданы (6)',
         (select count(*) from tabs where to_regclass('public.' || t) is not null) = 6,
         coalesce((select string_agg(t, ',') from tabs where to_regclass('public.' || t) is null), '')
  union all select 2, 'последовательности созданы (5)',
         (select count(*) from seqs s join pg_class c on c.oid = to_regclass('public.' || s.s)::oid and c.relkind = 'S') = 5,
         coalesce((select string_agg(s, ',') from seqs where to_regclass('public.' || s) is null), '')
  union all select 3, 'столбцы: имена, типы, NOT NULL, identity (47) и нет лишних столбцов',
         (select count(*) from cols x join pg_attribute a on a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c and a.attnum > 0 and not a.attisdropped
                 and format_type(a.atttypid, a.atttypmod) = x.typ and a.attnotnull = x.nn and a.attidentity::text = x.ident) = 47
         and (select count(*) from pg_attribute a where a.attnum > 0 and not a.attisdropped and a.attrelid in (select to_regclass('public.' || t)::oid from tabs)) = 47,
         coalesce((select string_agg(x.t || '.' || x.c, ',') from cols x where not exists (select 1 from pg_attribute a where a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c and a.attnum > 0
                 and not a.attisdropped and format_type(a.atttypid, a.atttypmod) = x.typ and a.attnotnull = x.nn and a.attidentity::text = x.ident)), '')
  union all select 4, 'значения по умолчанию столбцов (sort, active, stock, min_stock, note, comment, created_at, updated_at)',
         (select count(*) from cols x join pg_attribute a on a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c and a.attnum > 0
                 left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
                 where coalesce(pg_get_expr(d.adbin, d.adrelid), '') = x.dflt) = 47, ''
  union all select 5, 'первичные ключи на всех 6 таблицах',
         (select count(*) from pg_constraint c where c.contype = 'p' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs)) = 6, ''
  union all select 6, 'внешние ключи: ровно 5, с ожидаемыми действиями ON DELETE / ON UPDATE',
         (select count(*) from fks x join pg_constraint c on c.contype = 'f' and c.conrelid = to_regclass('public.' || x.t)::oid and c.confrelid = to_regclass('public.' || x.ref)::oid
                 and c.confdeltype::text = x.del and c.confupdtype::text = x.upd
                 join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1] and a.attname = x.c) = 5
         and (select count(*) from pg_constraint c where c.contype = 'f' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs)) = 5, ''
  union all select 7, 'CHECK-ограничения: на каждом из 21 столбцов, два именованных (actor, op) и всего 23',
         (select count(*) from chk_cols x join pg_attribute a on a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c
                 where exists (select 1 from pg_constraint c where c.contype = 'c' and c.conrelid = a.attrelid and c.conkey = array[a.attnum])) = 21
         and (select count(*) from pg_constraint c where c.contype = 'c' and c.conrelid = to_regclass('public.stock_movements')::oid and c.conname in ('stock_movements_actor_chk', 'stock_movements_op_chk')) = 2
         and (select count(*) from pg_constraint c where c.contype = 'c' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs)) = 23, ''
  union all select 8, 'индексы: 11 ожидаемых (уникальность и частичность), 6 первичных, всего 17',
         (select count(*) from idx x join pg_class i on i.relname = x.name and i.relnamespace = 'public'::regnamespace join pg_index p on p.indexrelid = i.oid
                 and p.indrelid = to_regclass('public.' || x.t)::oid and p.indisunique = x.uniq and (p.indpred is not null) = x.partial) = 11
         and (select count(*) from pg_index p where p.indisprimary and p.indrelid in (select to_regclass('public.' || t)::oid from tabs)) = 6
         and (select count(*) from pg_index p where p.indrelid in (select to_regclass('public.' || t)::oid from tabs)) = 17, ''
  union all select 9, 'определения ключевых индексов: (kind, op_key, product_id) и одна базовая единица на величину',
         exists (select 1 from pg_indexes where schemaname = 'public' and indexname = 'stock_movements_op_key_idx' and indexdef like '%(kind, op_key, product_id)%' and indexdef like '%WHERE%')
         and exists (select 1 from pg_indexes where schemaname = 'public' and indexname = 'stock_units_base_idx' and indexdef like '%(dimension)%' and indexdef like '%WHERE%'), ''
  union all select 10, 'RLS включён на всех 6 таблицах',
         (select count(*) from tabs join pg_class c on c.oid = to_regclass('public.' || t)::oid where c.relrowsecurity) = 6, ''
  union all select 11, 'политик на таблицах склада нет',
         (select count(*) from pg_policies where schemaname = 'public' and tablename in (select t from tabs)) = 0, ''
  union all select 12, 'таблицы: нет прав у PUBLIC, anon и authenticated (в том числе на столбцы)',
         not exists (select 1 from tabs where case when to_regclass('public.' || t) is null then false else
                       has_table_privilege('anon', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger')
                    or has_table_privilege('authenticated', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger')
                    or has_any_column_privilege('anon', 'public.' || t, 'select,insert,update,references')
                    or has_any_column_privilege('authenticated', 'public.' || t, 'select,insert,update,references')
                    or exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a where c.oid = to_regclass('public.' || t)::oid and a.grantee = 0) end), ''
  union all select 13, 'последовательности: нет прав у PUBLIC, anon и authenticated',
         not exists (select 1 from seqs where case when to_regclass('public.' || s) is null then false else
                       has_sequence_privilege('anon', 'public.' || s, 'usage,select,update')
                    or has_sequence_privilege('authenticated', 'public.' || s, 'usage,select,update')
                    or exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('S', c.relowner))) a where c.oid = to_regclass('public.' || s)::oid and a.grantee = 0) end), ''
  union all select 14, 'все 22 функции существуют с точными сигнатурами',
         (select count(*) from fns where to_regprocedure(sig) is not null) = 22,
         coalesce((select string_agg(nm, ',') from fns where to_regprocedure(sig) is null), '')
  union all select 15, 'имён функций ровно 22 (нет перегрузок)',
         (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and proname in (select nm from fns)) = 22, ''
  union all select 16, 'SECURITY DEFINER: 18 функций определяют права владельца, 4 — нет (как задумано)',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid where p.prosecdef = f.secdef) = 22, ''
  union all select 17, 'search_path пуст у всех 22 функций',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                 where exists (select 1 from unnest(coalesce(p.proconfig, '{}'::text[])) cfg where cfg in ('search_path=""', 'search_path='))) = 22, ''
  union all select 18, 'EXECUTE: PUBLIC и anon — нет ни у одной; authenticated — только у 12 клиентских функций',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid) = 22
         and not exists (select 1 from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                          where exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0)
                             or has_function_privilege('anon', p.oid, 'execute')
                             or has_function_privilege('authenticated', p.oid, 'execute') <> f.client), ''
  union all select 19, 'все 12 клиентских функций вызывают _require_admin()',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid where f.client and p.prosrc like '%public._require_admin()%') = 12, ''
  union all select 20, '_stock_post блокирует строку товара (FOR UPDATE)',
         (select count(*) from pg_proc p where p.oid = to_regprocedure('public._stock_post(bigint,numeric,text,bigint,bigint,uuid,text,numeric,text)')::oid and p.prosrc ilike '%for update%') = 1, ''
  union all select 21, 'триггеры: 7 ожидаемых (таблица, имя, функция, тип, включён) и всего 7 на таблицах склада',
         (select count(*) from trg x join pg_trigger t on t.tgrelid = to_regclass('public.' || x.t)::oid and t.tgname = x.name and not t.tgisinternal and t.tgenabled = 'O' and t.tgtype = x.typ
                 join pg_proc p on p.oid = t.tgfoid and p.proname = x.fn and p.pronamespace = 'public'::regnamespace) = 7
         and (select count(*) from pg_trigger t where not t.tgisinternal and t.tgrelid in (select to_regclass('public.' || t)::oid from tabs)) = 7, ''
  union all select 22, 'триггер охраны единицы: UPDATE OF unit с условием WHEN',
         exists (select 1 from pg_trigger t where t.tgname = 'stock_products_a_unit_guard' and t.tgrelid = to_regclass('public.stock_products')::oid
                  and pg_get_triggerdef(t.oid) like '%UPDATE OF unit%' and pg_get_triggerdef(t.oid) like '%WHEN%'), ''
  union all select 23, 'справочник единиц: ровно 5 стандартных (кг, г, л, мл, шт.) с коэффициентами и порядком',
         case when (select count(*) from tabs where to_regclass('public.' || t) is not null) = 6
              then (xpath('/row/v/text()', query_to_xml('select coalesce(string_agg(code || '':'' || dimension || '':'' || trim_scale(to_base)::text || '':'' || sort::text, '','' order by sort), '''') as v from public.stock_units', false, true, '')))[1]::text
                   = 'кг:mass:1000:1,г:mass:1:2,л:volume:1000:3,мл:volume:1:4,шт.:count:1:5'
              else false end, ''
  union all select 24, 'после чистого применения остальные 5 таблиц склада пусты',
         case when (select count(*) from tabs where to_regclass('public.' || t) is not null) = 6
              then (xpath('/row/v/text()', query_to_xml('select (select count(*) from public.stock_categories) + (select count(*) from public.stock_products) + (select count(*) from public.suppliers) + (select count(*) from public.supplier_contacts) + (select count(*) from public.stock_movements) as v', false, true, '')))[1]::text = '0'
              else false end, ''
  union all select 25, 'стадия: объектов миграций 20–22 ещё нет (таблицы, столбцы orders, функции)',
         not exists (select 1 from later where kind = 'table' and to_regclass('public.' || name) is not null)
         and not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name in ('source', 'cooking_started_at'))
         and not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname in (select name from later where kind = 'func')), ''
  union all select 26, 'нет неожиданных объектов со складскими именами (отношения и функции)',
         not exists (select 1 from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p', 'v', 'm', 'S', 'f', 'i')
                       and c.relname ~ '^(stock_|suppliers|supplier_|recipe_lines|order_stock_)'
                       and c.relname not in ('stock_units', 'stock_categories', 'stock_products', 'suppliers', 'supplier_contacts', 'stock_movements', 'stock_categories_id_seq', 'stock_products_id_seq', 'suppliers_id_seq', 'supplier_contacts_id_seq', 'stock_movements_id_seq', 'stock_units_base_idx', 'stock_categories_name_key', 'stock_products_name_key', 'stock_products_category_idx', 'stock_products_ingredient_idx', 'suppliers_name_key', 'supplier_contacts_supplier_idx', 'stock_movements_product_idx', 'stock_movements_order_idx', 'stock_movements_ref_idx', 'stock_movements_op_key_idx', 'stock_units_pkey', 'stock_categories_pkey', 'stock_products_pkey', 'suppliers_pkey', 'supplier_contacts_pkey', 'stock_movements_pkey')
                       and c.relname not in (select name from later where kind = 'table'))
         and not exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname ~ '^(admin_.*(unit|stock|supplier)|_?stock_|convert_qty|_unit_|_scale_ok|_op_replay|_append_only|_json_num|_product_unit_guard)'
                           and p.proname not in (select nm from fns) and p.proname not in (select name from later where kind = 'func')), ''
)
select result from (
  select ord, case when ok is true then 'OK  ' else 'FAIL' end || ' | ' || chk || case when coalesce(detail, '') <> '' then ' | ' || detail else '' end as result from checks
  union all select 91, 'INFO | база: ' || current_database() || '; пользователь: ' || current_user || '; порт сервера: ' || current_setting('port') || '; PostgreSQL ' || current_setting('server_version')
         || '; кодировка: ' || (select pg_encoding_to_char(encoding) from pg_database where datname = current_database())
         || '; подключение: ' || case when inet_server_addr() is null then 'unix-сокет (какой именно — проверьте снаружи)' else 'TCP' end
  union all select 92, 'INFO | последние значения последовательностей (пусто или null — не использовались; после тестов могут быть больше нуля): '
         || coalesce((select string_agg(sequencename || '=' || coalesce(last_value::text, 'null'), ', ' order by sequencename) from pg_sequences where schemaname = 'public' and sequencename in (select s from seqs)), '')
  union all select 93, 'INFO | владелец функций склада: ' || coalesce((select string_agg(distinct pg_get_userbyid(p.proowner), ',') from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid), '—')
         || '; service_role выполняет внутренние функции: ' || case when exists (select 1 from pg_roles where rolname = 'service_role')
                then coalesce((select count(*)::text from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid where not f.client and has_function_privilege('service_role', p.oid, 'execute')), '0') || ' из 10 (как в миграциях 01–16)'
                else 'роли service_role нет' end
  union all select 99, 'ИТОГ: ' || case when count(*) filter (where ok is not true) = 0 then 'PASS — все ' || count(*) || ' обязательных проверок миграции 19 пройдены'
                                        else 'FAIL — не прошло ' || count(*) filter (where ok is not true) || ' из ' || count(*) || ' обязательных проверок' end from checks
) x order by ord;
