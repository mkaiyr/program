-- =====================================================================
-- ПРЕДВАРИТЕЛЬНАЯ проверка перед миграцией 20 (закупки и приёмка): состояние «применены 01–16, 18 и 19; миграции 20–22 ещё НЕ применялись».
-- Только чтение: один SELECT; ничего не создаёт, не меняет и не удаляет, не вызывает функции склада и не трогает последовательности.
-- status: OK — можно продолжать; STOP — не применять, пока не исправлено; INFO — запишите для сравнения «до / после»; EXTERNAL — проверка, которую SQL достоверно выполнить не может
--   (PID, порт, каталог сокета, отсутствие TCP): оператор делает её командой из строки. Статус EXTERNAL на итог не влияет, но без неё применять нельзя.
-- ВАЖНО: SQL видит только настройки сервера и свойства ТЕКУЩЕГО соединения; то, что соединение идёт не по TCP, НЕ доказывает, что это нужный Unix-сокет и нужный кластер.
-- Не используйте этот файл до миграции 19 (для неё — deploy/19_22_precheck.sql) и после миграции 20 (он потребует отсутствия объектов 20).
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
checks(ord, status, chk, detail) as (
  select 1, 'INFO', 'окружение: база / пользователь / порт / PostgreSQL', current_database() || ' / ' || current_user || ' / ' || current_setting('port') || ' / ' || current_setting('server_version')
  union all select 2, 'INFO', 'кодировка / LC_COLLATE / LC_CTYPE / владелец базы', (select pg_encoding_to_char(encoding) || ' / ' || datcollate || ' / ' || datctype || ' / ' || pg_get_userbyid(datdba) from pg_database where datname = current_database())
  union all select 3, 'INFO', 'настройки сервера: listen_addresses / unix_socket_directories / data_directory', '[' || coalesce((select setting from pg_settings where name = 'listen_addresses'), '') || '] / ' || coalesce((select setting from pg_settings where name = 'unix_socket_directories'), '') || ' / ' || coalesce((select setting from pg_settings where name = 'data_directory'), '')
  union all select 4, 'INFO', 'тип этого соединения', case when inet_server_addr() is null then 'unix-сокет (SQL не показывает, КАКОЙ сокет и тот ли кластер — см. строки EXTERNAL)' else 'TCP — для изолированной базы не ожидается' end
  union all select 5, case when current_setting('server_version_num')::int >= 130000 and to_regprocedure('pg_catalog.trim_scale(numeric)') is not null then 'OK' else 'STOP' end, 'версия PostgreSQL не ниже 13 и есть trim_scale (используется в 20–22)', current_setting('server_version')
  union all select 6, case when (select pg_encoding_to_char(encoding) from pg_database where datname = current_database()) = 'UTF8' then 'OK' else 'STOP' end, 'кодировка базы UTF8', ''
  union all select 7, case when lower('КГ') = 'кг' and lower('ШТ.') = 'шт.' then 'OK' else 'STOP' end, 'lower() работает для кириллицы (нормализация единиц измерения)', ''
  union all select 8, case when coalesce((select rolsuper from pg_roles where rolname = current_user), false) or exists (select 1 from pg_class c where c.oid = to_regclass('public.stock_products')::oid and pg_get_userbyid(c.relowner) = current_user) then 'OK' else 'STOP' end,
         'пользователь — суперпользователь или владелец stock_products (миграция 20 заменяет функцию 19 и вешается на её таблицы)', current_user
  union all select 9, case when (select count(*) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid() and backend_type = 'client backend') = 0 then 'OK' else 'STOP' end, 'других подключений к этой базе нет', (select count(*)::text from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid() and backend_type = 'client backend')
  union all select 10, case when to_regprocedure('public._json_text(jsonb,text,integer)') is not null and to_regprocedure('public._json_int(jsonb,text,integer,integer)') is not null and to_regprocedure('public._json_bool(jsonb,text)') is not null
                              and to_regprocedure('public._require_admin()') is not null and to_regprocedure('public._touch_updated_at()') is not null and to_regprocedure('public.is_active_admin()') is not null
                              and to_regprocedure('public.is_active_staff()') is not null and to_regprocedure('auth.uid()') is not null and to_regclass('public.profiles') is not null then 'OK' else 'STOP' end,
         'зависимости миграции 18 и профили: точные сигнатуры (_json_*, _require_admin, _touch_updated_at, is_active_*, auth.uid), таблица profiles', ''
  union all select 11, case when (select count(*) from (values ('stock_units'), ('stock_categories'), ('stock_products'), ('suppliers'), ('supplier_contacts'), ('stock_movements')) v(t) where to_regclass('public.' || t) is not null) = 6 then 'OK' else 'STOP' end, 'миграция 19: все 6 таблиц на месте', ''
  union all select 12, case when (select count(*) from f19 where to_regprocedure(sig) is not null) = 22 then 'OK' else 'STOP' end, 'миграция 19: все 22 функции с точными сигнатурами',
         coalesce((select string_agg(nm, ',') from f19 where to_regprocedure(sig) is null), '')
  union all select 13, case when (select count(*) from tr19 x join pg_trigger t on t.tgname = x.name and not t.tgisinternal and t.tgenabled = 'O') = 7 then 'OK' else 'STOP' end, 'миграция 19: все 7 триггеров включены', ''
  union all select 14, case when case when to_regclass('public.stock_units') is null then false
                                      else (xpath('/row/v/text()', query_to_xml('select coalesce(string_agg(code || '':'' || dimension || '':'' || trim_scale(to_base)::text || '':'' || sort::text, '','' order by sort), '''') as v from public.stock_units', false, true, '')))[1]::text = 'кг:mass:1000:1,г:mass:1:2,л:volume:1000:3,мл:volume:1:4,шт.:count:1:5' end then 'OK' else 'STOP' end,
         'миграция 19: справочник единиц — ровно 5 стандартных', ''
  union all select 15, case when (select count(*) from pg_class c where c.relrowsecurity and c.oid in (select to_regclass('public.' || t)::oid from (values ('stock_units'), ('stock_categories'), ('stock_products'), ('suppliers'), ('supplier_contacts'), ('stock_movements')) v(t))) = 6
                              and (select count(*) from pg_proc p where p.oid = to_regprocedure('public._stock_post(bigint,numeric,text,bigint,bigint,uuid,text,numeric,text)')::oid and p.prosrc ilike '%for update%') = 1 then 'OK' else 'STOP' end,
         'миграция 19: RLS на 6 таблицах, _stock_post блокирует товар (FOR UPDATE)', ''
  union all select 16, case when (select count(*) from pg_proc p where p.oid = to_regprocedure('public._product_unit_guard()')::oid and p.prosrc not like '%stock_price_history%') = 1 then 'OK' else 'STOP' end,
         'охрана единицы — ещё версия миграции 19 (в ней нет stock_price_history; иначе миграция 20 уже применена)', ''
  union all select 17, case when not exists (select 1 from pg_class where relnamespace = 'public'::regnamespace and relname in ('stock_receipts', 'stock_receipt_lines', 'stock_price_history', 'stock_receipts_id_seq', 'stock_receipt_lines_id_seq', 'stock_price_history_id_seq', 'stock_receipts_supplier_idx', 'stock_receipts_status_idx', 'stock_receipt_lines_product_idx', 'stock_price_history_product_idx', 'stock_receipts_client_request_id_key', 'stock_receipt_lines_receipt_id_product_id_key', 'stock_movements_receipt_once_idx', 'stock_movements_receipt_cancel_once_idx', 'stock_receipts_pkey', 'stock_receipt_lines_pkey', 'stock_price_history_pkey', 'stock_receipts_client_request_id_key')) then 'OK' else 'STOP' end,
         'объектов миграции 20 нет: таблицы, последовательности, индексы, имена ограничений', coalesce((select string_agg(relname::text, ',') from pg_class where relnamespace = 'public'::regnamespace and relname in ('stock_receipts', 'stock_receipt_lines', 'stock_price_history', 'stock_receipts_id_seq', 'stock_receipt_lines_id_seq', 'stock_price_history_id_seq', 'stock_receipts_supplier_idx', 'stock_receipts_status_idx', 'stock_receipt_lines_product_idx', 'stock_price_history_product_idx', 'stock_receipts_client_request_id_key', 'stock_receipt_lines_receipt_id_product_id_key', 'stock_movements_receipt_once_idx', 'stock_movements_receipt_cancel_once_idx', 'stock_receipts_pkey', 'stock_receipt_lines_pkey', 'stock_price_history_pkey')), '')
  union all select 18, case when not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname in ('_receipt_guard', '_receipt_lines_guard', '_receipt_norm_lines', '_receipt_set_lines', '_apply_receipt_price', '_recalc_purchase_price', 'admin_create_receipt', 'admin_update_receipt_draft', 'admin_confirm_receipt', 'admin_cancel_receipt', 'admin_set_purchase_price', 'admin_receipt_get', 'admin_receipts_list', 'stock_price_history_list', 'supplier_summary')) then 'OK' else 'STOP' end,
         'имён функций миграции 20 нет ни в одной сигнатуре (все 15)', coalesce((select string_agg(distinct proname::text, ',') from pg_proc where pronamespace = 'public'::regnamespace and proname in ('_receipt_guard', '_receipt_lines_guard', '_receipt_norm_lines', '_receipt_set_lines', '_apply_receipt_price', '_recalc_purchase_price', 'admin_create_receipt', 'admin_update_receipt_draft', 'admin_confirm_receipt', 'admin_cancel_receipt', 'admin_set_purchase_price', 'admin_receipt_get', 'admin_receipts_list', 'stock_price_history_list', 'supplier_summary')), '')
  union all select 19, case when not exists (select 1 from pg_trigger where not tgisinternal and tgname in ('stock_receipts_a_guard', 'stock_receipt_lines_a_guard', 'stock_price_history_a_no_change', 'stock_price_history_a_no_truncate')) then 'OK' else 'STOP' end, 'триггеров миграции 20 нет (4)', ''
  union all select 20, case when not exists (select 1 from pg_constraint where conname in ('stock_receipts_state', 'stock_price_history_null_chk')) then 'OK' else 'STOP' end, 'нет ограничений с именами миграции 20 (stock_receipts_state, stock_price_history_null_chk)', ''
  union all select 21, case when not exists (select 1 from pg_class c where c.relnamespace = 'public'::regnamespace and c.relname ~ '^(stock_receipt|stock_price|stock_movements_receipt)') then 'OK' else 'STOP' end, 'нет отношений с именами закупок (stock_receipt…, stock_price…, stock_movements_receipt…)', ''
  union all select 22, case when not exists (select 1 from later where kind = 'table' and to_regclass('public.' || name) is not null)
                              and not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name in ('source', 'cooking_started_at'))
                              and not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname in (select name from later where kind = 'func'))
                              and not exists (select 1 from pg_trigger where not tgisinternal and tgname in (select name from later where kind = 'trigger'))
                              and not exists (select 1 from pg_class where relnamespace = 'public'::regnamespace and relname in (select name from later where kind = 'index')) then 'OK' else 'STOP' end,
         'объектов миграций 21–22 нет (порядок применения: 19 → 20 → 21 → 22)', ''
  union all select 23, case when (select count(*) from pg_proc where pronamespace = 'public'::regnamespace) = 114
                              and (select count(*) from pg_tables where schemaname = 'public') = 25
                              and (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and has_function_privilege('authenticated', oid, 'execute')) = 74
                              and (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and has_function_privilege('anon', oid, 'execute')) = 2
                              and not exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where p.pronamespace = 'public'::regnamespace and a.grantee = 0) then 'OK' else 'STOP' end,
         'состояние после 19: функций public 114 (92 + 22), таблиц 25, authenticated EXECUTE 74 (62 + 12), anon 2, PUBLIC 0',
         (select count(*) from pg_proc where pronamespace = 'public'::regnamespace) || ' / ' || (select count(*) from pg_tables where schemaname = 'public')
  union all select 24, case when case when to_regclass('public.stock_products') is not null and to_regclass('public.suppliers') is not null
                                      then (xpath('/row/v/text()', query_to_xml('select (select count(*) from public.stock_products where lower(name) in (''мясо'', ''сыр'') or lower(name) like ''h1-%'') + (select count(*) from public.suppliers where lower(name) = ''поставщик а'') as v', false, true, '')))[1]::text = '0'
                                      else false end then 'OK' else 'STOP' end,
         'для SQL-теста 20 нет товаров «Мясо», «Сыр», «H1-…» и поставщика «Поставщик А» (иначе тест упрётся в уникальность названий)', ''
  union all select 25, 'INFO', 'данные склада до миграции 20 (товаров / поставщиков / движений / категорий)',
         case when to_regclass('public.stock_products') is not null and to_regclass('public.suppliers') is not null and to_regclass('public.stock_movements') is not null and to_regclass('public.stock_categories') is not null
              then (xpath('/row/v/text()', query_to_xml('select (select count(*) from public.stock_products) || '' / '' || (select count(*) from public.suppliers) || '' / '' || (select count(*) from public.stock_movements) || '' / '' || (select count(*) from public.stock_categories) as v', false, true, '')))[1]::text
              else 'таблиц склада нет' end
  union all select 26, 'INFO', 'последние значения последовательностей склада 19 (после тестов 19 они продвинуты — это нормально)',
         coalesce((select string_agg(sequencename || '=' || coalesce(last_value::text, 'null'), ', ' order by sequencename) from pg_sequences where schemaname = 'public' and sequencename ~ '^(stock_|supplier)'), '')
  union all select 30, 'EXTERNAL', 'состояние 19: выполнить deploy/19_postcheck.sql — ожидается «ИТОГ: PASS»', ''
  union all select 31, 'EXTERNAL', 'PID, порт, каталог сокета: cat ~/cashier_catalog_dev_pg/data/postmaster.pid (строки: PID, каталог данных, порт 54323, каталог сокета …/run)', ''
  union all select 32, 'EXTERNAL', 'аргументы процесса: ps -o pid,command -p <PID> — должны быть -p 54323, listen_addresses= (пусто) и unix_socket_directories=…/cashier_catalog_dev_pg/run', ''
  union all select 33, 'EXTERNAL', 'нет TCP/UDP у процесса: lsof -nP -p <PID> | grep -cE ''TCP|UDP'' — ожидается 0; отсутствие TCP НЕ доказывает нужный сокет, сверяйте и пункт выше', ''
  union all select 34, 'EXTERNAL', 'подключение только с явными -h ~/cashier_catalog_dev_pg/run -p 54323 (не по умолчанию; 5432 и 54322 — защищённые)', ''
  union all select 35, 'EXTERNAL', 'резервная копия базы (pg_dump -Fc) создана и проверена pg_restore --list; контрольные суммы файлов миграций и проверок сверены с манифестом', ''
)
select result from (
  select ord, status || ' | ' || chk || case when coalesce(detail, '') <> '' then ' | ' || detail else '' end as result from checks
  union all select 0, 'INFO | назначение: проверка состояния перед миграцией 20 (после 19, до 20–22); она не доказывает готовность миграции 20 сама по себе'
  union all select 1000, 'ИТОГ: ' || case when count(*) filter (where status = 'STOP') = 0 then 'можно применять миграцию 20 (на тестовой базе); строки EXTERNAL выполнить вручную' else 'STOP: ' || count(*) filter (where status = 'STOP') end from checks
) x order by ord;
