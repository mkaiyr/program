-- =====================================================================
-- ПРЕДВАРИТЕЛЬНАЯ проверка перед миграцией 21 (рецептуры и списание при продаже): состояние «применены 01–16, 18, 19 и 20; миграции 21–22 ещё НЕ применялись».
-- Только чтение: один SELECT; ничего не создаёт, не меняет и не удаляет, не вызывает функции склада и не трогает последовательности.
-- status: OK — можно продолжать; STOP — не применять, пока не исправлено; INFO — запишите для сравнения «до / после»; EXTERNAL — проверка, которую SQL достоверно выполнить не может
--   (PID, порт, каталог сокета, отсутствие TCP): оператор делает её командой из строки. Статус EXTERNAL на итог не влияет, но без неё применять нельзя.
-- ВАЖНО: SQL видит только настройки сервера и свойства ТЕКУЩЕГО соединения; то, что соединение идёт не по TCP, НЕ доказывает, что это нужный Unix-сокет и нужный кластер.
-- Не используйте этот файл до миграции 20 (для неё — deploy/20_precheck.sql) и после миграции 21 (он потребует отсутствия объектов 21).
-- Итог: последняя строка «ИТОГ: …»; «можно применять» только при отсутствии строк STOP. Файл НЕ ЗАПУСКАЛСЯ автором; его текст проверяют статические тесты (не работу в PostgreSQL).
-- =====================================================================
with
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
checks(ord, status, chk, detail) as (
  select 1, 'INFO', 'окружение: база / пользователь / порт / PostgreSQL', current_database() || ' / ' || current_user || ' / ' || current_setting('port') || ' / ' || current_setting('server_version')
  union all select 2, 'INFO', 'кодировка / LC_COLLATE / LC_CTYPE / владелец базы', (select pg_encoding_to_char(encoding) || ' / ' || datcollate || ' / ' || datctype || ' / ' || pg_get_userbyid(datdba) from pg_database where datname = current_database())
  union all select 3, 'INFO', 'настройки сервера: listen_addresses / unix_socket_directories / data_directory', '[' || coalesce((select setting from pg_settings where name = 'listen_addresses'), '') || '] / ' || coalesce((select setting from pg_settings where name = 'unix_socket_directories'), '') || ' / ' || coalesce((select setting from pg_settings where name = 'data_directory'), '')
  union all select 4, 'INFO', 'тип этого соединения', case when inet_server_addr() is null then 'unix-сокет (SQL не показывает, КАКОЙ сокет и тот ли кластер — см. строки EXTERNAL)' else 'TCP — для изолированной базы не ожидается' end
  union all select 5, case when current_setting('server_version_num')::int >= 130000 and to_regprocedure('pg_catalog.trim_scale(numeric)') is not null then 'OK' else 'STOP' end, 'версия PostgreSQL не ниже 13 и есть trim_scale', current_setting('server_version')
  union all select 6, case when (select pg_encoding_to_char(encoding) from pg_database where datname = current_database()) = 'UTF8' then 'OK' else 'STOP' end, 'кодировка базы UTF8', ''
  union all select 7, case when lower('КГ') = 'кг' and lower('ШТ.') = 'шт.' then 'OK' else 'STOP' end, 'lower() работает для кириллицы (нормализация единиц измерения)', ''
  union all select 8, case when coalesce((select rolsuper from pg_roles where rolname = current_user), false) or (exists (select 1 from pg_class c where c.oid = to_regclass('public.orders')::oid and pg_get_userbyid(c.relowner) = current_user)
                              and exists (select 1 from pg_class c where c.oid = to_regclass('public.order_items')::oid and pg_get_userbyid(c.relowner) = current_user)
                              and exists (select 1 from pg_class c where c.oid = to_regclass('public.order_stations')::oid and pg_get_userbyid(c.relowner) = current_user)) then 'OK' else 'STOP' end,
         'пользователь — суперпользователь или владелец orders, order_items и order_stations (миграция 21 меняет orders и вешает триггеры)', current_user
  union all select 9, case when (select count(*) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid() and backend_type = 'client backend') = 0 then 'OK' else 'STOP' end, 'других подключений к этой базе нет', (select count(*)::text from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid() and backend_type = 'client backend')
  union all select 10, case when to_regprocedure('public._json_text(jsonb,text,integer)') is not null and to_regprocedure('public._json_int(jsonb,text,integer,integer)') is not null and to_regprocedure('public._json_bool(jsonb,text)') is not null
                              and to_regprocedure('public._require_admin()') is not null and to_regprocedure('public._touch_updated_at()') is not null and to_regprocedure('public.is_active_admin()') is not null
                              and to_regprocedure('public.is_active_staff()') is not null and to_regprocedure('auth.uid()') is not null and to_regclass('public.profiles') is not null then 'OK' else 'STOP' end,
         'зависимости миграции 18 и профили: точные сигнатуры (_json_*, _require_admin, _touch_updated_at, is_active_*, auth.uid), таблица profiles', ''
  union all select 11, case when to_regprocedure('public.place_order(uuid,jsonb,numeric)') is not null and to_regprocedure('public.void_order(bigint,text)') is not null
                              and to_regprocedure('public.set_station_status(bigint,text,text)') is not null and to_regprocedure('public.admin_force_order_ready(bigint)') is not null
                              and to_regprocedure('public._refresh_order_status(bigint)') is not null and to_regclass('public.order_stations') is not null and to_regclass('public.menu_items') is not null then 'OK' else 'STOP' end,
         'зависимости жизненного цикла заказа (08, 11): place_order, void_order, set_station_status, admin_force_order_ready, станции, меню', ''
  union all select 12, case when (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name in ('deleted_at', 'voided_at', 'status', 'cashier_id', 'client_request_id')) = 5
                              and to_regclass('public.order_items') is not null and (select count(*) from pg_proc where oid = to_regprocedure('public.place_order(uuid,jsonb,numeric)')::oid and prosrc not like '%stock%') = 1 then 'OK' else 'STOP' end,
         'столбцы orders (deleted_at, voided_at, status, cashier_id, client_request_id) на месте; place_order — прежний (без вызовов склада)', ''
  union all select 13, case when (select count(*) from f19 where to_regprocedure(sig) is not null) = 22 and (select count(*) from f20 where to_regprocedure(sig) is not null) = 15 then 'OK' else 'STOP' end,
         'миграции 19 и 20: все 22 + 15 функций с точными сигнатурами', coalesce((select string_agg(nm, ',') from (select nm, sig from f19 union all select nm, sig from f20) z where to_regprocedure(sig) is null), '')
  union all select 14, case when (select count(*) from (values ('stock_units'), ('stock_categories'), ('stock_products'), ('suppliers'), ('supplier_contacts'), ('stock_movements'), ('stock_receipts'), ('stock_receipt_lines'), ('stock_price_history')) v(t) where to_regclass('public.' || t) is not null) = 9
                              and (select count(*) from tr19 x join pg_trigger t on t.tgname = x.name and not t.tgisinternal and t.tgenabled = 'O') = 11 then 'OK' else 'STOP' end,
         'миграции 19 и 20: 9 таблиц и 11 триггеров включены', ''
  union all select 15, case when case when to_regclass('public.stock_units') is null then false
                                      else (xpath('/row/v/text()', query_to_xml('select coalesce(string_agg(code || '':'' || dimension || '':'' || trim_scale(to_base)::text || '':'' || sort::text, '','' order by sort), '''') as v from public.stock_units', false, true, '')))[1]::text = 'кг:mass:1000:1,г:mass:1:2,л:volume:1000:3,мл:volume:1:4,шт.:count:1:5' end then 'OK' else 'STOP' end,
         'миграция 19: справочник единиц — ровно 5 стандартных', ''
  union all select 16, case when (select count(*) from pg_proc p where p.oid = to_regprocedure('public._product_unit_guard()')::oid and p.prosrc like '%stock_price_history%' and p.prosrc like '%old.min_stock > 0%') = 1 then 'OK' else 'STOP' end,
         'охрана единицы — версия миграции 20 (min_stock, цена, история цен)', ''
  union all select 17, case when not exists (select 1 from pg_class where relnamespace = 'public'::regnamespace and relname in ('recipe_lines', 'order_stock_ops', 'recipe_lines_product_idx', 'recipe_lines_pkey', 'order_stock_ops_pkey')) then 'OK' else 'STOP' end,
         'объектов миграции 21 нет: таблицы, индекс, первичные ключи', coalesce((select string_agg(relname::text, ',') from pg_class where relnamespace = 'public'::regnamespace and relname in ('recipe_lines', 'order_stock_ops', 'recipe_lines_product_idx', 'recipe_lines_pkey', 'order_stock_ops_pkey')), '')
  union all select 18, case when not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name in ('source', 'cooking_started_at')) then 'OK' else 'STOP' end,
         'в orders ещё нет source и cooking_started_at', ''
  union all select 19, case when not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname in ('_require_staff', '_recipe_state', '_need', '_order_pairs', '_stock_apply_sale', '_stock_cancel_before_cooking', '_trg_order_items_stock', '_trg_order_void_stock', '_trg_station_cooking_mark', '_cooking_mark_guard', '_order_items_lock_guard', '_web_station_guard', '_order_source_guard', 'stock_check_items', 'order_stock_info', 'admin_set_recipe', 'admin_get_recipe', 'admin_recipe_cost', 'stock_return_selected', 'stock_write_off')) then 'OK' else 'STOP' end,
         'имён функций миграции 21 нет ни в одной сигнатуре (все 20)', coalesce((select string_agg(distinct proname::text, ',') from pg_proc where pronamespace = 'public'::regnamespace and proname in ('_require_staff', '_recipe_state', '_need', '_order_pairs', '_stock_apply_sale', '_stock_cancel_before_cooking', '_trg_order_items_stock', '_trg_order_void_stock', '_trg_station_cooking_mark', '_cooking_mark_guard', '_order_items_lock_guard', '_web_station_guard', '_order_source_guard', 'stock_check_items', 'order_stock_info', 'admin_set_recipe', 'admin_get_recipe', 'admin_recipe_cost', 'stock_return_selected', 'stock_write_off')), '')
  union all select 20, case when not exists (select 1 from pg_trigger where not tgisinternal and tgname in ('recipe_lines_b_touch', 'order_items_b_stock', 'orders_b_void_stock', 'order_stations_a_cooking_mark', 'orders_a_guard_cooking_mark', 'order_items_a_lock_ins', 'order_items_a_lock_upd', 'orders_a_guard_source', 'order_stations_a_web_guard')) then 'OK' else 'STOP' end, 'триггеров миграции 21 нет (9)', ''
  union all select 21, case when not exists (select 1 from pg_class c where c.relnamespace = 'public'::regnamespace and c.relname ~ '^(recipe_|order_stock_)') then 'OK' else 'STOP' end, 'нет отношений с именами рецептур и учёта заказов (recipe_…, order_stock_…)', ''
  union all select 22, case when not exists (select 1 from later where kind = 'table' and to_regclass('public.' || name) is not null)
                              and not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname in (select name from later where kind = 'func'))
                              and not exists (select 1 from pg_trigger where not tgisinternal and tgname in (select name from later where kind = 'trigger'))
                              and not exists (select 1 from pg_class where relnamespace = 'public'::regnamespace and relname in (select name from later where kind = 'index')) then 'OK' else 'STOP' end,
         'объектов миграции 22 нет (порядок применения: 19 → 20 → 21 → 22); миграции 23–25 в репозитории ещё не написаны', ''
  union all select 23, case when (select count(*) from pg_proc where pronamespace = 'public'::regnamespace) = 129
                              and (select count(*) from pg_tables where schemaname = 'public') = 28
                              and (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and has_function_privilege('authenticated', oid, 'execute')) = 83
                              and (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and has_function_privilege('anon', oid, 'execute')) = 2
                              and not exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where p.pronamespace = 'public'::regnamespace and a.grantee = 0) then 'OK' else 'STOP' end,
         'состояние после 20: функций public 129 (92 + 22 + 15), таблиц 28, authenticated EXECUTE 83 (62 + 12 + 9), anon 2, PUBLIC 0',
         (select count(*) from pg_proc where pronamespace = 'public'::regnamespace) || ' / ' || (select count(*) from pg_tables where schemaname = 'public')
  union all select 24, case when case when to_regclass('public.stock_products') is not null and to_regclass('public.menu_items') is not null and to_regclass('public.menu_categories') is not null
                                      then (xpath('/row/v/text()', query_to_xml('select (select count(*) from public.stock_products where lower(name) in (''булочка'', ''мясо'', ''сыр'') or lower(name) like ''м21-%'') + (select count(*) from public.menu_items where lower(name) in (''бургер'', ''кола'') or lower(name) like ''м21-%'') + (select count(*) from public.menu_categories where name = ''СКЛАД-ТЕСТ'') as v', false, true, '')))[1]::text = '0'
                                      else false end then 'OK' else 'STOP' end,
         'для SQL-теста 21 нет товаров «Булочка», «Мясо», «Сыр», «М21-…», блюд «Бургер», «Кола», «М21-…» и категории «СКЛАД-ТЕСТ» (иначе тест упрётся в уникальность названий)', ''
  union all select 25, case when not exists (select 1 from auth.users where id::text in ('00000000-0000-4000-8000-0000000000a1', '00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-0000000000d1', '00000000-0000-4000-8000-0000000000e1', '00000000-0000-4000-8000-0000000000f1')) then 'OK' else 'STOP' end,
         'для SQL-теста нет пользователей с фиксированными идентификаторами тестовых ролей', ''
  union all select 26, 'INFO', 'данные до миграции 21 (заказов / блюд / товаров / движений)',
         case when to_regclass('public.orders') is not null and to_regclass('public.menu_items') is not null and to_regclass('public.stock_products') is not null and to_regclass('public.stock_movements') is not null
              then (xpath('/row/v/text()', query_to_xml('select (select count(*) from public.orders) || '' / '' || (select count(*) from public.menu_items) || '' / '' || (select count(*) from public.stock_products) || '' / '' || (select count(*) from public.stock_movements) as v', false, true, '')))[1]::text
              else 'таблиц нет' end
  union all select 27, 'INFO', 'последние значения последовательностей склада (после тестов 19 и 20 они продвинуты — это нормально)',
         coalesce((select string_agg(sequencename || '=' || coalesce(last_value::text, 'null'), ', ' order by sequencename) from pg_sequences where schemaname = 'public' and sequencename ~ '^(stock_|supplier)'), '')
  union all select 30, 'EXTERNAL', 'состояние 19 и 20: выполнить deploy/20_postcheck.sql — ожидается «ИТОГ: PASS»', ''
  union all select 31, 'EXTERNAL', 'PID, порт, каталог сокета: cat ~/cashier_catalog_dev_pg/data/postmaster.pid (строки: PID, каталог данных, порт 54323, каталог сокета …/run)', ''
  union all select 32, 'EXTERNAL', 'аргументы процесса: ps -o pid,command -p <PID> — должны быть -p 54323, listen_addresses= (пусто) и unix_socket_directories=…/cashier_catalog_dev_pg/run', ''
  union all select 33, 'EXTERNAL', 'нет TCP/UDP у процесса: lsof -nP -p <PID> | grep -cE ''TCP|UDP'' — ожидается 0; отсутствие TCP НЕ доказывает нужный сокет, сверяйте и пункт выше', ''
  union all select 34, 'EXTERNAL', 'подключение только с явными -h ~/cashier_catalog_dev_pg/run -p 54323 (не по умолчанию; 5432 и 54322 — защищённые)', ''
  union all select 35, 'EXTERNAL', 'резервная копия базы (pg_dump -Fc) создана и проверена pg_restore --list; контрольные суммы файлов миграций и проверок сверены с манифестом', ''
)
select result from (
  select ord, status || ' | ' || chk || case when coalesce(detail, '') <> '' then ' | ' || detail else '' end as result from checks
  union all select 0, 'INFO | назначение: проверка состояния перед миграцией 21 (после 19 и 20, до 21–22); она не доказывает готовность миграции 21 сама по себе'
  union all select 1000, 'ИТОГ: ' || case when count(*) filter (where status = 'STOP') = 0 then 'можно применять миграцию 21 (на тестовой базе); строки EXTERNAL выполнить вручную' else 'STOP: ' || count(*) filter (where status = 'STOP') end from checks
) x order by ord;
