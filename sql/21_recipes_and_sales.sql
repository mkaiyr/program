-- =====================================================================
-- 21. Рецептуры и продажи: технологические карты, списание при продаже, отмена, возврат пригодных продуктов, потери
-- Зависимости: 11 (place_order, void_order), 08 (order_stations, set_station_status, _refresh_order_status), 19 (склад). Миграция 20 не требуется.
-- МИГРАЦИИ 01–16 НЕ МЕНЯЮТСЯ: place_order и void_order остаются как есть; склад подключается триггерами в той же транзакции (ошибка триггера откатывает заказ целиком).
--
-- ТОЧНЫЙ МОМЕНТ СПИСАНИЯ (с учётом текущего жизненного цикла заказа):
--   * заказ кассы создаётся place_order: вставка orders → вставка order_items (ЗДЕСЬ срабатывает триггер списания, один раз на оператор вставки) → вставка order_stations;
--     то есть списание происходит в момент оформления, когда заказ подтверждён кассиром (у кассы отдельного «принятия» нет);
--   * смена статуса (accepted → preparing → ready → completed) таблицы order_items не затрагивает и склад НЕ меняет — повторного списания нет;
--   * повтор place_order с тем же client_request_id возвращается до вставки позиций — триггер не срабатывает;
--   * дополнительно order_stock_ops (первичный ключ order_id + kind) — защита от повторного списания и повторной автоматической отмены на уровне базы;
--   * заказы сайта (orders.source = 'web', миграция 23) триггером НЕ списываются: списание — при принятии сотрудником через _stock_apply_sale.
-- Правила (решения владельца): карта заполнена и продуктов не хватает → продажа БЛОКИРУЕТСЯ (INSUFFICIENT_STOCK, названия без количеств); карты нет или она некорректна →
--   продажа проходит, ничего не списывается, предупреждение сохраняется (order_stock_ops.warning); отмена до начала приготовления (orders.cooking_started_at IS NULL) возвращает всё
--   списанное один раз; после начала автоматического возврата нет — только stock_return_selected (пригодные продукты) и stock_write_off (потери) с причиной.
-- Права: как в 19. Кассир вызывает только stock_check_items и order_stock_info (без количеств); остальное — администратор.
-- Дополнения по итогам аудита (D2, D3, D6, D8):
--   * _stock_apply_sale блокирует заказ (FOR UPDATE) и НЕ принимает аннулированный или удалённый заказ (ORDER_NOT_SELLABLE); принятие заказа сайта обязано вызывать именно её;
--   * orders.source неизменяем (orders_a_guard_source); значение по умолчанию 'pos' оставлено, потому что place_order (11) не меняется и источник не передаёт — заказ сайта ОБЯЗАН создаваться
--     с явным source = 'web' (требование к миграции 23); заказ сайта нельзя перевести в «готовится/готов», пока по нему нет записи о списании (order_stations_a_web_guard);
--   * общий порядок блокировок для автоотмены и ручного возврата: заказ → товары по id → подсчёт «сколько осталось вернуть» (потери и приходы блокируют только товары по id);
--   * позиции заказа неизменяемы после списания (order_items_a_lock_ins, order_items_a_lock_upd): добавление позиции, смена блюда или количества → ORDER_ITEMS_LOCKED;
--     обнуление menu_item_id при удалении блюда (15) и удаление позиций (purge, 10) разрешены;
--   * ключи идемпотентности возврата и потерь привязаны к содержимому (op_hash): то же содержимое — duplicate, другое — IDEMPOTENCY_KEY_REUSED; причина у каждого движения есть всегда
--     (системная, если не передана); расход заказа суммируется точно и делится на единицу товара один раз; количества во вводе — не более 6 знаков;
--   * товар без закупочной цены не блокирует продажу: unit_cost = NULL и предупреждение no_price в order_stock_ops.warning.
-- НЕ ПРИМЕНЯТЬ без отдельного разрешения; сначала — только на изолированной тестовой базе.
-- =====================================================================
begin;

-- ---------- Предусловия ----------
do $$
declare
  v_missing text[] := '{}';
  v_taken text[];
begin
  if to_regclass('public.stock_products') is null or to_regclass('public.stock_movements') is null or to_regclass('public.stock_units') is null then v_missing := v_missing || 'миграция 19'; end if;
  if to_regprocedure('public._stock_post(bigint,numeric,text,bigint,bigint,uuid,text,numeric,text)') is null then v_missing := v_missing || '_stock_post() (19)'; end if;
  if to_regprocedure('public._unit_factor(text,text)') is null or to_regprocedure('public._json_num(jsonb,text,numeric,numeric)') is null then v_missing := v_missing || '_unit_factor(), _json_num() (19)'; end if;
  if to_regprocedure('public._require_admin()') is null then v_missing := v_missing || '_require_admin() (18)'; end if;
  if to_regprocedure('public._unit_convert(numeric,text,text,integer)') is null or to_regprocedure('public._scale_ok(numeric,integer)') is null
     or to_regprocedure('public._op_replay(text,uuid,text)') is null or to_regprocedure('public._append_only()') is null then v_missing := v_missing || '_unit_convert(), _scale_ok(), _op_replay() (19, исправленная версия)'; end if;
  if to_regprocedure('public.place_order(uuid,jsonb,numeric)') is null or to_regprocedure('public.void_order(bigint,text)') is null then v_missing := v_missing || 'place_order(), void_order() (11)'; end if;
  if to_regprocedure('public.set_station_status(bigint,text,text)') is null or to_regprocedure('public._refresh_order_status(bigint)') is null or to_regclass('public.order_stations') is null then
    v_missing := v_missing || 'order_stations, set_station_status(), _refresh_order_status() (08)';
  end if;
  if to_regclass('public.menu_items') is null or to_regclass('public.orders') is null or to_regclass('public.order_items') is null then v_missing := v_missing || 'menu_items, orders, order_items'; end if;
  if v_missing <> '{}' then
    raise exception 'ОСТАНОВЛЕНО: нет зависимостей: %', array_to_string(v_missing, ', ');
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name in ('source', 'cooking_started_at')) then
    raise exception 'ОСТАНОВЛЕНО: orders.source или orders.cooking_started_at уже существуют — миграция 21 применена или применена частично';
  end if;
  select array_agg(x) into v_taken from unnest(array['recipe_lines', 'order_stock_ops']) x where to_regclass('public.' || x) is not null;
  if v_taken is not null then
    raise exception 'ОСТАНОВЛЕНО: миграция 21 уже применена (или применена частично): таблицы %', array_to_string(v_taken, ', ');
  end if;
  select array_agg(proname::text) into v_taken from pg_proc
   where pronamespace = 'public'::regnamespace
     and proname in ('_require_staff', '_recipe_state', '_need', '_order_pairs', '_stock_apply_sale', '_stock_cancel_before_cooking', '_trg_order_items_stock', '_trg_order_void_stock',
                     '_trg_station_cooking_mark', '_cooking_mark_guard', '_order_items_lock_guard', '_web_station_guard', '_order_source_guard', 'stock_check_items', 'order_stock_info', 'admin_set_recipe', 'admin_get_recipe', 'admin_recipe_cost',
                     'stock_return_selected', 'stock_write_off');
  if v_taken is not null then
    raise exception 'ОСТАНОВЛЕНО: имена функций уже заняты: %', array_to_string(v_taken, ', ');
  end if;
end;
$$;

-- ---------- orders: источник и необратимая отметка начала приготовления ----------
-- Существующие заказы не изменяются по смыслу: все они кассовые ('pos' по умолчанию), отметка у них пуста (склад по ним не списывался, поэтому отмена ничего не вернёт).
-- source: значение по умолчанию 'pos' ОСТАЁТСЯ намеренно: place_order (11) не меняется и источник не передаёт, а существующие заказы — кассовые. Это безопасно только потому, что
--   (1) источник неизменяем (orders_a_guard_source); (2) заказ сайта ОБЯЗАН создаваться с явным source = 'web' (требование к миграции 23, проверяется её тестом);
--   (3) заказ сайта нельзя перевести в «готовится/готов» без записи о списании (order_stations_a_web_guard) — обойти проверки склада нельзя; (4) _stock_apply_sale не принимает аннулированные и удалённые заказы.
alter table public.orders add column source text not null default 'pos' check (source in ('pos', 'web'));
alter table public.orders add column cooking_started_at timestamptz;

-- ---------- Технологические карты ----------
create table public.recipe_lines (
  menu_item_id bigint not null references public.menu_items (id) on delete cascade,
  product_id   bigint not null references public.stock_products (id) on delete restrict,
  qty          numeric(18, 6) not null check (qty > 0),
  unit         text not null references public.stock_units (code) on update restrict on delete restrict,
  updated_at   timestamptz not null default now(),
  primary key (menu_item_id, product_id)
);
create index recipe_lines_product_idx on public.recipe_lines (product_id);
create trigger recipe_lines_b_touch before update on public.recipe_lines for each row execute function public._touch_updated_at();

-- ---------- Что склад уже сделал по заказу (по одной записи каждого вида) ----------
create table public.order_stock_ops (
  order_id   bigint not null references public.orders (id) on delete cascade,
  kind       text not null check (kind in ('sale', 'cancel')),
  warning    jsonb,
  created_at timestamptz not null default now(),
  primary key (order_id, kind)
);

alter table public.recipe_lines    enable row level security;
alter table public.order_stock_ops enable row level security;
revoke all on table public.recipe_lines, public.order_stock_ops from public, anon, authenticated;

-- ---------- Внутренние функции ----------
-- Роль сотрудника кассы/администратора: true — администратор, false — кассир; иначе ошибка
create function public._require_staff() returns boolean
language plpgsql stable security definer set search_path = '' as $$
declare
  v_role text;
begin
  if auth.uid() is null then
    raise exception using errcode = '28000', message = 'NOT_AUTHENTICATED';
  end if;
  select p.role into v_role from public.profiles p where p.id = auth.uid() and p.is_active and p.role in ('cashier', 'admin');
  if v_role is null then
    raise exception using errcode = '42501', message = 'NOT_ALLOWED';
  end if;
  return v_role = 'admin';
end;
$$;

-- Состояние технологической карты блюда: 'none' (нет строк или блюда нет), 'invalid' (единицы несовместимы или количество меньше 0.000001 в единице товара), 'ok'
create function public._recipe_state(p_item bigint) returns text
language sql stable security definer set search_path = '' as $$
  select case
    when not exists (select 1 from public.recipe_lines rl where rl.menu_item_id = p_item) then 'none'
    when exists (select 1 from public.recipe_lines rl
                   join public.stock_products sp on sp.id = rl.product_id
                   join public.stock_units ru on ru.code = rl.unit
                   join public.stock_units pu on pu.code = sp.unit
                  where rl.menu_item_id = p_item and (ru.dimension <> pu.dimension or round(rl.qty * ru.to_base / pu.to_base, 6) < 0.000001)) then 'invalid'
    else 'ok' end;
$$;

-- Расход товаров по набору блюд [{menu_item_id, quantity}]: суммируется ТОЧНО по всем блюдам и строкам, переводится в единицу товара ОДИН раз и округляется один раз до 6 знаков.
-- Блюда без карты и с некорректной картой ничего не расходуют. Нулевой расход отбрасывается.
create function public._need(p_pairs jsonb) returns table (product_id bigint, qty numeric)
language sql stable security definer set search_path = '' as $$
  -- числитель суммируется точно (количество × порции × коэффициент единицы рецепта), делится на коэффициент единицы товара ОДИН раз и округляется один раз
  select rl.product_id, round(sum(rl.qty * x.quantity * ru.to_base) / pu.to_base, 6) as qty
    from jsonb_to_recordset(coalesce(p_pairs, '[]'::jsonb)) as x(menu_item_id bigint, quantity integer)
    join public.recipe_lines rl on rl.menu_item_id = x.menu_item_id
    join public.stock_products sp on sp.id = rl.product_id
    join public.stock_units ru on ru.code = rl.unit
    join public.stock_units pu on pu.code = sp.unit
   where public._recipe_state(x.menu_item_id) = 'ok'
   group by rl.product_id, pu.to_base
  having round(sum(rl.qty * x.quantity * ru.to_base) / pu.to_base, 6) > 0;
$$;

create function public._order_pairs(p_order_id bigint) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('menu_item_id', i.menu_item_id, 'quantity', i.quantity)), '[]'::jsonb)
    from public.order_items i where i.order_id = p_order_id and i.menu_item_id is not null;
$$;

-- Списание по заказу. Повторный вызов ничего не делает (order_stock_ops). Всё или ничего: при нехватке любого товара не списывается ничего и поднимается INSUFFICIENT_STOCK
-- с названиями ВСЕХ недостающих товаров (без количеств). Порядок блокировок: заказ → товары по id (как во всех путях возврата) — взаимных блокировок нет.
-- Заказ блокируется FOR UPDATE: принятие и аннулирование заказа сериализуются; аннулированный или удалённый заказ не списывается (ORDER_NOT_SELLABLE) — иначе остаток
-- терялся бы без автовозврата. Принятие заказа сайта (миграция 23) ОБЯЗАНО вызывать именно эту функцию. Товар без закупочной цены не блокирует продажу, но попадает в warning.no_price.
create function public._stock_apply_sale(p_order_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_n integer;
  v_warn jsonb;
  v_short text;
  v_need jsonb;                 -- ЕДИНЫЙ снимок расхода [{p: товар, q: количество}], вычисляется один раз (один оператор SELECT = один снимок данных)
  v_no_recipe jsonb;
  v_invalid jsonb;
  v_no_price jsonb;
  o public.orders;
  r record;
begin
  select * into o from public.orders where id = p_order_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'ORDER_NOT_FOUND';
  end if;
  if o.voided_at is not null or o.deleted_at is not null then
    raise exception using errcode = 'P0001', message = 'ORDER_NOT_SELLABLE', detail = case when o.deleted_at is not null then 'deleted' else 'voided' end;
  end if;
  insert into public.order_stock_ops (order_id, kind) values (p_order_id, 'sale') on conflict do nothing;
  get diagnostics v_n = row_count;
  if v_n = 0 then
    return;
  end if;
  -- Расход и предупреждения о рецептуре считаются ОДНИМ оператором: рецептура, изменённая другой транзакцией между шагами, не может дать разные версии для проверки и проведения.
  -- Дальше все шаги (блокировка товаров, проверка остатка, no_price, проведение) используют только v_need. Пустой состав и нулевой расход дают '[]' — как и раньше.
  select coalesce((select jsonb_agg(jsonb_build_object('p', n.product_id, 'q', n.qty) order by n.product_id) from public._need(public._order_pairs(p_order_id)) n), '[]'::jsonb),
         (select to_jsonb(array_agg(distinct i.item_name order by i.item_name)) from public.order_items i where i.order_id = p_order_id and public._recipe_state(i.menu_item_id) = 'none'),
         (select to_jsonb(array_agg(distinct i.item_name order by i.item_name)) from public.order_items i where i.order_id = p_order_id and public._recipe_state(i.menu_item_id) = 'invalid')
    into v_need, v_no_recipe, v_invalid;
  perform 1 from public.stock_products where id in (select x.p from jsonb_to_recordset(v_need) as x(p bigint, q numeric)) order by id for update;
  select string_agg(sp.name, ', ' order by sp.id) into v_short
    from jsonb_to_recordset(v_need) as x(p bigint, q numeric) join public.stock_products sp on sp.id = x.p where sp.stock < x.q;
  if v_short is not null then
    raise exception using errcode = 'P0001', message = 'INSUFFICIENT_STOCK', detail = v_short;
  end if;
  select to_jsonb(array_agg(sp.name order by sp.id)) into v_no_price
    from jsonb_to_recordset(v_need) as x(p bigint, q numeric) join public.stock_products sp on sp.id = x.p where sp.purchase_price is null;
  v_warn := jsonb_strip_nulls(jsonb_build_object('no_recipe', v_no_recipe, 'invalid_recipe', v_invalid, 'no_price', v_no_price));
  if v_warn <> '{}'::jsonb then
    update public.order_stock_ops set warning = v_warn where order_id = p_order_id and kind = 'sale';
  end if;
  for r in select x.p as product_id, x.q as qty, sp.purchase_price
             from jsonb_to_recordset(v_need) as x(p bigint, q numeric) join public.stock_products sp on sp.id = x.p order by x.p loop
    perform public._stock_post(r.product_id, -r.qty, 'sale', p_order_id, null, null, 'продажа по заказу №' || p_order_id::text, r.purchase_price);
  end loop;
end;
$$;

-- Автоматическая отмена (только если приготовление не начиналось): возвращает всё списанное и ещё не возвращённое, один раз; цена — из исходной продажи.
-- ПОРЯДОК БЛОКИРОВОК (общий со stock_return_selected): заказ → товары по id → ТОЛЬКО ПОТОМ подсчёт «сколько осталось вернуть» — подсчёт под блокировкой товаров атомарен
-- по отношению к любому ручному возврату (одновременный возврат дождётся и увидит уже возвращённое количество).
create function public._stock_cancel_before_cooking(p_order_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_n integer;
  r record;
begin
  perform 1 from public.orders where id = p_order_id for update;
  if not exists (select 1 from public.order_stock_ops where order_id = p_order_id and kind = 'sale') then
    return;
  end if;
  insert into public.order_stock_ops (order_id, kind) values (p_order_id, 'cancel') on conflict do nothing;
  get diagnostics v_n = row_count;
  if v_n = 0 then
    return;
  end if;
  perform 1 from public.stock_products where id in (select m.product_id from public.stock_movements m where m.order_id = p_order_id and m.kind in ('sale', 'cancel', 'return')) order by id for update;
  for r in select m.product_id, -sum(m.delta) as left_qty,
                  (select s.unit_cost from public.stock_movements s where s.order_id = p_order_id and s.product_id = m.product_id and s.kind = 'sale' order by s.id limit 1) as unit_cost
             from public.stock_movements m
            where m.order_id = p_order_id and m.kind in ('sale', 'cancel', 'return')
            group by m.product_id having -sum(m.delta) > 0 order by m.product_id loop
    perform public._stock_post(r.product_id, r.left_qty, 'cancel', p_order_id, null, null,
                               'автоматический возврат: заказ №' || p_order_id::text || ' отменён до начала приготовления', r.unit_cost);
  end loop;
end;
$$;

-- ---------- Триггеры (порядок имён: a — защиты, b — действия склада) ----------
create function public._trg_order_items_stock() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  r record;
begin
  for r in select distinct n.order_id from new_items n join public.orders o on o.id = n.order_id where o.source = 'pos' order by 1 loop
    perform public._stock_apply_sale(r.order_id);          -- заказы сайта (source = 'web') склад при создании не трогают: списание при принятии (миграция 23)
  end loop;
  return null;
end;
$$;
create trigger order_items_b_stock after insert on public.order_items
  referencing new table as new_items for each statement execute function public._trg_order_items_stock();

create function public._trg_order_void_stock() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.cooking_started_at is null then
    perform public._stock_cancel_before_cooking(new.id);
  end if;
  return null;
end;
$$;
create trigger orders_b_void_stock after update of voided_at on public.orders
  for each row when (old.voided_at is null and new.voided_at is not null) execute function public._trg_order_void_stock();

-- Отметка начала приготовления: первый переход ЛЮБОЙ станции (кухни или бара) в 'preparing' или 'ready' (принудительная выдача сразу ставит 'ready'); необратима
create function public._trg_station_cooking_mark() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.status in ('preparing', 'ready') and old.status is distinct from new.status then
    update public.orders set cooking_started_at = now() where id = new.order_id and cooking_started_at is null;
  end if;
  return null;
end;
$$;
create trigger order_stations_a_cooking_mark after update of status on public.order_stations
  for each row execute function public._trg_station_cooking_mark();

create function public._cooking_mark_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  raise exception using errcode = '42501', message = 'COOKING_MARK_IMMUTABLE';
end;
$$;
create trigger orders_a_guard_cooking_mark before update of cooking_started_at on public.orders
  for each row when (old.cooking_started_at is not null and new.cooking_started_at is distinct from old.cooking_started_at) execute function public._cooking_mark_guard();

-- Позиции заказа неизменяемы после списания: ОДНО списание на заказ (order_stock_ops) покрывает ровно те позиции, что были на момент списания.
-- Добавление позиции или изменение блюда/количества после списания отклоняется (ORDER_ITEMS_LOCKED) — иначе склад молча разошёлся бы с заказом.
-- Заказ блокируется FOR SHARE: принятие заказа сайта (FOR UPDATE) дождётся завершения вставки позиций и увидит их все. Обнуление menu_item_id при удалении блюда (15) разрешено;
-- удаление позиций (окончательное удаление заказа, миграция 10) не ограничивается.
create function public._order_items_lock_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_order bigint := case when tg_op = 'INSERT' then new.order_id else old.order_id end;
begin
  perform 1 from public.orders where id = v_order for share;
  if exists (select 1 from public.order_stock_ops where order_id = v_order and kind = 'sale') then
    raise exception using errcode = 'P0001', message = 'ORDER_ITEMS_LOCKED', detail = v_order::text;
  end if;
  return new;
end;
$$;
create trigger order_items_a_lock_ins before insert on public.order_items for each row execute function public._order_items_lock_guard();
create trigger order_items_a_lock_upd before update of menu_item_id, quantity on public.order_items
  for each row when (old.quantity is distinct from new.quantity or (new.menu_item_id is not null and new.menu_item_id is distinct from old.menu_item_id))
  execute function public._order_items_lock_guard();

-- Источник заказа неизменяем: заказ сайта нельзя «превратить» в кассовый (и наоборот), чтобы обойти или продублировать списание
create function public._order_source_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  raise exception using errcode = '42501', message = 'ORDER_SOURCE_IMMUTABLE';
end;
$$;
create trigger orders_a_guard_source before update of source on public.orders
  for each row when (old.source is distinct from new.source) execute function public._order_source_guard();

-- Заказ сайта нельзя перевести в «готовится/готов» (кухня, бар, принудительная готовность), пока склад по нему не списан (то есть пока сотрудник не принял заказ)
create function public._web_station_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.orders o where o.id = new.order_id and o.source = 'web')
     and not exists (select 1 from public.order_stock_ops s where s.order_id = new.order_id and s.kind = 'sale') then
    raise exception using errcode = 'P0001', message = 'WEB_ORDER_NOT_ACCEPTED', detail = new.order_id::text;
  end if;
  return new;
end;
$$;
create trigger order_stations_a_web_guard before update of status on public.order_stations
  for each row when (new.status in ('preparing', 'ready') and old.status is distinct from new.status) execute function public._web_station_guard();

-- ---------- Для кассы и администратора ----------
-- Складской статус корзины ДО оформления. Кассир видит названия недостающих товаров без количеств; администратор — ещё и сколько нужно и есть.
create function public.stock_check_items(p_items jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_admin boolean;
  e jsonb;
  v_pairs jsonb := '[]'::jsonb;
  v_short jsonb;
  v_message text;
begin
  v_admin := public._require_staff();
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 100 then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'items';
  end if;
  for e in select x from jsonb_array_elements(p_items) x loop
    if jsonb_typeof(e) <> 'object' then
      raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'items';
    end if;
    if public._json_int(e, 'menu_item_id', 1, 2000000000) is null or public._json_int(e, 'quantity', 1, 100) is null then
      raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'items';
    end if;
    v_pairs := v_pairs || jsonb_build_array(jsonb_build_object('menu_item_id', public._json_int(e, 'menu_item_id', 1, 2000000000), 'quantity', public._json_int(e, 'quantity', 1, 100)));
  end loop;
  select coalesce(jsonb_agg(case when v_admin then jsonb_build_object('product_id', sp.id, 'name', sp.name, 'need', n.qty, 'have', sp.stock)
                                 else jsonb_build_object('product_id', sp.id, 'name', sp.name) end order by sp.id), '[]'::jsonb),
         string_agg(case when v_admin then format('%s: нужно %s %s, есть %s %s', sp.name, n.qty, sp.unit, sp.stock, sp.unit) else sp.name end, case when v_admin then '; ' else ', ' end order by sp.id)
    into v_short, v_message
    from public._need(v_pairs) n join public.stock_products sp on sp.id = n.product_id where sp.stock < n.qty;
  return jsonb_build_object(
    'blocked', jsonb_array_length(v_short) > 0,
    'message', case when jsonb_array_length(v_short) > 0 then (case when v_admin then v_message else 'не хватает: ' || v_message end) else null end,
    'short', v_short,
    'no_recipe', (select coalesce(jsonb_agg(distinct m.name order by m.name), '[]'::jsonb) from jsonb_to_recordset(v_pairs) as x(menu_item_id bigint, quantity integer)
                   join public.menu_items m on m.id = x.menu_item_id where public._recipe_state(x.menu_item_id) = 'none'),
    'invalid_recipe', (select coalesce(jsonb_agg(distinct m.name order by m.name), '[]'::jsonb) from jsonb_to_recordset(v_pairs) as x(menu_item_id bigint, quantity integer)
                        join public.menu_items m on m.id = x.menu_item_id where public._recipe_state(x.menu_item_id) = 'invalid'));
end;
$$;

-- Что склад сделал по заказу. Кассир — только по своим заказам. manual_required: заказ аннулирован, автовозврата не было, приготовление началось и остаётся невозвращённое списание.
create function public.order_stock_info(p_order_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_admin boolean;
  o public.orders;
  v_sale_exists boolean;
  v_cancel_exists boolean;
  v_net boolean;
begin
  v_admin := public._require_staff();
  select * into o from public.orders where id = p_order_id;
  if not found or (not v_admin and o.cashier_id is distinct from auth.uid()) then
    raise exception using errcode = 'P0002', message = 'ORDER_NOT_FOUND';
  end if;
  v_sale_exists := exists (select 1 from public.order_stock_ops where order_id = p_order_id and kind = 'sale');
  v_cancel_exists := exists (select 1 from public.order_stock_ops where order_id = p_order_id and kind = 'cancel');
  v_net := exists (select 1 from (select m.product_id from public.stock_movements m where m.order_id = p_order_id and m.kind in ('sale', 'cancel', 'return')
                                   group by m.product_id having -sum(m.delta) > 0) z);
  return jsonb_build_object('order_id', p_order_id, 'deducted', v_sale_exists,
    'warning', (select s.warning from public.order_stock_ops s where s.order_id = p_order_id and s.kind = 'sale'),
    'auto_cancelled', v_cancel_exists, 'voided', o.voided_at is not null, 'cooking_started', o.cooking_started_at is not null,
    'manual_required', (o.voided_at is not null and not v_cancel_exists and o.cooking_started_at is not null and v_net));
end;
$$;

-- ---------- Администратор: технологические карты ----------
-- p_lines: [{product_id, qty, unit}] — заменяет карту блюда; пустой массив очищает карту (блюдо снова «без карты»). Проверки: товар активен, единицы совместимы,
-- количество в единице товара не меньше 0.000001 (иначе RECIPE_QTY_TOO_SMALL), товар в карте один раз. Прошлые продажи не затрагиваются (их движения уже записаны).
create function public.admin_set_recipe(p_item_id bigint, p_lines jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  e jsonb;
  v_pid bigint;
  v_qty numeric;
  v_unit text;
  v_prod public.stock_products;
  v_n integer := 0;
begin
  perform public._require_admin();
  -- Блокировка блюда ДО замены рецепта: две одновременные замены (даже с непересекающимися наборами товаров) выполняются по очереди, итог — рецепт, сохранённый последним
  -- (без блокировки вторая транзакция не видела бы незафиксированные строки первой, и итогом стало бы ОБЪЕДИНЕНИЕ наборов).
  -- Порядок блокировок без циклов: place_order берёт menu_items FOR SHARE первым и затем товары FOR UPDATE по возрастанию id; здесь — блюдо FOR UPDATE, затем товары FOR SHARE
  -- (защита от смены единицы) тоже ПО ВОЗРАСТАНИЮ id (строки рецепта обрабатываются в порядке product_id, некорректные — последними): иначе администратор мог бы взять товары в
  -- порядке ввода и столкнуться с продажей, берущей их по возрастанию. Продажа блюда ждёт, пока замена рецепта закончится, и затем видит рецепт целиком (старый или новый).
  perform 1 from public.menu_items where id = p_item_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'ITEM_NOT_FOUND';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) > 40 then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'lines';
  end if;
  delete from public.recipe_lines where menu_item_id = p_item_id;
  for e in select x from jsonb_array_elements(p_lines) x
            order by case when jsonb_typeof(x -> 'product_id') = 'number' and (x ->> 'product_id') ~ '^[0-9]{1,9}$' then (x ->> 'product_id')::bigint end nulls last loop
    if jsonb_typeof(e) <> 'object' then
      raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'lines';
    end if;
    v_pid := public._json_int(e, 'product_id', 1, 2000000000);
    v_qty := public._json_num(e, 'qty', -1000000000, 1000000000);
    v_unit := nullif(public._json_text(e, 'unit', 10), '');
    if v_pid is null or v_qty is null or v_unit is null or v_qty <= 0 then
      raise exception using errcode = '22023', message = 'INVALID_LINE';
    end if;
    if not public._scale_ok(v_qty, 6) then
      raise exception using errcode = '22023', message = 'INVALID_LINE', detail = 'precision: количество — не более 6 знаков после запятой';
    end if;
    select * into v_prod from public.stock_products where id = v_pid and active for share;     -- FOR SHARE: пока рецепт сохраняется, единицу товара сменить нельзя
    if not found then
      raise exception using errcode = '22023', message = 'INVALID_LINE', detail = 'product ' || v_pid::text;
    end if;
    if public._unit_convert(v_qty, v_unit, v_prod.unit, 6) < 0.000001 then
      raise exception using errcode = '22023', message = 'RECIPE_QTY_TOO_SMALL', detail = v_prod.name;
    end if;
    begin
      insert into public.recipe_lines (menu_item_id, product_id, qty, unit) values (p_item_id, v_pid, v_qty, public._unit_norm(v_unit));
    exception when unique_violation then
      raise exception using errcode = '22023', message = 'INVALID_LINE', detail = 'duplicate product ' || v_pid::text;
    end;
    v_n := v_n + 1;
  end loop;
  return jsonb_build_object('item_id', p_item_id, 'lines', v_n);
end;
$$;

create function public.admin_get_recipe(p_item_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  if not exists (select 1 from public.menu_items where id = p_item_id) then
    raise exception using errcode = 'P0002', message = 'ITEM_NOT_FOUND';
  end if;
  return jsonb_build_object('item_id', p_item_id, 'state', public._recipe_state(p_item_id),
    'lines', coalesce((select jsonb_agg(jsonb_build_object('product_id', rl.product_id, 'product', sp.name, 'qty', rl.qty, 'unit', rl.unit, 'storage_unit', sp.unit,
                'qty_storage', case when ru.dimension = pu.dimension then round(rl.qty * ru.to_base / pu.to_base, 6) end) order by rl.product_id)
                from public.recipe_lines rl join public.stock_products sp on sp.id = rl.product_id
                join public.stock_units ru on ru.code = rl.unit join public.stock_units pu on pu.code = sp.unit where rl.menu_item_id = p_item_id), '[]'::jsonb));
end;
$$;

-- Стоимость порции по ТЕКУЩИМ закупочным ценам (оценка; фактическая себестоимость продаж берётся из снимков unit_cost в движениях). complete = false, если у какого-то товара цены нет.
create function public.admin_recipe_cost(p_item_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_state text;
begin
  perform public._require_admin();
  if not exists (select 1 from public.menu_items where id = p_item_id) then
    raise exception using errcode = 'P0002', message = 'ITEM_NOT_FOUND';
  end if;
  v_state := public._recipe_state(p_item_id);
  if v_state <> 'ok' then
    return jsonb_build_object('item_id', p_item_id, 'state', v_state, 'cost', null, 'complete', false, 'lines', '[]'::jsonb);
  end if;
  return (select jsonb_build_object('item_id', p_item_id, 'state', 'ok', 'cost', round(sum(z.qty_storage * z.purchase_price), 2), 'complete', bool_and(z.purchase_price is not null),
                  'lines', jsonb_agg(jsonb_build_object('product_id', z.product_id, 'product', z.name, 'qty_storage', z.qty_storage, 'storage_unit', z.unit, 'purchase_price', z.purchase_price,
                                      'cost', round(z.qty_storage * z.purchase_price, 4)) order by z.product_id))
            from (select rl.product_id, sp.name, sp.unit, sp.purchase_price, round(rl.qty * ru.to_base / pu.to_base, 6) as qty_storage
                    from public.recipe_lines rl join public.stock_products sp on sp.id = rl.product_id
                    join public.stock_units ru on ru.code = rl.unit join public.stock_units pu on pu.code = sp.unit where rl.menu_item_id = p_item_id) z);
end;
$$;

-- ---------- Администратор: возврат пригодных продуктов и потери ----------
-- Возврат по заказу (после начала приготовления или возврат готового заказа): причина обязательна, по товару не больше списанного и ещё не возвращённого.
-- ПОРЯДОК БЛОКИРОВОК (общий с автоотменой): заказ → товары по id → подсчёт возвращённого → проведение; проверка «уже возвращено» атомарна.
-- Ключ p_op_key привязан к СОДЕРЖИМОМУ (заказ, строки, причина): повтор с тем же содержимым ничего не меняет (duplicate = true), тот же ключ с другим содержимым — IDEMPOTENCY_KEY_REUSED.
create function public.stock_return_selected(p_order_id bigint, p_op_key uuid, p_lines jsonb, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_reason text := btrim(coalesce(p_reason, ''));
  v_lines jsonb;
  v_hash text;
  r record;
  v_left numeric;
  v_cost numeric;
  v_name text;
begin
  perform public._require_admin();
  if length(v_reason) < 3 or length(v_reason) > 300 then
    raise exception using errcode = '22023', message = 'REASON_REQUIRED';
  end if;
  if p_op_key is null or p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) not between 1 and 40 then
    raise exception using errcode = '22023', message = 'INVALID_DATA';
  end if;
  if exists (select 1 from jsonb_array_elements(p_lines) e where jsonb_typeof(e) <> 'object' or public._json_int(e, 'product_id', 1, 2000000000) is null
                                                              or public._json_num(e, 'qty', -1000000000, 1000000000) is null or public._json_num(e, 'qty', -1000000000, 1000000000) <= 0
                                                              or not public._scale_ok(public._json_num(e, 'qty', -1000000000, 1000000000), 6)) then
    raise exception using errcode = '22023', message = 'INVALID_LINE';           -- в том числе количество с более чем 6 знаками (молча округлилось бы до нуля или другого значения)
  end if;
  select jsonb_agg(jsonb_build_object('p', z.product_id, 'q', trim_scale(z.qty)) order by z.product_id) into v_lines
    from (select public._json_int(e, 'product_id', 1, 2000000000) as product_id, sum(public._json_num(e, 'qty', -1000000000, 1000000000)) as qty
            from jsonb_array_elements(p_lines) e group by 1) z;
  v_hash := md5(jsonb_build_object('o', p_order_id, 'r', v_reason, 'l', v_lines)::text);
  if public._op_replay('return', p_op_key, v_hash) then
    return jsonb_build_object('order_id', p_order_id, 'duplicate', true);
  end if;
  perform 1 from public.orders where id = p_order_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'ORDER_NOT_FOUND';
  end if;
  if public._op_replay('return', p_op_key, v_hash) then            -- повторная проверка под блокировкой заказа: одновременный повтор уже мог провести возврат
    return jsonb_build_object('order_id', p_order_id, 'duplicate', true);
  end if;
  perform 1 from public.stock_products where id in (select (x ->> 'p')::bigint from jsonb_array_elements(v_lines) x) order by id for update;
  begin
    for r in select (x ->> 'p')::bigint as product_id, (x ->> 'q')::numeric as qty from jsonb_array_elements(v_lines) x order by 1 loop
      select p.name into v_name from public.stock_products p where p.id = r.product_id;
      if not found then
        raise exception using errcode = 'P0002', message = 'PRODUCT_NOT_FOUND', detail = r.product_id::text;
      end if;
      select coalesce(-sum(m.delta), 0) into v_left from public.stock_movements m where m.order_id = p_order_id and m.product_id = r.product_id and m.kind in ('sale', 'cancel', 'return');
      if r.qty > v_left then
        raise exception using errcode = 'P0001', message = 'RETURN_EXCEEDS', detail = format('%s: можно вернуть не больше %s', v_name, v_left);
      end if;
      select s.unit_cost into v_cost from public.stock_movements s where s.order_id = p_order_id and s.product_id = r.product_id and s.kind = 'sale' order by s.id limit 1;
      perform public._stock_post(r.product_id, r.qty, 'return', p_order_id, null, p_op_key, v_reason, v_cost, v_hash);
    end loop;
  exception when unique_violation then
    if public._op_replay('return', p_op_key, v_hash) then
      return jsonb_build_object('order_id', p_order_id, 'duplicate', true);
    end if;
    raise;
  end;
  return jsonb_build_object('order_id', p_order_id, 'duplicate', false);
end;
$$;

-- Потери (порча, брак, использованные в отменённом заказе продукты): причина обязательна, больше остатка списать нельзя, количество — не более 6 знаков.
-- Ключ p_op_key привязан к содержимому (товар, количество, причина, заказ): тот же ключ с другим содержимым — IDEMPOTENCY_KEY_REUSED.
create function public.stock_write_off(p_op_key uuid, p_product_id bigint, p_qty numeric, p_reason text, p_order_id bigint default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_reason text := btrim(coalesce(p_reason, ''));
  v_name text;
  v_unit text;
  v_have numeric;
  v_cost numeric;
  v_hash text;
begin
  perform public._require_admin();
  if length(v_reason) < 3 or length(v_reason) > 300 then
    raise exception using errcode = '22023', message = 'REASON_REQUIRED';
  end if;
  if p_op_key is null or p_qty is null or p_qty <= 0 or p_qty >= 1000000000 or not public._scale_ok(p_qty, 6) or round(p_qty, 6) = 0 then
    raise exception using errcode = '22023', message = 'INVALID_LINE';
  end if;
  v_hash := md5(jsonb_build_object('p', p_product_id, 'q', trim_scale(p_qty), 'r', v_reason, 'o', p_order_id)::text);
  if public._op_replay('loss', p_op_key, v_hash) then
    return jsonb_build_object('duplicate', true);
  end if;
  select p.name, p.unit, p.stock, p.purchase_price into v_name, v_unit, v_have, v_cost from public.stock_products p where p.id = p_product_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'PRODUCT_NOT_FOUND';
  end if;
  if public._op_replay('loss', p_op_key, v_hash) then              -- повторная проверка под блокировкой товара
    return jsonb_build_object('duplicate', true);
  end if;
  if p_qty > v_have then
    raise exception using errcode = 'P0001', message = 'INSUFFICIENT_STOCK', detail = format('%s: нужно %s %s, есть %s %s', v_name, p_qty, v_unit, v_have, v_unit);
  end if;
  begin
    perform public._stock_post(p_product_id, -p_qty, 'loss', p_order_id, null, p_op_key, v_reason, v_cost, v_hash);
  exception when unique_violation then
    if public._op_replay('loss', p_op_key, v_hash) then
      return jsonb_build_object('duplicate', true);
    end if;
    raise;
  end;
  return jsonb_build_object('duplicate', false, 'written_off', p_qty);
end;
$$;

-- ---------- Права на функции ----------
do $$
declare
  f record;
  v_internal text[] := array['_require_staff', '_recipe_state', '_need', '_order_pairs', '_stock_apply_sale', '_stock_cancel_before_cooking', '_trg_order_items_stock',
                             '_trg_order_void_stock', '_trg_station_cooking_mark', '_cooking_mark_guard', '_order_items_lock_guard', '_web_station_guard', '_order_source_guard'];
  v_client text[] := array['stock_check_items', 'order_stock_info', 'admin_set_recipe', 'admin_get_recipe', 'admin_recipe_cost', 'stock_return_selected', 'stock_write_off'];
begin
  for f in select p.proname, format('%I.%I(%s)', 'public', p.proname, pg_get_function_identity_arguments(p.oid)) as sig
             from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = any (v_internal || v_client) loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname = any (v_client) then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end;
$$;

-- ---------- Проверка результата внутри транзакции ----------
do $$
declare
  t text;
  f record;
  v_bad text[] := '{}';
  v_found integer := 0;
  v_internal text[] := array['_require_staff', '_recipe_state', '_need', '_order_pairs', '_stock_apply_sale', '_stock_cancel_before_cooking', '_trg_order_items_stock',
                             '_trg_order_void_stock', '_trg_station_cooking_mark', '_cooking_mark_guard', '_order_items_lock_guard', '_web_station_guard', '_order_source_guard'];
  v_client text[] := array['stock_check_items', 'order_stock_info', 'admin_set_recipe', 'admin_get_recipe', 'admin_recipe_cost', 'stock_return_selected', 'stock_write_off'];
begin
  foreach t in array array['recipe_lines', 'order_stock_ops'] loop
    if not (select relrowsecurity from pg_class where oid = ('public.' || t)::regclass) then v_bad := v_bad || (t || ': RLS выключен'); end if;
    if exists (select 1 from pg_policies where schemaname = 'public' and tablename = t) then v_bad := v_bad || (t || ': есть политики'); end if;
    if has_table_privilege('anon', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger') then v_bad := v_bad || (t || ': права у anon'); end if;
    if has_table_privilege('authenticated', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger') then v_bad := v_bad || (t || ': права у authenticated'); end if;
    if exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a where c.oid = ('public.' || t)::regclass and a.grantee = 0) then
      v_bad := v_bad || (t || ': права у PUBLIC');
    end if;
  end loop;
  for f in select p.oid, p.proname, p.proacl, p.proowner from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = any (v_internal || v_client) loop
    v_found := v_found + 1;
    if exists (select 1 from aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) a where a.grantee = 0) then v_bad := v_bad || (f.proname || ': EXECUTE у PUBLIC'); end if;
    if has_function_privilege('anon', f.oid, 'execute') then v_bad := v_bad || (f.proname || ': доступна anon'); end if;
    if f.proname = any (v_internal) and has_function_privilege('authenticated', f.oid, 'execute') then v_bad := v_bad || (f.proname || ': внутренняя функция доступна authenticated'); end if;
    if f.proname = any (v_client) and not has_function_privilege('authenticated', f.oid, 'execute') then v_bad := v_bad || (f.proname || ': недоступна authenticated'); end if;
  end loop;
  if v_found <> cardinality(v_internal) + cardinality(v_client) then v_bad := v_bad || ('создано функций ' || v_found || ' вместо ' || (cardinality(v_internal) + cardinality(v_client))); end if;
  foreach t in array array['order_items_b_stock', 'orders_b_void_stock', 'orders_a_guard_cooking_mark', 'order_stations_a_cooking_mark',
                           'order_items_a_lock_ins', 'order_items_a_lock_upd', 'order_stations_a_web_guard', 'orders_a_guard_source'] loop
    if not exists (select 1 from pg_trigger where tgname = t and tgenabled = 'O') then v_bad := v_bad || ('нет включённого триггера ' || t); end if;
  end loop;
  -- place_order и void_order не изменялись этой миграцией: тела не должны содержать вызовов склада
  if exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname in ('place_order', 'void_order') and (prosrc like '%_stock_%' or prosrc like '%stock_movements%')) then
    v_bad := v_bad || 'place_order или void_order содержат вызовы склада (они не должны меняться)';
  end if;
  if v_bad <> '{}' then
    raise exception 'ОСТАНОВЛЕНО (post-check внутри миграции 21): %', array_to_string(v_bad, '; ');
  end if;
end;
$$;

notify pgrst, 'reload schema';
commit;
