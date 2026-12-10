-- =====================================================================
-- POST-CHECK миграции 20 (закупки и приёмка) — ТОЛЬКО для состояния «применены миграции 19 и 20; 21–22 ещё НЕ применялись».
-- Только чтение: один SELECT; ничего не создаёт, не меняет и не удаляет, не вызывает функции склада и не трогает последовательности.
-- Данные таблиц читаются через query_to_xml (отсутствие таблицы даёт строку FAIL, а не ошибку скрипта).
-- Результат: «OK», «FAIL» (с пояснением), «INFO» (справка, на итог не влияет) и последняя строка «ИТОГ: PASS …» или «ИТОГ: FAIL …».
-- PASS — только если ВСЕ обязательные проверки прошли (проверка, вернувшая NULL, считается FAIL). Любой FAIL — остановиться.
-- ВАЖНО: после миграций 21–22 этот файл НЕ используйте (проверка «объектов 21–22 ещё нет» даст FAIL, изменятся числа функций, триггеров и индексов) — для полного состояния есть deploy/19_22_postcheck.sql.
-- Файл НЕ ЗАПУСКАЛСЯ автором (запуск SQL не разрешён); его текст проверяют статические тесты tests/test_warehouse_static.py — это проверка текста, а не работы в PostgreSQL.
-- =====================================================================
with
tabs(t) as (values
    ('stock_receipts'),
    ('stock_receipt_lines'),
    ('stock_price_history')),
seqs(s) as (values
    ('stock_receipts_id_seq'),
    ('stock_receipt_lines_id_seq'),
    ('stock_price_history_id_seq')),
fns(sig, nm, secdef, client) as (values
    ('public._receipt_guard()', '_receipt_guard', false, false),
    ('public._receipt_lines_guard()', '_receipt_lines_guard', false, false),
    ('public._receipt_norm_lines(jsonb)', '_receipt_norm_lines', true, false),
    ('public._receipt_set_lines(bigint,jsonb)', '_receipt_set_lines', true, false),
    ('public._apply_receipt_price(bigint,numeric,bigint)', '_apply_receipt_price', true, false),
    ('public._recalc_purchase_price(bigint,bigint,boolean)', '_recalc_purchase_price', true, false),
    ('public.admin_create_receipt(uuid,bigint,text,date,text,jsonb)', 'admin_create_receipt', true, true),
    ('public.admin_update_receipt_draft(bigint,bigint,text,date,text,jsonb)', 'admin_update_receipt_draft', true, true),
    ('public.admin_confirm_receipt(bigint)', 'admin_confirm_receipt', true, true),
    ('public.admin_cancel_receipt(bigint,text)', 'admin_cancel_receipt', true, true),
    ('public.admin_set_purchase_price(bigint,numeric,text)', 'admin_set_purchase_price', true, true),
    ('public.admin_receipt_get(bigint)', 'admin_receipt_get', true, true),
    ('public.admin_receipts_list(bigint,text,date,date,integer)', 'admin_receipts_list', true, true),
    ('public.stock_price_history_list(bigint,integer)', 'stock_price_history_list', true, true),
    ('public.supplier_summary(bigint)', 'supplier_summary', true, true)),
cols(t, c, typ, nn, ident, dflt) as (values
    ('stock_receipts', 'id', 'bigint', true, 'a', ''),
    ('stock_receipts', 'client_request_id', 'uuid', true, '', ''),
    ('stock_receipts', 'request_hash', 'text', true, '', ''),
    ('stock_receipts', 'supplier_id', 'bigint', true, '', ''),
    ('stock_receipts', 'doc_number', 'text', false, '', ''),
    ('stock_receipts', 'doc_date', 'date', true, '', 'CURRENT_DATE'),
    ('stock_receipts', 'comment', 'text', true, '', '''''::text'),
    ('stock_receipts', 'status', 'text', true, '', '''draft''::text'),
    ('stock_receipts', 'total', 'numeric(14,2)', true, '', '0'),
    ('stock_receipts', 'created_by', 'uuid', false, '', ''),
    ('stock_receipts', 'created_at', 'timestamp with time zone', true, '', 'now()'),
    ('stock_receipts', 'confirmed_by', 'uuid', false, '', ''),
    ('stock_receipts', 'confirmed_at', 'timestamp with time zone', false, '', ''),
    ('stock_receipts', 'cancelled_by', 'uuid', false, '', ''),
    ('stock_receipts', 'cancelled_at', 'timestamp with time zone', false, '', ''),
    ('stock_receipts', 'cancel_reason', 'text', false, '', ''),
    ('stock_receipt_lines', 'id', 'bigint', true, 'a', ''),
    ('stock_receipt_lines', 'receipt_id', 'bigint', true, '', ''),
    ('stock_receipt_lines', 'product_id', 'bigint', true, '', ''),
    ('stock_receipt_lines', 'qty', 'numeric(18,6)', true, '', ''),
    ('stock_receipt_lines', 'unit', 'text', true, '', ''),
    ('stock_receipt_lines', 'unit_price', 'numeric(14,4)', true, '', ''),
    ('stock_receipt_lines', 'line_total', 'numeric(14,2)', true, '', ''),
    ('stock_receipt_lines', 'qty_storage', 'numeric(18,6)', true, '', ''),
    ('stock_receipt_lines', 'price_storage', 'numeric(18,8)', true, '', ''),
    ('stock_price_history', 'id', 'bigint', true, 'a', ''),
    ('stock_price_history', 'product_id', 'bigint', true, '', ''),
    ('stock_price_history', 'price', 'numeric(18,8)', false, '', ''),
    ('stock_price_history', 'source', 'text', true, '', ''),
    ('stock_price_history', 'receipt_id', 'bigint', false, '', ''),
    ('stock_price_history', 'reason', 'text', false, '', ''),
    ('stock_price_history', 'set_by', 'uuid', false, '', ''),
    ('stock_price_history', 'set_at', 'timestamp with time zone', true, '', 'now()')),
fks(t, c, ref, del, upd) as (values
    ('stock_receipts', 'supplier_id', 'suppliers', 'r', 'a'),
    ('stock_receipt_lines', 'receipt_id', 'stock_receipts', 'r', 'a'),
    ('stock_receipt_lines', 'product_id', 'stock_products', 'r', 'a'),
    ('stock_receipt_lines', 'unit', 'stock_units', 'r', 'r'),
    ('stock_price_history', 'product_id', 'stock_products', 'r', 'a')),
chk_cols(t, c) as (values
    ('stock_receipts', 'doc_number'),
    ('stock_receipts', 'comment'),
    ('stock_receipts', 'status'),
    ('stock_receipts', 'total'),
    ('stock_receipts', 'cancel_reason'),
    ('stock_receipt_lines', 'qty'),
    ('stock_receipt_lines', 'unit_price'),
    ('stock_receipt_lines', 'line_total'),
    ('stock_receipt_lines', 'qty_storage'),
    ('stock_receipt_lines', 'price_storage'),
    ('stock_price_history', 'price'),
    ('stock_price_history', 'source'),
    ('stock_price_history', 'reason')),
idx(name, t, uniq, partial) as (values
    ('stock_receipts_supplier_idx', 'stock_receipts', false, false),
    ('stock_receipts_status_idx', 'stock_receipts', false, false),
    ('stock_receipt_lines_product_idx', 'stock_receipt_lines', false, false),
    ('stock_price_history_product_idx', 'stock_price_history', false, false),
    ('stock_receipts_client_request_id_key', 'stock_receipts', true, false),
    ('stock_receipt_lines_receipt_id_product_id_key', 'stock_receipt_lines', true, false)),
trg(t, name, fn, typ) as (values
    ('stock_receipts', 'stock_receipts_a_guard', '_receipt_guard', 27),
    ('stock_receipt_lines', 'stock_receipt_lines_a_guard', '_receipt_lines_guard', 31),
    ('stock_price_history', 'stock_price_history_a_no_change', '_append_only', 27),
    ('stock_price_history', 'stock_price_history_a_no_truncate', '_append_only', 34)),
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
tr19(name) as (values
    ('stock_products_b_touch'),
    ('suppliers_b_touch'),
    ('stock_units_a_no_change'),
    ('stock_units_a_no_truncate'),
    ('stock_movements_a_no_change'),
    ('stock_movements_a_no_truncate'),
    ('stock_products_a_unit_guard')),
later(kind, name) as (values
    ('table', 'recipe_lines'),
    ('table', 'order_stock_ops'),
    ('table', 'stock_counts'),
    ('table', 'stock_count_lines'),
    ('func', '_cooking_mark_guard'),
    ('func', '_count_guard'),
    ('func', '_count_lines_guard'),
    ('func', '_need'),
    ('func', '_order_items_lock_guard'),
    ('func', '_order_pairs'),
    ('func', '_order_source_guard'),
    ('func', '_recipe_state'),
    ('func', '_require_staff'),
    ('func', '_stock_apply_sale'),
    ('func', '_stock_cancel_before_cooking'),
    ('func', '_trg_order_items_stock'),
    ('func', '_trg_order_void_stock'),
    ('func', '_trg_station_cooking_mark'),
    ('func', '_web_station_guard'),
    ('func', 'admin_cancel_count'),
    ('func', 'admin_confirm_count'),
    ('func', 'admin_count_get'),
    ('func', 'admin_counts_list'),
    ('func', 'admin_create_count'),
    ('func', 'admin_get_recipe'),
    ('func', 'admin_recipe_cost'),
    ('func', 'admin_set_count_line'),
    ('func', 'admin_set_recipe'),
    ('func', 'admin_stock_adjust'),
    ('func', 'order_stock_info'),
    ('func', 'stock_check_items'),
    ('func', 'stock_return_selected'),
    ('func', 'stock_write_off'),
    ('trigger', 'order_items_a_lock_ins'),
    ('trigger', 'order_items_a_lock_upd'),
    ('trigger', 'order_items_b_stock'),
    ('trigger', 'order_stations_a_cooking_mark'),
    ('trigger', 'order_stations_a_web_guard'),
    ('trigger', 'orders_a_guard_cooking_mark'),
    ('trigger', 'orders_a_guard_source'),
    ('trigger', 'orders_b_void_stock'),
    ('trigger', 'recipe_lines_b_touch'),
    ('trigger', 'stock_count_lines_a_guard'),
    ('trigger', 'stock_counts_a_guard'),
    ('index', 'recipe_lines_product_idx'),
    ('index', 'stock_count_lines_product_idx'),
    ('index', 'stock_movements_count_once_idx')),
checks(ord, chk, ok, detail) as (
  select 1, 'таблицы миграции 20 созданы (3)',
         (select count(*) from tabs where to_regclass('public.' || t) is not null) = 3,
         coalesce((select string_agg(t, ',') from tabs where to_regclass('public.' || t) is null), '')
  union all select 2, 'последовательности созданы (3)',
         (select count(*) from seqs s join pg_class c on c.oid = to_regclass('public.' || s.s)::oid and c.relkind = 'S') = 3,
         coalesce((select string_agg(s, ',') from seqs where to_regclass('public.' || s) is null), '')
  union all select 3, 'столбцы: имена, типы, NOT NULL, identity (33) и нет лишних столбцов',
         (select count(*) from cols x join pg_attribute a on a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c and a.attnum > 0 and not a.attisdropped
                 and format_type(a.atttypid, a.atttypmod) = x.typ and a.attnotnull = x.nn and a.attidentity::text = x.ident) = 33
         and (select count(*) from pg_attribute a where a.attnum > 0 and not a.attisdropped and a.attrelid in (select to_regclass('public.' || t)::oid from tabs)) = 33,
         coalesce((select string_agg(x.t || '.' || x.c, ',') from cols x where not exists (select 1 from pg_attribute a where a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c and a.attnum > 0
                 and not a.attisdropped and format_type(a.atttypid, a.atttypmod) = x.typ and a.attnotnull = x.nn and a.attidentity::text = x.ident)), '')
  union all select 4, 'значения по умолчанию столбцов (doc_date, comment, status, total, created_at, set_at)',
         (select count(*) from cols x join pg_attribute a on a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c and a.attnum > 0
                 left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
                 where coalesce(pg_get_expr(d.adbin, d.adrelid), '') = x.dflt) = 33, ''
  union all select 5, 'первичные ключи на всех 3 таблицах',
         (select count(*) from pg_constraint c where c.contype = 'p' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs)) = 3, ''
  union all select 6, 'внешние ключи: ровно 5, с ожидаемыми действиями ON DELETE / ON UPDATE',
         (select count(*) from fks x join pg_constraint c on c.contype = 'f' and c.conrelid = to_regclass('public.' || x.t)::oid and c.confrelid = to_regclass('public.' || x.ref)::oid
                 and c.confdeltype::text = x.del and c.confupdtype::text = x.upd
                 join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1] and a.attname = x.c) = 5
         and (select count(*) from pg_constraint c where c.contype = 'f' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs)) = 5, ''
  union all select 7, 'UNIQUE: client_request_id у накладных и (receipt_id, product_id) у строк',
         (select count(*) from pg_constraint c where c.contype = 'u' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs)) = 2
         and exists (select 1 from pg_constraint c where c.contype = 'u' and c.conrelid = to_regclass('public.stock_receipts')::oid and pg_get_constraintdef(c.oid) like 'UNIQUE (client_request_id)%')
         and exists (select 1 from pg_constraint c where c.contype = 'u' and c.conrelid = to_regclass('public.stock_receipt_lines')::oid and pg_get_constraintdef(c.oid) like 'UNIQUE (receipt_id, product_id)%'), ''
  union all select 8, 'CHECK-ограничения: на каждом из 13 столбцов, два именованных (state, null_chk) и всего 15 (6 + 5 + 4)',
         (select count(*) from chk_cols x join pg_attribute a on a.attrelid = to_regclass('public.' || x.t)::oid and a.attname = x.c
                 where exists (select 1 from pg_constraint c where c.contype = 'c' and c.conrelid = a.attrelid and c.conkey = array[a.attnum])) = 13
         and (select count(*) from pg_constraint c where c.contype = 'c' and c.conname in ('stock_receipts_state', 'stock_price_history_null_chk')
                 and c.conrelid in (to_regclass('public.stock_receipts')::oid, to_regclass('public.stock_price_history')::oid)) = 2
         and (select count(*) from pg_constraint c where c.contype = 'c' and c.conrelid in (select to_regclass('public.' || t)::oid from tabs)) = 15, ''
  union all select 9, 'индексы: 6 ожидаемых (в том числе 2 уникальных), 3 первичных, всего 9; на stock_movements добавлены 2 уникальных частичных (всего 7)',
         (select count(*) from idx x join pg_class i on i.relname = x.name and i.relnamespace = 'public'::regnamespace join pg_index p on p.indexrelid = i.oid
                 and p.indrelid = to_regclass('public.' || x.t)::oid and p.indisunique = x.uniq and (p.indpred is not null) = x.partial) = 6
         and (select count(*) from pg_index p where p.indisprimary and p.indrelid in (select to_regclass('public.' || t)::oid from tabs)) = 3
         and (select count(*) from pg_index p where p.indrelid in (select to_regclass('public.' || t)::oid from tabs)) = 9
         and (select count(*) from pg_index p join pg_class i on i.oid = p.indexrelid where p.indrelid = to_regclass('public.stock_movements')::oid and p.indisunique and p.indpred is not null
                 and i.relname in ('stock_movements_receipt_once_idx', 'stock_movements_receipt_cancel_once_idx')) = 2
         and (select count(*) from pg_index p where p.indrelid = to_regclass('public.stock_movements')::oid) = 7, ''
  union all select 10, 'определения индексов двойного движения: (ref_id, product_id) при kind = receipt / receipt_cancel',
         exists (select 1 from pg_indexes where schemaname = 'public' and indexname = 'stock_movements_receipt_once_idx' and indexdef like '%(ref_id, product_id)%' and indexdef like '%''receipt''%')
         and exists (select 1 from pg_indexes where schemaname = 'public' and indexname = 'stock_movements_receipt_cancel_once_idx' and indexdef like '%(ref_id, product_id)%' and indexdef like '%''receipt_cancel''%'), ''
  union all select 11, 'RLS включён на всех 3 таблицах',
         (select count(*) from tabs join pg_class c on c.oid = to_regclass('public.' || t)::oid where c.relrowsecurity) = 3, ''
  union all select 12, 'политик на таблицах миграции 20 нет',
         (select count(*) from pg_policies where schemaname = 'public' and tablename in (select t from tabs)) = 0, ''
  union all select 13, 'таблицы: нет прав у PUBLIC, anon и authenticated (в том числе на столбцы)',
         not exists (select 1 from tabs where case when to_regclass('public.' || t) is null then false else
                       has_table_privilege('anon', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger')
                    or has_table_privilege('authenticated', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger')
                    or has_any_column_privilege('anon', 'public.' || t, 'select,insert,update,references')
                    or has_any_column_privilege('authenticated', 'public.' || t, 'select,insert,update,references')
                    or exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a where c.oid = to_regclass('public.' || t)::oid and a.grantee = 0) end), ''
  union all select 14, 'последовательности: нет прав у PUBLIC, anon и authenticated',
         not exists (select 1 from seqs where case when to_regclass('public.' || s) is null then false else
                       has_sequence_privilege('anon', 'public.' || s, 'usage,select,update')
                    or has_sequence_privilege('authenticated', 'public.' || s, 'usage,select,update')
                    or exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('S', c.relowner))) a where c.oid = to_regclass('public.' || s)::oid and a.grantee = 0) end), ''
  union all select 15, 'все 15 функций миграции 20 существуют с точными сигнатурами',
         (select count(*) from fns where to_regprocedure(sig) is not null) = 15,
         coalesce((select string_agg(nm, ',') from fns where to_regprocedure(sig) is null), '')
  union all select 16, 'имён функций миграции 20 ровно 15 (нет перегрузок)',
         (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and proname in (select nm from fns)) = 15, ''
  union all select 17, 'SECURITY DEFINER: 13 функций определяют права владельца, 2 охранных триггерных — нет (как задумано)',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid where p.prosecdef = f.secdef) = 15, ''
  union all select 18, 'search_path пуст у всех 15 функций',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                 where exists (select 1 from unnest(coalesce(p.proconfig, '{}'::text[])) cfg where cfg in ('search_path=""', 'search_path='))) = 15, ''
  union all select 19, 'EXECUTE: PUBLIC и anon — нет ни у одной; authenticated — только у 9 клиентских функций',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid) = 15
         and not exists (select 1 from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                          where exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0)
                             or has_function_privilege('anon', p.oid, 'execute')
                             or has_function_privilege('authenticated', p.oid, 'execute') <> f.client), ''
  union all select 20, 'все 9 клиентских функций вызывают _require_admin()',
         (select count(*) from fns f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid where f.client and p.prosrc like '%public._require_admin()%') = 9, ''
  union all select 21, 'ключевая логика: подтверждение и отмена блокируют документ и товары (FOR UPDATE) и проводят через _stock_post; создание защищено ключом и датой',
         (select count(*) from pg_proc p where p.oid = to_regprocedure('public.admin_confirm_receipt(bigint)')::oid and p.prosrc ilike '%for update%' and p.prosrc like '%_stock_post%'
                 and p.prosrc like '%RECEIPT_STALE%' and p.prosrc like '%PRODUCT_INACTIVE%' and p.prosrc like '%SUPPLIER_INACTIVE%') = 1
         and (select count(*) from pg_proc p where p.oid = to_regprocedure('public.admin_cancel_receipt(bigint,text)')::oid and p.prosrc ilike '%for update%' and p.prosrc like '%receipt_cancel%'
                 and p.prosrc like '%RECEIPT_CANNOT_CANCEL%' and p.prosrc like '%_recalc_purchase_price%') = 1
         and (select count(*) from pg_proc p where p.oid = to_regprocedure('public.admin_create_receipt(uuid,bigint,text,date,text,jsonb)')::oid and p.prosrc like '%IDEMPOTENCY_KEY_REUSED%'
                 and p.prosrc like '%INVALID_DOC_DATE%' and p.prosrc like '%request_hash%') = 1, ''
  union all select 22, 'триггеры: 4 ожидаемых (таблица, имя, функция, тип, включён) и всего 4 на таблицах миграции 20',
         (select count(*) from trg x join pg_trigger t on t.tgrelid = to_regclass('public.' || x.t)::oid and t.tgname = x.name and not t.tgisinternal and t.tgenabled = 'O' and t.tgtype = x.typ
                 join pg_proc p on p.oid = t.tgfoid and p.proname = x.fn and p.pronamespace = 'public'::regnamespace) = 4
         and (select count(*) from pg_trigger t where not t.tgisinternal and t.tgrelid in (select to_regclass('public.' || t)::oid from tabs)) = 4, ''
  union all select 23, 'H1: охрана смены единицы заменена (min_stock, цена, история цен, прежние проверки), одна перегрузка, права закрыты, триггер включён',
         (select count(*) from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = '_product_unit_guard') = 1
         and (select count(*) from pg_proc p where p.oid = to_regprocedure('public._product_unit_guard()')::oid and p.prosecdef
                 and p.prosrc like '%UNIT_LOCKED%' and p.prosrc like '%UNIT_IN_USE%' and p.prosrc like '%old.min_stock > 0%' and p.prosrc like '%old.purchase_price is not null%'
                 and p.prosrc like '%stock_price_history%' and p.prosrc like '%recipe_lines%' and p.prosrc like '%stock_receipt_lines%' and p.prosrc like '%stock_count_lines%'
                 and exists (select 1 from unnest(coalesce(p.proconfig, '{}'::text[])) cfg where cfg in ('search_path=""', 'search_path='))
                 and not exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0)
                 and not has_function_privilege('anon', p.oid, 'execute') and not has_function_privilege('authenticated', p.oid, 'execute')) = 1
         and exists (select 1 from pg_trigger t where t.tgname = 'stock_products_a_unit_guard' and t.tgrelid = to_regclass('public.stock_products')::oid and t.tgenabled = 'O' and t.tgtype = 19
                      and pg_get_triggerdef(t.oid) like '%UPDATE OF unit%' and pg_get_triggerdef(t.oid) like '%WHEN%'), ''
  union all select 24, 'зависимость от миграции 19: 6 таблиц, 22 функции с прежними сигнатурами, 7 триггеров, 5 единиц; права 19 не изменились',
         (select count(*) from (values ('stock_units'), ('stock_categories'), ('stock_products'), ('suppliers'), ('supplier_contacts'), ('stock_movements')) v(t) where to_regclass('public.' || t) is not null) = 6
         and (select count(*) from f19 where to_regprocedure(sig) is not null) = 22
         and (select count(*) from tr19 x join pg_trigger t on t.tgname = x.name and not t.tgisinternal and t.tgenabled = 'O') = 7
         and not exists (select 1 from f19 f join pg_proc p on p.oid = to_regprocedure(f.sig)::oid
                          where exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0)
                             or has_function_privilege('anon', p.oid, 'execute')
                             or has_function_privilege('authenticated', p.oid, 'execute') <> f.client)
         and (select count(*) from pg_proc p where p.oid = to_regprocedure('public._stock_post(bigint,numeric,text,bigint,bigint,uuid,text,numeric,text)')::oid and p.prosrc ilike '%for update%') = 1
         and case when to_regclass('public.stock_units') is null then false
                  else (xpath('/row/v/text()', query_to_xml('select coalesce(string_agg(code || '':'' || dimension || '':'' || trim_scale(to_base)::text || '':'' || sort::text, '','' order by sort), '''') as v from public.stock_units', false, true, '')))[1]::text
                       = 'кг:mass:1000:1,г:mass:1:2,л:volume:1000:3,мл:volume:1:4,шт.:count:1:5' end, ''
  union all select 25, 'после чистого применения таблицы миграции 20 пусты',
         case when (select count(*) from tabs where to_regclass('public.' || t) is not null) = 3
              then (xpath('/row/v/text()', query_to_xml('select (select count(*) from public.stock_receipts) + (select count(*) from public.stock_receipt_lines) + (select count(*) from public.stock_price_history) as v', false, true, '')))[1]::text = '0'
              else false end, ''
  union all select 26, 'итоговые числа: функций public 129 (92 + 22 + 15), таблиц public 28, authenticated EXECUTE 83, anon 2, PUBLIC 0',
         (select count(*) from pg_proc where pronamespace = 'public'::regnamespace) = 129
         and (select count(*) from pg_tables where schemaname = 'public') = 28
         and (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and has_function_privilege('authenticated', oid, 'execute')) = 83
         and (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and has_function_privilege('anon', oid, 'execute')) = 2
         and not exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where p.pronamespace = 'public'::regnamespace and a.grantee = 0), ''
  union all select 27, 'стадия: объектов миграций 21–22 ещё нет (таблицы, столбцы orders, функции, триггеры, индексы)',
         not exists (select 1 from later where kind = 'table' and to_regclass('public.' || name) is not null)
         and not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name in ('source', 'cooking_started_at'))
         and not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname in (select name from later where kind = 'func'))
         and not exists (select 1 from pg_trigger where not tgisinternal and tgname in (select name from later where kind = 'trigger'))
         and not exists (select 1 from pg_class where relnamespace = 'public'::regnamespace and relname in (select name from later where kind = 'index')), ''
  union all select 28, 'нет неожиданных объектов со именами закупок (отношения и функции)',
         not exists (select 1 from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p', 'v', 'm', 'S', 'f', 'i') and c.relname ~ '^(stock_receipt|stock_price|stock_movements_receipt)'
                       and c.relname not in ('stock_receipts', 'stock_receipt_lines', 'stock_price_history', 'stock_receipts_id_seq', 'stock_receipt_lines_id_seq', 'stock_price_history_id_seq', 'stock_receipts_supplier_idx', 'stock_receipts_status_idx', 'stock_receipt_lines_product_idx', 'stock_price_history_product_idx', 'stock_receipts_client_request_id_key', 'stock_receipt_lines_receipt_id_product_id_key', 'stock_movements_receipt_once_idx', 'stock_movements_receipt_cancel_once_idx', 'stock_receipts_pkey', 'stock_receipt_lines_pkey', 'stock_price_history_pkey'))
         and not exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname ~ '^(_receipt_|_apply_receipt|_recalc_purchase|admin_.*receipt|admin_set_purchase|stock_price_history_list|supplier_summary)' and p.proname not in (select nm from fns)), ''
  union all select 29, 'в PostgreSQL есть trim_scale (нужна функциям 20–22)', to_regprocedure('pg_catalog.trim_scale(numeric)') is not null, ''
)
select result from (
  select ord, case when ok is true then 'OK  ' else 'FAIL' end || ' | ' || chk || case when coalesce(detail, '') <> '' then ' | ' || detail else '' end as result from checks
  union all select 91, 'INFO | база: ' || current_database() || '; пользователь: ' || current_user || '; порт сервера: ' || current_setting('port') || '; PostgreSQL ' || current_setting('server_version')
         || '; кодировка: ' || (select pg_encoding_to_char(encoding) from pg_database where datname = current_database())
         || '; подключение: ' || case when inet_server_addr() is null then 'unix-сокет (какой именно — проверьте снаружи)' else 'TCP' end
  union all select 92, 'INFO | последние значения последовательностей (null — не использовались): '
         || coalesce((select string_agg(sequencename || '=' || coalesce(last_value::text, 'null'), ', ' order by sequencename) from pg_sequences where schemaname = 'public' and sequencename in (select s from seqs)), '')
  union all select 99, 'ИТОГ: ' || case when count(*) filter (where ok is not true) = 0 then 'PASS — все ' || count(*) || ' обязательных проверок миграции 20 пройдены'
                                        else 'FAIL — не прошло ' || count(*) filter (where ok is not true) || ' из ' || count(*) || ' обязательных проверок' end from checks
) x order by ord;
