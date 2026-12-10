-- =====================================================================
-- Проверка матрицы прав склада (миграции 19–22) по КАТАЛОГУ PostgreSQL и реальными вызовами под ролями: PUBLIC, anon, authenticated (cashier, kitchen, bar, admin, неактивный admin).
-- НИЧЕГО НЕ СОХРАНЯЕТ: одна транзакция, в конце rollback. Только ТЕСТОВАЯ база с миграциями 01–16 и 18–22. Успех: последняя строка 'ВСЯ МАТРИЦА ПРАВ СКЛАДА ПРОЙДЕНА'.
-- Политика service_role: как в 01–16 не отзывается (платформенный контур, ключ только на сервере) — здесь только фиксируется в NOTICE.
-- =====================================================================
\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned
begin;
\ir warehouse/helpers.sql

do $t$
declare
  t text; f record; n integer; v text;
  v_tables text[] := array['stock_units', 'stock_categories', 'stock_products', 'suppliers', 'supplier_contacts', 'stock_movements', 'stock_receipts', 'stock_receipt_lines',
                           'stock_price_history', 'recipe_lines', 'order_stock_ops', 'stock_counts', 'stock_count_lines'];
  v_seq text[] := array['stock_categories_id_seq', 'stock_products_id_seq', 'suppliers_id_seq', 'supplier_contacts_id_seq', 'stock_movements_id_seq', 'stock_receipts_id_seq',
                        'stock_receipt_lines_id_seq', 'stock_price_history_id_seq', 'stock_counts_id_seq'];
  v_internal text[] := array['_unit_norm', '_unit_factor', '_unit_convert', '_scale_ok', 'convert_qty', '_append_only', '_stock_post', '_op_replay', '_product_unit_guard', '_json_num',
                             '_receipt_guard', '_receipt_lines_guard', '_receipt_norm_lines', '_receipt_set_lines',
                             '_apply_receipt_price', '_recalc_purchase_price', '_require_staff', '_recipe_state', '_need', '_order_pairs', '_stock_apply_sale', '_stock_cancel_before_cooking',
                             '_trg_order_items_stock', '_trg_order_void_stock', '_trg_station_cooking_mark', '_cooking_mark_guard', '_order_items_lock_guard', '_web_station_guard', '_order_source_guard',
                             '_count_guard', '_count_lines_guard'];
  v_client text[] := array['admin_add_unit', 'admin_list_units', 'admin_save_stock_category', 'admin_list_stock_categories', 'admin_save_stock_product', 'stock_products_list', 'stock_product_history',
                           'stock_ledger_check', 'admin_save_supplier', 'admin_list_suppliers', 'admin_save_supplier_contact', 'admin_delete_supplier_contact',
                           'admin_create_receipt', 'admin_update_receipt_draft', 'admin_confirm_receipt', 'admin_cancel_receipt', 'admin_set_purchase_price', 'admin_receipt_get',
                           'admin_receipts_list', 'stock_price_history_list', 'supplier_summary',
                           'stock_check_items', 'order_stock_info', 'admin_set_recipe', 'admin_get_recipe', 'admin_recipe_cost', 'stock_return_selected', 'stock_write_off',
                           'admin_create_count', 'admin_set_count_line', 'admin_confirm_count', 'admin_cancel_count', 'admin_stock_adjust', 'admin_count_get', 'admin_counts_list'];
begin
  -- 1. anon выполняет ровно две функции проекта (employee_login_email — прежняя, public_menu — миграция 18); склад для anon закрыт
  select string_agg(p.proname, ',' order by p.proname) into v from pg_proc p where p.pronamespace = 'public'::regnamespace and has_function_privilege('anon', p.oid, 'execute');
  perform pg_temp.ok(v = 'employee_login_email,public_menu', 'anon выполняет только employee_login_email и public_menu, получено: ' || v);
  -- 2. PUBLIC не выполняет ни одной функции проекта
  select count(*) into n from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where p.pronamespace = 'public'::regnamespace and a.grantee = 0;
  perform pg_temp.ok(n = 0, 'PUBLIC не имеет EXECUTE на функции проекта; найдено: ' || n);
  -- 3. число функций authenticated: 62 (до склада) + 35 функций склада = 97
  select count(*) into n from pg_proc p where p.pronamespace = 'public'::regnamespace and has_function_privilege('authenticated', p.oid, 'execute');
  perform pg_temp.ok(n = 62 + cardinality(v_client), 'функций, доступных authenticated: ' || n || ', ожидалось ' || (62 + cardinality(v_client)));
  -- 4. все функции списков существуют; внутренние недоступны клиентам, клиентские — только authenticated
  foreach t in array v_internal loop
    select count(*) into n from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = t;
    perform pg_temp.ok(n = 1, 'внутренняя функция ' || t || ' существует в одном экземпляре');
  end loop;
  for f in select p.oid, p.proname from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = any (v_internal) loop
    perform pg_temp.ok(not has_function_privilege('anon', f.oid, 'execute') and not has_function_privilege('authenticated', f.oid, 'execute'), 'внутренняя ' || f.proname || ' недоступна клиентам');
  end loop;
  foreach t in array v_client loop
    select count(*) into n from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = t and has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('anon', p.oid, 'execute');
    perform pg_temp.ok(n = 1, 'клиентская функция ' || t || ' доступна только authenticated');
  end loop;
  -- 5. все функции склада — SECURITY DEFINER с пустым search_path (кроме чистых помощников и триггерных функций защиты)
  select string_agg(p.proname, ',') into v from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = any (v_client || v_internal)
     and not (exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c in ('search_path=""', 'search_path=')));
  perform pg_temp.ok(v is null, 'у функций склада search_path не пуст: ' || coalesce(v, ''));
  select string_agg(p.proname, ',') into v from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = any (v_client) and not p.prosecdef;
  perform pg_temp.ok(v is null, 'клиентские функции склада не SECURITY DEFINER: ' || coalesce(v, ''));
  -- 6. таблицы и последовательности склада: нет прав у anon, authenticated, PUBLIC; RLS включён, политик нет
  foreach t in array v_tables loop
    perform pg_temp.ok(to_regclass('public.' || t) is not null, 'таблица ' || t || ' существует');
    perform pg_temp.ok(not has_table_privilege('anon', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger'), t || ': права у anon');
    perform pg_temp.ok(not has_table_privilege('authenticated', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger'), t || ': права у authenticated');
    perform pg_temp.ok(not exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a where c.oid = ('public.' || t)::regclass and a.grantee = 0), t || ': права у PUBLIC');
    perform pg_temp.ok((select relrowsecurity from pg_class where oid = ('public.' || t)::regclass), t || ': RLS выключен');
    perform pg_temp.ok(not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t), t || ': есть политики');
    perform pg_temp.denied(pg_temp.anon('select count(*)::text from public.' || t), 'anon читает ' || t);
    perform pg_temp.denied(pg_temp.adm('select count(*)::text from public.' || t), 'authenticated (администратор) читает ' || t || ' напрямую');
    perform pg_temp.denied(pg_temp.cas('insert into public.' || t || ' default values'), 'кассир пишет ' || t);
  end loop;
  foreach t in array v_seq loop
    perform pg_temp.ok(not has_sequence_privilege('anon', 'public.' || t, 'usage,select,update') and not has_sequence_privilege('authenticated', 'public.' || t, 'usage,select,update'), t || ': права у клиентов');
  end loop;
  perform pg_temp.ok(not exists (select 1 from pg_publication_tables where tablename = any (v_tables)), 'таблицы склада не входят в публикацию Realtime');
  -- 7. прежние таблицы: новые столбцы orders (source, cooking_started_at) не расширили прав клиентов
  perform pg_temp.ok(not has_table_privilege('anon', 'public.orders', 'select,insert,update,delete') and not has_table_privilege('authenticated', 'public.orders', 'insert,update,delete,truncate'), 'права на orders не расширены');
  perform pg_temp.ok(has_table_privilege('authenticated', 'public.orders', 'select'), 'authenticated по-прежнему читает orders (под RLS, как в 01–16)');
  -- 8. реальные вызовы: кухня и бар не пользуются складом; неактивный администратор тоже
  foreach t in array array['stock_check_items', 'order_stock_info'] loop
    perform pg_temp.bad(pg_temp.kit(format('select public.%s(%s)::text', t, case t when 'stock_check_items' then '''[{"menu_item_id":1,"quantity":1}]''::jsonb' else '1' end)), 'NOT_ALLOWED', 'кухня: ' || t);
    perform pg_temp.bad(pg_temp.bar(format('select public.%s(%s)::text', t, case t when 'stock_check_items' then '''[{"menu_item_id":1,"quantity":1}]''::jsonb' else '1' end)), 'NOT_ALLOWED', 'бар: ' || t);
    perform pg_temp.bad(pg_temp.ina(format('select public.%s(%s)::text', t, case t when 'stock_check_items' then '''[{"menu_item_id":1,"quantity":1}]''::jsonb' else '1' end)), 'NOT_ALLOWED', 'неактивный админ: ' || t);
    perform pg_temp.denied(pg_temp.anon(format('select public.%s(%s)::text', t, case t when 'stock_check_items' then '''[{"menu_item_id":1,"quantity":1}]''::jsonb' else '1' end)), 'anon: ' || t);
  end loop;
  raise notice 'service_role: EXECUTE на stock_products_list = % (политика 01–16: не отзывается; ключ только на сервере, в браузер и приложение не попадает)', has_function_privilege('service_role', 'public.stock_products_list(boolean)', 'execute');
end $t$;

select 'ВСЯ МАТРИЦА ПРАВ СКЛАДА ПРОЙДЕНА';
rollback;
