-- =====================================================================
-- ПРОВЕРКА ПОСЛЕ миграций 19–22 (склад). ТОЛЬКО ЧТЕНИЕ: один SELECT, ничего не создаёт, не меняет и не вызывает функций приложения. Права — по каталогу PostgreSQL.
-- status: OK — норма; FAIL — проблема. Последняя строка — итог. Таблицы склада должны быть пусты, пока владелец не внёс данные: INFO-строки показывают состояние.
-- =====================================================================
with
tabs(t) as (values ('stock_units'), ('stock_categories'), ('stock_products'), ('suppliers'), ('supplier_contacts'), ('stock_movements'), ('stock_receipts'), ('stock_receipt_lines'),
                   ('stock_price_history'), ('recipe_lines'), ('order_stock_ops'), ('stock_counts'), ('stock_count_lines')),
seqs(s) as (values ('stock_categories_id_seq'), ('stock_products_id_seq'), ('suppliers_id_seq'), ('supplier_contacts_id_seq'), ('stock_movements_id_seq'), ('stock_receipts_id_seq'),
                   ('stock_receipt_lines_id_seq'), ('stock_price_history_id_seq'), ('stock_counts_id_seq')),
internal_fn(n) as (values ('_unit_norm'), ('_unit_factor'), ('_unit_convert'), ('_scale_ok'), ('convert_qty'), ('_append_only'), ('_stock_post'), ('_op_replay'), ('_product_unit_guard'), ('_json_num'),
                          ('_receipt_guard'), ('_receipt_lines_guard'), ('_receipt_norm_lines'), ('_receipt_set_lines'),
                          ('_apply_receipt_price'), ('_recalc_purchase_price'), ('_require_staff'), ('_recipe_state'), ('_need'), ('_order_pairs'), ('_stock_apply_sale'), ('_stock_cancel_before_cooking'),
                          ('_trg_order_items_stock'), ('_trg_order_void_stock'), ('_trg_station_cooking_mark'), ('_cooking_mark_guard'), ('_order_items_lock_guard'), ('_web_station_guard'), ('_order_source_guard'),
                          ('_count_guard'), ('_count_lines_guard')),
client_fn(n) as (values ('admin_add_unit'), ('admin_list_units'), ('admin_save_stock_category'), ('admin_list_stock_categories'), ('admin_save_stock_product'), ('stock_products_list'),
                        ('stock_product_history'), ('stock_ledger_check'), ('admin_save_supplier'), ('admin_list_suppliers'), ('admin_save_supplier_contact'), ('admin_delete_supplier_contact'),
                        ('admin_create_receipt'), ('admin_update_receipt_draft'), ('admin_confirm_receipt'), ('admin_cancel_receipt'), ('admin_set_purchase_price'), ('admin_receipt_get'),
                        ('admin_receipts_list'), ('stock_price_history_list'), ('supplier_summary'), ('stock_check_items'), ('order_stock_info'), ('admin_set_recipe'), ('admin_get_recipe'),
                        ('admin_recipe_cost'), ('stock_return_selected'), ('stock_write_off'), ('admin_create_count'), ('admin_set_count_line'), ('admin_confirm_count'), ('admin_cancel_count'),
                        ('admin_stock_adjust'), ('admin_count_get'), ('admin_counts_list')),
checks as (
  select 1 as ord, 'таблицы склада созданы (13)' as chk, (select count(*) from tabs where to_regclass('public.' || t) is not null) = 13 as ok, '' as detail
  union all select 2, 'RLS включён на всех таблицах склада', (select count(*) from tabs join pg_class c on c.oid = to_regclass('public.' || t) where c.relrowsecurity) = 13, ''
  union all select 3, 'политик на таблицах склада нет', (select count(*) from pg_policies where schemaname = 'public' and tablename in (select t from tabs)) = 0, ''
  union all select 4, 'нет прав у anon, authenticated и PUBLIC на таблицах склада',
         not exists (select 1 from tabs where has_table_privilege('anon', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger')
                                           or has_table_privilege('authenticated', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger')
                                           or exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a where c.oid = to_regclass('public.' || t) and a.grantee = 0)), ''
  union all select 5, 'нет прав на последовательности склада у клиентов',
         not exists (select 1 from seqs where has_sequence_privilege('anon', 'public.' || s, 'usage,select,update') or has_sequence_privilege('authenticated', 'public.' || s, 'usage,select,update')
                                           or exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('S', c.relowner))) a where c.oid = to_regclass('public.' || s) and a.grantee = 0)), ''
  union all select 6, 'все 66 функций склада созданы', (select count(*) from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname in (select n from internal_fn union select n from client_fn)) = 31 + 35, ''
  union all select 7, 'у функций склада search_path пуст',
         (select count(*) from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname in (select n from internal_fn union select n from client_fn)
                and exists (select 1 from unnest(coalesce(p.proconfig, '{}')) cfg where cfg in ('search_path=""', 'search_path='))) = 31 + 35, ''
  union all select 8, 'клиентские функции — SECURITY DEFINER', not exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname in (select n from client_fn) and not p.prosecdef), ''
  union all select 9, 'внутренние функции недоступны anon, authenticated, PUBLIC',
         not exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname in (select n from internal_fn)
                       and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('authenticated', p.oid, 'execute')
                            or exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0))), ''
  union all select 10, 'клиентские функции: authenticated — да; anon и PUBLIC — нет',
         not exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname in (select n from client_fn)
                       and (has_function_privilege('anon', p.oid, 'execute') or not has_function_privilege('authenticated', p.oid, 'execute')
                            or exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0))), ''
  union all select 11, 'anon выполняет только employee_login_email и public_menu',
         (select string_agg(p.proname, ',' order by p.proname) from pg_proc p where p.pronamespace = 'public'::regnamespace and has_function_privilege('anon', p.oid, 'execute')) = 'employee_login_email,public_menu', ''
  union all select 12, 'ни одна функция public не доступна PUBLIC', not exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where p.pronamespace = 'public'::regnamespace and a.grantee = 0), ''
  union all select 13, 'функций, доступных authenticated: 62 (до склада) + 35', (select count(*) from pg_proc p where p.pronamespace = 'public'::regnamespace and has_function_privilege('authenticated', p.oid, 'execute')) = 62 + 35, ''
  union all select 14, 'защитные триггеры на месте и включены',
         (select count(*) from pg_trigger where tgname in ('stock_movements_a_no_change', 'stock_movements_a_no_truncate', 'stock_price_history_a_no_change', 'stock_price_history_a_no_truncate', 'stock_receipts_a_guard',
                 'stock_receipt_lines_a_guard', 'stock_count_lines_a_guard', 'stock_counts_a_guard', 'order_items_b_stock', 'orders_b_void_stock', 'orders_a_guard_cooking_mark', 'order_stations_a_cooking_mark',
                 'stock_units_a_no_change', 'stock_units_a_no_truncate', 'stock_products_a_unit_guard', 'order_items_a_lock_ins', 'order_items_a_lock_upd', 'order_stations_a_web_guard', 'orders_a_guard_source')
                and tgenabled = 'O') = 19, ''
  union all select 15, 'orders: добавлены только source и cooking_started_at',
         (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name in ('source', 'cooking_started_at')) = 2
         and (select column_default from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name = 'source') like '''pos''%', ''
  union all select 16, 'place_order и void_order не содержат вызовов склада (не менялись)', not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname in ('place_order', 'void_order') and prosrc like '%stock_%'), ''
  union all select 17, 'справочник единиц (кг, г, л, мл, шт.) на месте', (select count(*) from public.stock_units where code in ('кг', 'г', 'л', 'мл', 'шт.')) = 5, ''
  union all select 18, 'журнал склада сходится с остатками (расхождений нет)',
         not exists (select 1 from public.stock_products p where p.stock <> coalesce((select sum(m.delta) from public.stock_movements m where m.product_id = p.id), 0)), ''
  union all select 19, 'нет отрицательных остатков', not exists (select 1 from public.stock_products where stock < 0), ''
  union all select 20, 'денежные и количественные столбцы склада — numeric',
         not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name in ('stock_products', 'stock_movements', 'stock_receipts', 'stock_receipt_lines', 'stock_price_history', 'recipe_lines', 'stock_count_lines')
                      and column_name in ('stock', 'delta', 'balance_after', 'qty', 'qty_storage', 'unit_price', 'price_storage', 'line_total', 'total', 'price', 'purchase_price', 'unit_cost', 'min_stock', 'actual', 'expected_at_entry')
                      and data_type <> 'numeric'), ''
)
select result from (
  select ord, case when ok then 'OK  ' else 'FAIL' end || ' | ' || chk || case when detail <> '' then ' | ' || detail else '' end as result from checks
  union all select 90, 'INFO | данные склада (товаров / движений / накладных / инвентаризаций): ' || (select count(*) from public.stock_products) || ' / ' || (select count(*) from public.stock_movements) || ' / '
                       || (select count(*) from public.stock_receipts) || ' / ' || (select count(*) from public.stock_counts)
  union all select 99, 'ИТОГ: ' || case when count(*) filter (where not ok) = 0 then 'все проверки post-check пройдены (' || count(*) || ')' else 'ПРОБЛЕМ: ' || count(*) filter (where not ok) end from checks
) x order by ord;
