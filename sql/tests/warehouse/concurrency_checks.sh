#!/bin/bash
# Проверка КОНКУРЕНТНОСТИ склада двумя настоящими сеансами PostgreSQL. НЕ запускалась автором: требует отдельного разрешения и ОДНОРАЗОВОЙ базы.
#
# ВНИМАНИЕ: сеансы должны видеть данные друг друга, поэтому подготовка ФИКСИРУЕТСЯ в базе, а журнал склада неизменяем (удалить нельзя).
# Запускать только на одноразовой базе (создаёт и удаляет оператор): с миграциями 01–16 и 18–22 и пустыми складом, каталогом и таблицей заказов (сценарий 1 считает ВСЕ строки orders; в копии рабочей базы сначала очистите orders).
#   PSQL_CMD="psql -h <сокет> -p <порт> -U <суперпользователь> -d <одноразовая_база> -X -q -At" CONFIRM_THROWAWAY_DB=yes bash concurrency_checks.sh
# Сценарии 8–9 (после аудита 21): 8) продажа одновременно с заменой рецепта; 9) два непересекающихся рецепта одного блюда. Пропуск: CONC_SKIP=8,9. Сеансы 8–9: ON_ERROR_STOP, тайм-ауты (блокировка 20 с, оператор 60 с), проверка кода возврата, маркеров RESULT/COMMIT_AT и критических сообщений stderr (NOTICE и WARNING сохраняются и выводятся); блокировка подтверждается маркером pg_locks и пробой FOR UPDATE NOWAIT.
# Сценарии: 4) гонка void_order с ручным возвратом (оба порядка); 5) одинаковый ключ возврата из двух сеансов (то же и другое содержимое); 6) две инвентаризации одного товара; 7) смена единицы при сохранении рецепта.
# Сценарии 1–3: 1) два одновременных заказа на остаток, которого хватает только на один; 2) один и тот же заказ (одинаковый идентификатор запроса) из двух сеансов;
#           3) одновременное подтверждение одной приёмки. Успех: последняя строка «КОНКУРЕНТНОСТЬ: ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ».
set -u
[ "${CONFIRM_THROWAWAY_DB:-}" = "yes" ] || { echo "СТОП: нужна переменная CONFIRM_THROWAWAY_DB=yes (скрипт оставляет данные в базе)"; exit 2; }
[ -n "${PSQL_CMD:-}" ] || { echo "СТОП: задайте PSQL_CMD"; exit 2; }
P() { $PSQL_CMD "$@"; }
[ "$(P -c "select count(*) from public.stock_products")" = "0" ] || { echo "СТОП: база не пуста (stock_products)"; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
ADMIN=00000000-0000-4000-8000-0000000000a1; CASH=00000000-0000-4000-8000-0000000000c1
fail() { echo "ПРОВАЛ: $1"; exit 1; }

# ---------- подготовка (от имени владельца базы, прямыми вставками; карта — прямой вставкой, т.к. admin_set_recipe требует пользователя) ----------
P <<SQL || fail "подготовка"
insert into auth.users (id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, confirmation_token, recovery_token, email_change_token_new, email_change)
values ('$ADMIN','authenticated','authenticated','conc-admin@bistro.local',extensions.crypt('x',extensions.gen_salt('bf')),now(),now(),now(),'','','',''),
       ('$CASH','authenticated','authenticated','conc-cashier@bistro.local',extensions.crypt('x',extensions.gen_salt('bf')),now(),now(),now(),'','','','');
insert into public.profiles (id, full_name, role, is_active, employee_code) values ('$ADMIN','Конк Админ','admin',true,'5001'),('$CASH','Конк Кассир','cashier',true,'5002');
insert into public.menu_categories (name) values ('КОНК');
insert into public.stock_products (name, unit) values ('CONC Мясо','кг');
select public._stock_post((select id from public.stock_products where name='CONC Мясо'), 1, 'count', null, null, null, 'начальный остаток', null);
insert into public.menu_items (name, category, price, station) values ('CONC Бургер','КОНК',1000,'kitchen');
insert into public.recipe_lines (menu_item_id, product_id, qty, unit)
  select m.id, p.id, 600, 'г' from public.menu_items m, public.stock_products p where m.name = 'CONC Бургер' and p.name = 'CONC Мясо';
SQL
ITEM=$(P -c "select id from public.menu_items where name='CONC Бургер'"); PID=$(P -c "select id from public.stock_products where name='CONC Мясо'")
[ -n "$ITEM" ] && [ -n "$PID" ] || fail "подготовка не создала блюдо или товар"

# сеанс кассира: оформить заказ и удерживать транзакцию $2 секунд
order_sql() {
  cat <<SQL
begin;
select set_config('request.jwt.claims', json_build_object('sub','$CASH','role','authenticated')::text, true);
set local role authenticated;
select 'RESULT|' || public.place_order('$1'::uuid, '[{"menu_item_id":$ITEM,"quantity":1,"expected_price":1000}]'::jsonb, null)::text;
reset role;
select pg_sleep($2);
commit;
SQL
}
# сеанс администратора: выполнить запрос и удерживать транзакцию $2 секунд
admin_sql() {
  cat <<SQL
begin;
select set_config('request.jwt.claims', json_build_object('sub','$ADMIN','role','authenticated')::text, true);
set local role authenticated;
select 'RESULT|' || ($1)::text;
reset role;
select pg_sleep($2);
commit;
SQL
}

echo "=== 1. Гонка за остаток: мяса 1 кг, на заказ нужно 0.6 кг — два одновременных заказа не могут оба пройти ==="
order_sql 11111111-1111-4111-8111-111111111111 2 | P > "$TMP/a.out" 2> "$TMP/a.err" &
sleep 0.5
order_sql 22222222-2222-4222-8222-222222222222 0 | P > "$TMP/b.out" 2> "$TMP/b.err" &
wait
OK_A=$(grep -c 'RESULT|' "$TMP/a.out"); OK_B=$(grep -c 'RESULT|' "$TMP/b.out"); ERR_B=$(grep -c 'INSUFFICIENT_STOCK' "$TMP/b.err")
STOCK=$(P -c "select stock from public.stock_products where id = $PID")
echo "заказ A успешен: $OK_A; заказ B успешен: $OK_B; у B INSUFFICIENT_STOCK: $ERR_B; остаток мяса: $STOCK (ожидается 0.400000)"
[ "$OK_A" = 1 ] && [ "$OK_B" = 0 ] && [ "$ERR_B" -ge 1 ] && [ "$STOCK" = "0.400000" ] || fail "гонка за остаток"
[ "$(P -c "select count(*) from public.orders")" = "1" ] || fail "создан не один заказ"
echo "OK: второй заказ дождался первого и получил отказ по нехватке; остаток не ушёл ниже нуля"

echo "=== 2. Один и тот же заказ (одинаковый идентификатор запроса) из двух сеансов ==="
P -c "select public._stock_post($PID, 5, 'adjust', null, null, gen_random_uuid(), 'пополнение для проверки', null)" > /dev/null || fail "пополнение"
order_sql 33333333-3333-4333-8333-333333333333 2 | P > "$TMP/c.out" 2> "$TMP/c.err" &
sleep 0.5
order_sql 33333333-3333-4333-8333-333333333333 0 | P > "$TMP/d.out" 2> "$TMP/d.err" &
wait
ORDERS=$(P -c "select count(*) from public.orders where client_request_id = '33333333-3333-4333-8333-333333333333'")
SALES=$(P -c "select count(*) from public.stock_movements m join public.orders o on o.id = m.order_id where o.client_request_id = '33333333-3333-4333-8333-333333333333' and m.kind = 'sale'")
DUP=$(cat "$TMP/c.out" "$TMP/d.out" | grep -c '"duplicate": true')
echo "заказов с этим идентификатором: $ORDERS (ожидается 1); движений продажи: $SALES (ожидается 1); ответов «duplicate»: $DUP (ожидается 1)"
[ "$ORDERS" = 1 ] && [ "$SALES" = 1 ] && [ "$DUP" = 1 ] || fail "повторный запрос из двух сеансов"
echo "OK: заказ создан один раз, списано один раз"

echo "=== 3. Одновременное подтверждение одной приёмки ==="
SUP=$(P -c "insert into public.suppliers (name) values ('CONC Поставщик') returning id")
RID=$(P <<SQL
begin;
select set_config('request.jwt.claims', json_build_object('sub','$ADMIN','role','authenticated')::text, true);
set local role authenticated;
select (public.admin_create_receipt('44444444-4444-4444-8444-444444444444'::uuid, $SUP, null, null, null, jsonb_build_array(jsonb_build_object('product_id',$PID,'qty',2,'unit','кг','unit_price',2500))))->>'receipt_id';
reset role;
commit;
SQL
)
RID=$(echo "$RID" | grep -E '^[0-9]+$' | head -1)
[ -n "$RID" ] || fail "не удалось создать приёмку"
BEFORE=$(P -c "select stock from public.stock_products where id = $PID")
admin_sql "public.admin_confirm_receipt($RID)" 2 | P > "$TMP/e.out" 2> "$TMP/e.err" &
sleep 0.5
admin_sql "public.admin_confirm_receipt($RID)" 0 | P > "$TMP/f.out" 2> "$TMP/f.err" &
wait
AFTER=$(P -c "select stock from public.stock_products where id = $PID")
MOV=$(P -c "select count(*) from public.stock_movements where kind = 'receipt' and ref_id = $RID")
DUP=$(cat "$TMP/e.out" "$TMP/f.out" | grep -c '"duplicate": true')
echo "остаток до: $BEFORE, после: $AFTER (ожидается +2); движений прихода по документу: $MOV (ожидается 1); ответов «duplicate»: $DUP (ожидается 1)"
[ "$MOV" = 1 ] && [ "$DUP" = 1 ] && [ "$(P -c "select $AFTER - $BEFORE")" = "2.000000" ] || fail "одновременное подтверждение приёмки"
echo "OK: приход проведён один раз"

# ---------- вспомогательные сеансы для сценариев 4–7 ----------
# сеанс кассира: выполнить выражение и удерживать транзакцию $2 секунд
cash_sql() {
  cat <<SQL
begin;
select set_config('request.jwt.claims', json_build_object('sub','$CASH','role','authenticated')::text, true);
set local role authenticated;
select 'RESULT|' || ($1)::text;
reset role;
select pg_sleep($2);
commit;
SQL
}
# одиночный вызов от имени администратора с фиксацией; печатает результат (последняя строка вывода)
adm_call() {
  printf "begin;\nselect set_config('request.jwt.claims', json_build_object('sub','$ADMIN','role','authenticated')::text, true);\nset local role authenticated;\nselect (%s)::text;\nreset role;\ncommit;\n" "$1" | P | tail -1
}
place_plain() { order_sql "$1" 0 | P > /dev/null 2>&1; P -c "select id from public.orders where client_request_id = '$1'"; }

echo "=== 4. Гонка автоотмены (void_order) с ручным возвратом: суммарно возвращено не больше списанного, остаток не выше исходного ==="
for MODE in void_first return_first; do
  S_BEFORE=$(P -c "select stock from public.stock_products where id = $PID")
  if [ "$MODE" = void_first ]; then K=aaaaaaaa-0000-4000-8000-000000000001; else K=aaaaaaaa-0000-4000-8000-000000000002; fi
  O=$(place_plain "$K"); [ -n "$O" ] || fail "заказ для сценария 4 не создан"
  RK=bbbbbbbb-0000-4000-8000-00000000000$([ "$MODE" = void_first ] && echo 1 || echo 2)
  RET="public.stock_return_selected($O, '$RK'::uuid, '[{\"product_id\":$PID,\"qty\":0.1}]'::jsonb, 'гонка возврата')"
  if [ "$MODE" = void_first ]; then
    cash_sql "public.void_order($O, 'гонка аннулирования')" 2 | P > "$TMP/v1.out" 2> "$TMP/v1.err" &
    sleep 0.5
    admin_sql "$RET" 0 | P > "$TMP/r1.out" 2> "$TMP/r1.err" &
  else
    admin_sql "$RET" 2 | P > "$TMP/r1.out" 2> "$TMP/r1.err" &
    sleep 0.5
    cash_sql "public.void_order($O, 'гонка аннулирования')" 0 | P > "$TMP/v1.out" 2> "$TMP/v1.err" &
  fi
  wait
  NET=$(P -c "select coalesce(-sum(delta), 0) from public.stock_movements where order_id = $O and product_id = $PID and kind in ('sale', 'cancel', 'return')")
  S_AFTER=$(P -c "select stock from public.stock_products where id = $PID")
  echo "[$MODE] чистое списание по заказу: $NET (ожидается 0.000000); остаток до заказа $S_BEFORE, после $S_AFTER; отказ возврата RETURN_EXCEEDS: $(grep -c RETURN_EXCEEDS "$TMP/r1.err")"
  [ "$NET" = "0.000000" ] && [ "$S_AFTER" = "$S_BEFORE" ] || fail "гонка автоотмены и возврата ($MODE): излишек или недостача"
  [ "$(P -c "select count(*) from public.stock_movements where order_id = $O and kind = 'cancel'")" = 1 ] || fail "автоотмена должна быть записана ровно один раз ($MODE)"
done
echo "OK: при любом порядке итог — возвращено ровно списанное, остаток не превысил исходный"

echo "=== 5. Один и тот же ключ возврата: одинаковое содержимое → один возврат; другое содержимое → IDEMPOTENCY_KEY_REUSED ==="
O=$(place_plain cccccccc-0000-4000-8000-000000000001); [ -n "$O" ] || fail "заказ для сценария 5 не создан"
RK=dddddddd-0000-4000-8000-000000000001
RET="public.stock_return_selected($O, '$RK'::uuid, '[{\"product_id\":$PID,\"qty\":0.05}]'::jsonb, 'повтор ключа')"
admin_sql "$RET" 2 | P > "$TMP/k1.out" 2> "$TMP/k1.err" &
sleep 0.5
admin_sql "$RET" 0 | P > "$TMP/k2.out" 2> "$TMP/k2.err" &
wait
DUP=$(cat "$TMP/k1.out" "$TMP/k2.out" | grep -c '"duplicate": true')
MOV=$(P -c "select count(*) from public.stock_movements where kind = 'return' and op_key = '$RK'")
echo "ответов «duplicate»: $DUP (ожидается 1); движений возврата по ключу: $MOV (ожидается 1)"
[ "$DUP" = 1 ] && [ "$MOV" = 1 ] || fail "одновременный повтор возврата"
RK2=dddddddd-0000-4000-8000-000000000002
admin_sql "public.stock_return_selected($O, '$RK2'::uuid, '[{\"product_id\":$PID,\"qty\":0.05}]'::jsonb, 'повтор ключа')" 2 | P > "$TMP/k3.out" 2> "$TMP/k3.err" &
sleep 0.5
admin_sql "public.stock_return_selected($O, '$RK2'::uuid, '[{\"product_id\":$PID,\"qty\":0.07}]'::jsonb, 'повтор ключа')" 0 | P > "$TMP/k4.out" 2> "$TMP/k4.err" &
wait
REUSED=$(cat "$TMP/k3.err" "$TMP/k4.err" | grep -c IDEMPOTENCY_KEY_REUSED)
MOV2=$(P -c "select count(*) from public.stock_movements where kind = 'return' and op_key = '$RK2'")
echo "ошибок IDEMPOTENCY_KEY_REUSED: $REUSED (ожидается 1); движений по ключу: $MOV2 (ожидается 1)"
[ "$REUSED" = 1 ] && [ "$MOV2" = 1 ] || fail "одновременное использование ключа с другим содержимым"
echo "OK: ключ привязан к содержимому и при одновременных вызовах"

echo "=== 6. Две инвентаризации по одному товару подтверждаются одновременно: вторая отклоняется (COUNT_SUPERSEDED), остаток не удваивается ==="
PID2=$(P -c "insert into public.stock_products (name, unit) values ('CONC Крупа', 'кг') returning id")
P -c "select public._stock_post($PID2, 8, 'count', null, null, null, 'начальный остаток', null)" > /dev/null || fail "начальный остаток крупы"
CA=$(adm_call "(public.admin_create_count('77777777-7777-4777-8777-777777777771'::uuid, 'A'))->>'count_id'")
CB=$(adm_call "(public.admin_create_count('77777777-7777-4777-8777-777777777772'::uuid, 'B'))->>'count_id'")
[ -n "$CA" ] && [ -n "$CB" ] || fail "инвентаризации не созданы"
adm_call "public.admin_set_count_line($CA, $PID2, 10, 'пересчёт A')" > /dev/null
adm_call "public.admin_set_count_line($CB, $PID2, 10, 'пересчёт B')" > /dev/null
admin_sql "public.admin_confirm_count($CA)" 2 | P > "$TMP/c1.out" 2> "$TMP/c1.err" &
sleep 0.5
admin_sql "public.admin_confirm_count($CB)" 0 | P > "$TMP/c2.out" 2> "$TMP/c2.err" &
wait
STK=$(P -c "select stock from public.stock_products where id = $PID2")
NC=$(P -c "select count(*) from public.stock_movements where product_id = $PID2 and kind = 'count' and ref_id in ($CA, $CB)")
SUP=$(cat "$TMP/c1.err" "$TMP/c2.err" | grep -c COUNT_SUPERSEDED)
echo "остаток: $STK (ожидается 10.000000); движений инвентаризации: $NC (ожидается 1); отказов COUNT_SUPERSEDED: $SUP (ожидается 1)"
[ "$STK" = "10.000000" ] && [ "$NC" = 1 ] && [ "$SUP" = 1 ] || fail "две инвентаризации: остаток удвоился или обе отклонены"
echo "OK: расхождение применено один раз"

echo "=== 7. Смена единицы товара одновременно с сохранением рецепта: смена отклоняется (UNIT_IN_USE) ==="
PID3=$(P -c "insert into public.stock_products (name, unit) values ('CONC Соль', 'кг') returning id")
ITEM2=$(P -c "insert into public.menu_items (name, category, price, station) values ('CONC Тест', 'КОНК', 100, 'kitchen') returning id")
admin_sql "public.admin_set_recipe($ITEM2, '[{\"product_id\":$PID3,\"qty\":10,\"unit\":\"г\"}]'::jsonb)" 2 | P > "$TMP/u1.out" 2> "$TMP/u1.err" &
sleep 0.5
admin_sql "public.admin_save_stock_product($PID3, '{\"unit\":\"г\"}'::jsonb)" 0 | P > "$TMP/u2.out" 2> "$TMP/u2.err" &
wait
UNIT=$(P -c "select unit from public.stock_products where id = $PID3")
NL=$(P -c "select count(*) from public.recipe_lines where product_id = $PID3")
INUSE=$(grep -c UNIT_IN_USE "$TMP/u2.err")
echo "единица: $UNIT (ожидается кг); строк рецепта: $NL (ожидается 1); отказов UNIT_IN_USE: $INUSE (ожидается 1)"
[ "$UNIT" = "кг" ] && [ "$NL" = 1 ] && [ "$INUSE" = 1 ] || fail "смена единицы при одновременном сохранении рецепта"
echo "OK: единица не изменилась, рецепт сохранён"

skip() { case ",${CONC_SKIP:-}," in *",$1,"*) echo "ПРОПУЩЕН сценарий $1 (CONC_SKIP)"; return 0;; esac; return 1; }

# ---------- Общие помощники сценариев 8–9 (после аудита): код возврата, маркер результата, stderr, тайм-ауты, подтверждение блокировки ----------
# Сеансы сценариев 8–9 запускаются с ON_ERROR_STOP и тайм-аутами сервера: ожидание блокировки — не более 20 с, оператор — не более 60 с. Взаимная блокировка (deadlock),
# lock timeout и statement timeout дают ошибку в stderr и ненулевой код возврата, то есть ПРОВАЛ, а не ложный успех. Скрипт не ждёт сеансы бесконечно (wait_sessions).
CONC_PGOPTS="-c lock_timeout=20s -c statement_timeout=60s -c idle_in_transaction_session_timeout=120s -c lc_messages=C"      # lc_messages=C: тексты ошибок сервера на английском (шаблоны stderr не зависят от локали)
SESS_PIDS=()
kill_sessions() { local p; if [ ${#SESS_PIDS[@]} -gt 0 ]; then for p in "${SESS_PIDS[@]}"; do pkill -P "$p" 2> /dev/null; kill "$p" 2> /dev/null; done; fi; return 0; }
trap 'kill_sessions; rm -rf "$TMP"' EXIT
# sess <имя> — SQL читается со стандартного ввода ТОЛЬКО через перенаправление (sess имя <<SQL … или sess имя < <(команда)); конвейер «команда | sess» ЗАПРЕЩЁН: функция выполнилась бы в подпроцессе и регистрация PID в SESS_PIDS пропала бы
# (так был потерян PID в первом запуске). Вывод — в $TMP/<имя>.out, ошибки — в .err, код возврата psql — в .rc (записывается самим сеансом до его завершения, поэтому читать его можно только после wait_sessions).
sess() {
  local n=$1
  cat > "$TMP/$n.sql"
  ( LC_ALL=C LC_MESSAGES=C PGOPTIONS="${PGOPTIONS:-} $CONC_PGOPTS" $PSQL_CMD -v ON_ERROR_STOP=1 < "$TMP/$n.sql" > "$TMP/$n.out" 2> "$TMP/$n.err"; echo $? > "$TMP/$n.rc" ) &
  SESS_PIDS+=($!)
}
# wait_sessions <секунд> — ждёт все запущенные сеансы не дольше указанного срока; по истечении завершает их и проваливает проверку
wait_sessions() {
  local limit=$1 t=0 p alive
  [ ${#SESS_PIDS[@]} -gt 0 ] || return 0
  while :; do
    alive=0
    for p in "${SESS_PIDS[@]}"; do kill -0 "$p" 2> /dev/null && alive=1; done
    [ "$alive" = 0 ] && break
    t=$((t + 1))
    if [ "$t" -ge $((limit * 5)) ]; then kill_sessions; fail "сеансы не завершились за $limit с (зависание или взаимная блокировка)"; fi
    sleep 0.2
  done
  for p in "${SESS_PIDS[@]}"; do wait "$p" 2> /dev/null; done
  SESS_PIDS=()
}
# check_sess <имя> <маркер> — проверка сеанса: (1) код возврата psql 0 (при ON_ERROR_STOP любая ошибка SQL, тайм-аут или обрыв дают ненулевой код независимо от языка сообщений);
# (2) в stdout есть маркер; (3) в stderr нет КРИТИЧЕСКИХ сообщений (шаблоны ниже; сервер и psql запущены с языком C). Остальные строки stderr (NOTICE, WARNING, INFO и т. п.) — не ошибка:
# они не удаляются, показываются сразу и повторяются в итоговом отчёте скрипта ($TMP/stderr_notes.txt). При любом провале содержимое stderr сеанса выводится целиком (до 2000 байт).
CRIT_STDERR='^(psql: )?(error|fatal|panic):|^psql:|deadlock detected|lock timeout|statement timeout|canceling statement|terminating connection|server closed the connection|connection to server|could not connect|connection refused|no such file or directory'
check_sess() {
  local n=$1 mk=$2 rc crit
  rc=$(cat "$TMP/$n.rc" 2> /dev/null || echo нет)
  [ "$rc" = 0 ] || fail "сеанс $n: код возврата psql $rc; stderr: $(head -c 2000 "$TMP/$n.err" 2> /dev/null)"
  grep -q "$mk" "$TMP/$n.out" || fail "сеанс $n: в выводе нет маркера $mk; stderr: $(head -c 2000 "$TMP/$n.err" 2> /dev/null)"
  crit=$(grep -iE "$CRIT_STDERR" "$TMP/$n.err" 2> /dev/null | head -5)
  [ -z "$crit" ] || fail "сеанс $n: критическое сообщение в stderr: $crit; весь stderr: $(head -c 2000 "$TMP/$n.err")"
  if [ -s "$TMP/$n.err" ] && ! grep -q "^\[$n\] " "$TMP/stderr_notes.txt" 2> /dev/null; then
    sed "s/^/[$n] /" "$TMP/$n.err" >> "$TMP/stderr_notes.txt"
    echo "сеанс $n: сообщения в stderr (не ошибки, сохранены):"; sed 's/^/    /' "$TMP/$n.err"
  fi
}
# wait_cond <секунд> <запрос, возвращающий t/f> — опрашивает базу из отдельного сеанса (опрос — не доказательство; доказательством служит само условие)
wait_cond() { local secs=$1 q=$2 i=0; while [ "$i" -lt $((secs * 5)) ]; do [ "$(P -c "$q")" = t ] && return 0; sleep 0.2; i=$((i + 1)); done; return 1; }
# Администратор: выполнить вызов, затем взять транзакционную рекомендательную блокировку $2 (она видна в pg_locks только ПОСЛЕ завершения вызова, в той же транзакции — это маркер
# «строка блюда уже заблокирована»), удерживать транзакцию $3 секунд, зафиксировать и вывести COMMIT_AT — время СРАЗУ ПОСЛЕ фиксации (отдельный оператор после COMMIT), а не точное время коммита
admin_hold_sql() {
  cat <<SQL
begin;
select set_config('request.jwt.claims', json_build_object('sub','$ADMIN','role','authenticated')::text, true);
set local role authenticated;
select 'RESULT|' || ($1)::text;
reset role;
select pg_advisory_xact_lock($2);
select pg_sleep($3);
commit;
select 'COMMIT_AT|' || clock_timestamp()::text;
SQL
}
adv_held() { echo "select count(*) > 0 from pg_locks where locktype = 'advisory' and classid = 0 and objid = $1 and objsubid = 1 and granted"; }
# Прямое доказательство блокировки строки блюда: из другого сеанса FOR UPDATE NOWAIT обязан получить отказ (lock_not_available); сообщение PROBE_LOCKED не зависит от языка сервера
probe_locked() { P -c "do \$\$ begin perform 1 from public.menu_items where id = $1 for update nowait; raise notice 'PROBE_FREE'; exception when lock_not_available then raise notice 'PROBE_LOCKED'; end \$\$" 2>&1 | grep -q PROBE_LOCKED; }
# Ожидание блокировки: сеанс с запросом, содержащим $1, ждёт тяжёлую блокировку (wait_event_type = 'Lock')
waiting_on_lock() { echo "select count(*) > 0 from pg_stat_activity where pid <> pg_backend_pid() and wait_event_type = 'Lock' and state = 'active' and query like '%$1%'"; }

if ! skip 8; then
echo "=== 8. Продажа одновременно с заменой рецепта: администратор держит блокировку блюда, продажа ждёт и списывает по НОВОМУ рецепту целиком ==="
PX=$(P -c "insert into public.stock_products (name, unit) values ('CONC Старый', 'кг') returning id")
PY=$(P -c "insert into public.stock_products (name, unit) values ('CONC Новый', 'кг') returning id")
P -c "select public._stock_post($PX, 10, 'count', null, null, null, 'начальный остаток', null), public._stock_post($PY, 10, 'count', null, null, null, 'начальный остаток', null)" > /dev/null || fail "остатки сценария 8"
ITEM3=$(P -c "insert into public.menu_items (name, category, price, station) values ('CONC Смена рецепта', 'КОНК', 1000, 'kitchen') returning id")
P -c "insert into public.recipe_lines (menu_item_id, product_id, qty, unit) values ($ITEM3, $PX, 100, 'г')" > /dev/null
S8=eeeeeeee-0000-4000-8000-000000000008
# 1) администратор заменяет рецепт на «PY» и удерживает транзакцию 8 с
sess r1 < <(admin_hold_sql "public.admin_set_recipe($ITEM3, '[{\"product_id\":$PY,\"qty\":100,\"unit\":\"г\"}]'::jsonb)" 990008 8)
# 2) доказательство получения блокировки: (а) маркер в pg_locks появляется после завершения admin_set_recipe в той же транзакции; (б) NOWAIT-проба получает отказ
wait_cond 15 "$(adv_held 990008)" || fail "сценарий 8: администратор не дошёл до удержания блокировки (маркер не появился за 15 с)"
probe_locked "$ITEM3" || fail "сценарий 8: строка блюда НЕ заблокирована администратором (FOR UPDATE NOWAIT прошёл) — блокировка H1 не работает"
# 3) только теперь запускается продажа
sess r2 <<SQL
begin;
select set_config('request.jwt.claims', json_build_object('sub','$CASH','role','authenticated')::text, true);
set local role authenticated;
select 'RESULT|' || public.place_order('$S8'::uuid, '[{"menu_item_id":$ITEM3,"quantity":1,"expected_price":1000}]'::jsonb, null)::text;
reset role;
commit;
select 'COMMIT_AT|' || clock_timestamp()::text;
SQL
# 4) продажа должна ожидать блокировку, пока администратор не зафиксирует замену
wait_cond 10 "$(waiting_on_lock place_order)" || fail "сценарий 8: продажа не ожидает блокировку блюда (она не заблокирована заменой рецепта)"
wait_sessions 90
check_sess r1 'RESULT|'; check_sess r1 'COMMIT_AT|'; check_sess r2 'RESULT|'; check_sess r2 'COMMIT_AT|'
T1=$(sed -n 's/^COMMIT_AT|//p' "$TMP/r1.out"); T2=$(sed -n 's/^COMMIT_AT|//p' "$TMP/r2.out")
[ "$(P -c "select '$T1'::timestamptz < '$T2'::timestamptz")" = t ] || fail "сценарий 8: продажа зафиксирована не позже замены рецепта ($T1 / $T2)"
# 5–6) итог: заказ списан целиком по НОВОМУ рецепту — одно движение по PY (−0.1 кг), ни одного по PX; остатки PX = 10, PY = 9.9; в рецепте одна строка (PY)
O8=$(P -c "select id from public.orders where client_request_id = '$S8'::uuid")
[ -n "$O8" ] || fail "сценарий 8: заказ не создан"
NSALE=$(P -c "select count(*) from public.stock_movements where order_id = $O8 and kind = 'sale'")
NX=$(P -c "select count(*) from public.stock_movements where order_id = $O8 and kind = 'sale' and product_id = $PX")
NYD=$(P -c "select count(*) from public.stock_movements where order_id = $O8 and kind = 'sale' and product_id = $PY and delta = -0.1")
STK=$(P -c "select (select stock from public.stock_products where id = $PX) = 10 and (select stock from public.stock_products where id = $PY) = 9.9")
REC=$(P -c "select count(*) = 1 and bool_and(product_id = $PY and qty = 100 and unit = 'г') from public.recipe_lines where menu_item_id = $ITEM3")
echo "заказ $O8: движений sale: $NSALE (ожидается 1); по старому товару: $NX (0); по новому −0.1: $NYD (1); остатки PX=10 и PY=9.9: $STK (t); рецепт только PY: $REC (t)"
[ "$NSALE" = 1 ] && [ "$NX" = 0 ] && [ "$NYD" = 1 ] && [ "$STK" = t ] && [ "$REC" = t ] || fail "продажа и замена рецепта: списание не по новому рецепту целиком"
echo "OK: продажа дождалась замены рецепта и списала по новому рецепту целиком"
fi

if ! skip 9; then
echo "=== 9. Два непересекающихся рецепта одного блюда: вторая замена ждёт первую, итог — рецепт последней зафиксированной замены, без объединения ==="
PA=$(P -c "insert into public.stock_products (name, unit) values ('CONC Набор А', 'кг') returning id")
PB=$(P -c "insert into public.stock_products (name, unit) values ('CONC Набор Б', 'кг') returning id")
ITEM4=$(P -c "insert into public.menu_items (name, category, price, station) values ('CONC Два рецепта', 'КОНК', 100, 'kitchen') returning id")
# 1) первая замена (набор А) удерживает транзакцию 6 с
sess s1 < <(admin_hold_sql "public.admin_set_recipe($ITEM4, '[{\"product_id\":$PA,\"qty\":10,\"unit\":\"г\"}]'::jsonb)" 990009 6)
wait_cond 15 "$(adv_held 990009)" || fail "сценарий 9: первая замена не дошла до удержания блокировки"
probe_locked "$ITEM4" || fail "сценарий 9: строка блюда НЕ заблокирована первой заменой (FOR UPDATE NOWAIT прошёл)"
# 2) только теперь вторая замена (набор Б, другие товары); она должна ожидать блокировки строки блюда
sess s2 < <(admin_hold_sql "public.admin_set_recipe($ITEM4, '[{\"product_id\":$PB,\"qty\":20,\"unit\":\"г\"}]'::jsonb)" 990010 0)
wait_cond 10 "$(waiting_on_lock admin_set_recipe)" || fail "сценарий 9: вторая замена не ожидает блокировку строки блюда"
wait_sessions 90
check_sess s1 'RESULT|'; check_sess s1 'COMMIT_AT|'; check_sess s2 'RESULT|'; check_sess s2 'COMMIT_AT|'
U1=$(sed -n 's/^COMMIT_AT|//p' "$TMP/s1.out"); U2=$(sed -n 's/^COMMIT_AT|//p' "$TMP/s2.out")
[ "$(P -c "select '$U1'::timestamptz < '$U2'::timestamptz")" = t ] || fail "сценарий 9: вторая замена зафиксирована не позже первой ($U1 / $U2)"
# 3) итог: ровно одна строка и это набор последней зафиксированной замены (Б: товар PB, 20 г); набор А не сохранился и объединения нет
NL4=$(P -c "select count(*) from public.recipe_lines where menu_item_id = $ITEM4")
LAST=$(P -c "select count(*) = 1 and bool_and(product_id = $PB and qty = 20 and unit = 'г') from public.recipe_lines where menu_item_id = $ITEM4")
NA=$(P -c "select count(*) from public.recipe_lines where menu_item_id = $ITEM4 and product_id = $PA")
echo "строк рецепта: $NL4 (1); это набор последней замены (Б): $LAST (t); строк набора А: $NA (0)"
[ "$NL4" = 1 ] && [ "$LAST" = t ] && [ "$NA" = 0 ] || fail "итог не равен рецепту последней зафиксированной замены или наборы объединились"
echo "OK: рецепт блюда — набор последней зафиксированной замены, без объединения и частичных строк"
fi

[ -s "$TMP/stderr_notes.txt" ] && { echo "ЗАМЕЧАНИЯ stderr сеансов 8–9 (не ошибки):"; cat "$TMP/stderr_notes.txt"; }
LEDGER=$(P -c "select count(*) from public.stock_products p where p.stock <> coalesce((select sum(delta) from public.stock_movements m where m.product_id = p.id), 0)")
[ "$LEDGER" = 0 ] || fail "журнал не сходится с остатками"
echo "КОНКУРЕНТНОСТЬ: ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ"
