-- =====================================================================
-- 19. Склад: ядро — единицы измерения, категории, складские товары, поставщики и их контакты, неизменяемый журнал движений
-- Зависимости: 01–16 и 18 (в том числе поправка _slug_guard): используются _require_admin(), _touch_updated_at(), таблица ingredients.
-- Остаток складского товара меняет ТОЛЬКО функция _stock_post (блокирует строку товара, проверяет остаток, пишет движение с остатком «после»);
-- check (stock >= 0) делает отрицательный остаток невозможным на уровне базы. Журнал движений только добавляется: UPDATE, DELETE и TRUNCATE запрещены.
-- Все количества — numeric(18,6) (6 знаков), деньги — numeric (цена за единицу хранения numeric(14,4), суммы numeric(14,2)); float не используется.
-- Права: RLS без политик + REVOKE для PUBLIC, anon, authenticated на все таблицы, последовательности и функции; GRANT — только функциям администратора.
--   service_role не отзывается (как в 01–16: платформенный контур, ключ только на сервере). Клиентскому сайту склад недоступен вообще.
-- Один склад: несколько складов намеренно отложены (docs/WAREHOUSE.md, раздел «Ограничения»).
-- НЕ ПРИМЕНЯТЬ без отдельного разрешения; сначала — только на изолированной тестовой базе.
-- =====================================================================
begin;

-- ---------- Предусловия ----------
do $$
declare
  v_missing text[] := '{}';
  v_taken text[];
begin
  if to_regclass('public.menu_item_public') is null or to_regclass('public.ingredients') is null then v_missing := v_missing || 'миграция 18 (menu_item_public, ingredients)'; end if;
  if to_regprocedure('public._require_admin()') is null then v_missing := v_missing || '_require_admin() (18)'; end if;
  if to_regprocedure('public._touch_updated_at()') is null then v_missing := v_missing || '_touch_updated_at() (18)'; end if;
  if to_regprocedure('public._json_text(jsonb,text,integer)') is null or to_regprocedure('public._json_int(jsonb,text,integer,integer)') is null
     or to_regprocedure('public._json_bool(jsonb,text)') is null then v_missing := v_missing || '_json_*() (18)'; end if;
  if not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname = '_slug_guard' and prosrc like '%not (case v_kind%') then
    v_missing := v_missing || 'поправка _slug_guard() из итоговой версии 18';
  end if;
  if to_regclass('public.orders') is null or to_regclass('public.order_items') is null or to_regclass('public.profiles') is null then v_missing := v_missing || 'orders, order_items, profiles (01–16)'; end if;
  if to_regprocedure('public.is_active_admin()') is null or to_regprocedure('public.is_active_staff()') is null then v_missing := v_missing || 'is_active_admin(), is_active_staff()'; end if;
  if to_regprocedure('auth.uid()') is null then v_missing := v_missing || 'auth.uid()'; end if;
  if v_missing <> '{}' then
    raise exception 'ОСТАНОВЛЕНО: нет зависимостей: %', array_to_string(v_missing, ', ');
  end if;

  select array_agg(x) into v_taken from unnest(array['stock_units', 'stock_categories', 'stock_products', 'suppliers', 'supplier_contacts', 'stock_movements']) x
   where to_regclass('public.' || x) is not null;
  if v_taken is not null then
    raise exception 'ОСТАНОВЛЕНО: миграция 19 уже применена (или применена частично): таблицы %', array_to_string(v_taken, ', ');
  end if;
  select array_agg(proname::text) into v_taken from pg_proc
   where pronamespace = 'public'::regnamespace
     and proname in ('_unit_norm', '_unit_factor', '_unit_convert', '_scale_ok', 'convert_qty', '_append_only', '_stock_post', '_op_replay', '_product_unit_guard', '_json_num', 'admin_add_unit', 'admin_list_units',
                     'admin_save_stock_category', 'admin_list_stock_categories', 'admin_save_stock_product', 'stock_products_list', 'stock_product_history',
                     'stock_ledger_check', 'admin_save_supplier', 'admin_list_suppliers', 'admin_save_supplier_contact', 'admin_delete_supplier_contact');
  if v_taken is not null then
    raise exception 'ОСТАНОВЛЕНО: имена функций уже заняты: %', array_to_string(v_taken, ', ');
  end if;
end;
$$;

-- ---------- Единицы измерения и коэффициенты пересчёта ----------
-- to_base — сколько базовых единиц (г, мл, шт.) в одной единице; пересчёт возможен только внутри одной величины (масса, объём, штуки).
create table public.stock_units (
  code      text primary key check (code = lower(btrim(code)) and length(code) between 1 and 10 and code <> 'шт'),   -- код в нижнем регистре; «шт» (без точки) занято синонимом «шт.»
  dimension text not null check (dimension in ('mass', 'volume', 'count')),
  to_base   numeric(20, 9) not null check (to_base >= 0.000000001),
  sort      integer not null default 0
);
create unique index stock_units_base_idx on public.stock_units (dimension) where to_base = 1;   -- у каждой величины одна базовая единица
insert into public.stock_units (code, dimension, to_base, sort) values
  ('кг', 'mass', 1000, 1), ('г', 'mass', 1, 2), ('л', 'volume', 1000, 3), ('мл', 'volume', 1, 4), ('шт.', 'count', 1, 5);

-- Справочник единиц неизменяем: коэффициенты нельзя менять и единицы нельзя удалять (иначе тихо изменился бы смысл всей истории); новые единицы — только admin_add_unit.
-- Триггеры (создаются после функции _append_only ниже).

-- ---------- Категории складских товаров ----------
create table public.stock_categories (
  id         bigint generated always as identity primary key,
  name       text not null check (name = btrim(name) and length(name) between 1 and 50),
  sort       integer not null default 0 check (sort between -100000 and 100000),
  active     boolean not null default true,
  created_at timestamptz not null default now()
);
create unique index stock_categories_name_key on public.stock_categories (lower(name));

-- ---------- Складские товары (ингредиенты склада) ----------
-- unit — единица ХРАНЕНИЯ остатка (одна на товар, после первого движения не меняется); catalog_ingredient_id — связь с описательным составом каталога (18), только справочно.
-- purchase_price — закупочная цена за единицу хранения: задаётся поступлениями или admin_set_purchase_price (миграция 20); клиентам и сайту не раскрывается.
create table public.stock_products (
  id                    bigint generated always as identity primary key,
  name                  text not null check (name = btrim(name) and length(name) between 1 and 100),
  category_id           bigint references public.stock_categories (id) on delete set null,
  unit                  text not null references public.stock_units (code) on update restrict on delete restrict,
  purchase_price        numeric(18, 8) check (purchase_price >= 0),   -- за единицу ХРАНЕНИЯ; 8 знаков: цена за кг при хранении в г не теряет точность
  min_stock             numeric(18, 6) not null default 0 check (min_stock >= 0),
  stock                 numeric(18, 6) not null default 0 check (stock >= 0),
  active                boolean not null default true,
  catalog_ingredient_id text references public.ingredients (id) on delete set null,
  note                  text not null default '' check (length(note) <= 300),
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now()
);
create unique index stock_products_name_key on public.stock_products (lower(name));
create index stock_products_category_idx on public.stock_products (category_id);
create index stock_products_ingredient_idx on public.stock_products (catalog_ingredient_id) where catalog_ingredient_id is not null;
create trigger stock_products_b_touch before update on public.stock_products for each row execute function public._touch_updated_at();

-- ---------- Поставщики и контакты ----------
create table public.suppliers (
  id         bigint generated always as identity primary key,
  name       text not null check (name = btrim(name) and length(name) between 1 and 100),
  comment    text not null default '' check (length(comment) <= 500),
  active     boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index suppliers_name_key on public.suppliers (lower(name));
create trigger suppliers_b_touch before update on public.suppliers for each row execute function public._touch_updated_at();

create table public.supplier_contacts (
  id          bigint generated always as identity primary key,
  supplier_id bigint not null references public.suppliers (id) on delete cascade,
  kind        text not null check (kind in ('person', 'phone', 'email', 'address', 'other')),
  value       text not null check (length(btrim(value)) between 1 and 200),
  note        text not null default '' check (length(note) <= 200),
  created_at  timestamptz not null default now()
);
create index supplier_contacts_supplier_idx on public.supplier_contacts (supplier_id);

-- ---------- Журнал движений (только добавление) ----------
-- delta — изменение остатка, balance_after — остаток ПОСЛЕ движения (для проверки журнала), unit_cost — снимок закупочной цены за единицу хранения на момент операции.
-- order_id — номер заказа БЕЗ внешнего ключа (иначе admin_purge_order из миграции 10 не смог бы удалить заказ); actor — без внешнего ключа (журнал не должен меняться при удалении пользователей).
create table public.stock_movements (
  id            bigint generated always as identity primary key,
  product_id    bigint not null references public.stock_products (id) on delete restrict,
  delta         numeric(18, 6) not null check (delta <> 0),
  balance_after numeric(18, 6) not null check (balance_after >= 0),
  kind          text not null check (kind in ('receipt', 'receipt_cancel', 'sale', 'cancel', 'return', 'loss', 'count', 'adjust')),
  order_id      bigint,
  ref_id        bigint,
  op_key        uuid,
  reason        text not null check (length(btrim(reason)) >= 3),                                    -- у каждого движения есть причина (системная, если действие автоматическое)
  unit_cost     numeric(18, 8) check (unit_cost >= 0),                                               -- NULL — у товара не было закупочной цены на момент операции
  actor         uuid,
  actor_kind    text not null check (actor_kind in ('user', 'system')),                              -- 'system' — действие без пользователя (служебный вызов, обслуживание)
  op_hash       text,                                                                                -- отпечаток содержимого операции: тот же ключ с другим содержимым — ошибка, а не «повтор»
  created_at    timestamptz not null default now(),
  constraint stock_movements_actor_chk check ((actor is not null and actor_kind = 'user') or (actor is null and actor_kind = 'system')),
  constraint stock_movements_op_chk check ((op_key is null) = (op_hash is null))
);
create index stock_movements_product_idx on public.stock_movements (product_id, id desc);
create index stock_movements_order_idx on public.stock_movements (order_id) where order_id is not null;
create index stock_movements_ref_idx on public.stock_movements (kind, ref_id) where ref_id is not null;
create unique index stock_movements_op_key_idx on public.stock_movements (kind, op_key, product_id) where op_key is not null;   -- защита от повторного выполнения операции

alter table public.stock_units         enable row level security;
alter table public.stock_categories    enable row level security;
alter table public.stock_products      enable row level security;
alter table public.suppliers           enable row level security;
alter table public.supplier_contacts   enable row level security;
alter table public.stock_movements     enable row level security;
-- Политик нет намеренно: клиентские роли не читают и не пишут эти таблицы напрямую, только функции администратора ниже.

revoke all on table public.stock_units, public.stock_categories, public.stock_products, public.suppliers, public.supplier_contacts, public.stock_movements
  from public, anon, authenticated;
revoke all on sequence public.stock_categories_id_seq, public.stock_products_id_seq, public.suppliers_id_seq, public.supplier_contacts_id_seq, public.stock_movements_id_seq
  from public, anon, authenticated;

-- ---------- Внутренние функции ----------
create function public._unit_norm(p text) returns text
language sql immutable set search_path = '' as $$
  select case lower(btrim(p)) when 'шт' then 'шт.' else lower(btrim(p)) end;   -- регистр и пробелы не важны; «шт» = «шт.»
$$;

-- Точный коэффициент пересчёта «из единицы → в единицу» (без округления); разные величины — ошибка
create function public._unit_factor(p_from text, p_to text) returns numeric
language plpgsql stable security definer set search_path = '' as $$
declare
  a public.stock_units;
  b public.stock_units;
begin
  select * into a from public.stock_units where code = public._unit_norm(p_from);
  select * into b from public.stock_units where code = public._unit_norm(p_to);
  if a.code is null or b.code is null then
    raise exception using errcode = '22023', message = 'UNKNOWN_UNIT', detail = coalesce(p_from, '') || '→' || coalesce(p_to, '');
  end if;
  if a.dimension <> b.dimension then
    raise exception using errcode = '22023', message = 'UNIT_MISMATCH', detail = a.code || '→' || b.code;
  end if;
  return a.to_base / b.to_base;
end;
$$;

-- Точный пересчёт «значение × коэффициент_из / коэффициент_в»: умножение ДО деления (результат точен, если он конечная десятичная дробь), одно округление до p_scale знаков.
-- Разные величины — UNIT_MISMATCH, неизвестная единица — UNKNOWN_UNIT. Для цены за единицу: цена за единицу хранения = _unit_convert(цена_за_единицу_документа, хранение, документ, 8).
create function public._unit_convert(p_value numeric, p_from text, p_to text, p_scale integer) returns numeric
language plpgsql stable security definer set search_path = '' as $$
declare
  a public.stock_units;
  b public.stock_units;
begin
  select * into a from public.stock_units where code = public._unit_norm(p_from);
  select * into b from public.stock_units where code = public._unit_norm(p_to);
  if a.code is null or b.code is null then
    raise exception using errcode = '22023', message = 'UNKNOWN_UNIT', detail = coalesce(p_from, '') || '→' || coalesce(p_to, '');
  end if;
  if a.dimension <> b.dimension then
    raise exception using errcode = '22023', message = 'UNIT_MISMATCH', detail = a.code || '→' || b.code;
  end if;
  return round(p_value * a.to_base / b.to_base, p_scale);
end;
$$;

-- Пересчёт количества с округлением до 6 знаков (для одиночных значений; расход заказа суммируется точно и округляется один раз — миграция 21)
create function public.convert_qty(p_qty numeric, p_from text, p_to text) returns numeric
language sql stable security definer set search_path = '' as $$
  select public._unit_convert(p_qty, p_from, p_to, 6);
$$;

-- Строгая точность ввода: значение не должно иметь больше p_scale знаков после запятой (иначе оно молча округлилось бы при записи)
create function public._scale_ok(p_value numeric, p_scale integer) returns boolean
language sql immutable set search_path = '' as $$
  select p_value is not null and p_value = round(p_value, p_scale);
$$;

create function public._append_only() returns trigger
language plpgsql set search_path = '' as $$
begin
  raise exception using errcode = '42501', message = case tg_table_name when 'stock_movements' then 'LEDGER_IS_APPEND_ONLY' when 'stock_units' then 'UNITS_ARE_IMMUTABLE' else 'HISTORY_IS_APPEND_ONLY' end;
end;
$$;
create trigger stock_units_a_no_change before update or delete on public.stock_units for each row execute function public._append_only();
create trigger stock_units_a_no_truncate before truncate on public.stock_units for each statement execute function public._append_only();
create trigger stock_movements_a_no_change before update or delete on public.stock_movements for each row execute function public._append_only();
create trigger stock_movements_a_no_truncate before truncate on public.stock_movements for each statement execute function public._append_only();

-- Числовое значение из JSON (число, не строка) с проверкой формата и диапазона; отсутствие или null → NULL
create function public._json_num(p jsonb, k text, p_lo numeric, p_hi numeric) returns numeric
language plpgsql immutable set search_path = '' as $$
declare
  v jsonb;
  n numeric;
begin
  if p is null or jsonb_typeof(p) <> 'object' then
    raise exception using errcode = '22023', message = 'INVALID_DATA';
  end if;
  v := p -> k;
  if v is null or jsonb_typeof(v) = 'null' then
    return null;
  end if;
  if jsonb_typeof(v) <> 'number' or (p ->> k) !~ '^-?[0-9]{1,12}(\.[0-9]{1,9})?$' then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = k;
  end if;
  n := (p ->> k)::numeric;
  if n < p_lo or n > p_hi then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = k;
  end if;
  return n;
end;
$$;

-- ЕДИНСТВЕННОЕ место изменения остатка. Строка товара блокируется до проверки (два одновременных списания не пройдут оба «по старому остатку»);
-- нехватка — INSUFFICIENT_STOCK, в detail только НАЗВАНИЕ товара (количества кассиру не раскрываются; администратор видит их в своих функциях).
-- Нулевое движение (после округления до 6 знаков) не записывается. Вызывающие функции блокируют несколько товаров в одном порядке (по id).
-- Автор: auth.uid() (actor_kind = 'user'); если пользователя нет (служебный вызов) — actor_kind = 'system'. Причина обязательна: если вызывающий её не передал,
-- подставляется системная причина по виду движения (ссылка на заказ или документ — в order_id / ref_id).
-- p_op_hash — отпечаток содержимого операции (обязателен вместе с p_op_key): тот же ключ с другим содержимым распознаёт _op_replay.
create function public._stock_post(p_product bigint, p_delta numeric, p_kind text, p_order bigint, p_ref bigint, p_op_key uuid, p_reason text, p_unit_cost numeric,
                                   p_op_hash text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_name text;
  v_have numeric;
  v_delta numeric := round(p_delta, 6);
  v_new numeric;
  v_uid uuid := auth.uid();
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  select p.name, p.stock into v_name, v_have from public.stock_products p where p.id = p_product for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'PRODUCT_NOT_FOUND', detail = p_product::text;
  end if;
  if v_delta = 0 then
    return;
  end if;
  v_new := v_have + v_delta;
  if v_new < 0 then
    raise exception using errcode = 'P0001', message = 'INSUFFICIENT_STOCK', detail = v_name;
  end if;
  if v_reason is null then
    v_reason := case p_kind
      when 'sale' then 'продажа по заказу №' || coalesce(p_order::text, '?')
      when 'cancel' then 'автоматический возврат: заказ №' || coalesce(p_order::text, '?') || ' отменён до начала приготовления'
      when 'return' then 'возврат по заказу №' || coalesce(p_order::text, '?')
      when 'receipt' then 'приход по накладной №' || coalesce(p_ref::text, '?')
      when 'receipt_cancel' then 'отмена приёмки по накладной №' || coalesce(p_ref::text, '?')
      when 'count' then 'корректировка по инвентаризации №' || coalesce(p_ref::text, '?')
      when 'loss' then 'списание потерь'
      else 'корректировка остатка' end;
  end if;
  update public.stock_products set stock = v_new where id = p_product;
  insert into public.stock_movements (product_id, delta, balance_after, kind, order_id, ref_id, op_key, op_hash, reason, unit_cost, actor, actor_kind)
  values (p_product, v_delta, v_new, p_kind, p_order, p_ref, p_op_key, case when p_op_key is not null then coalesce(p_op_hash, 'direct') end, v_reason, p_unit_cost, v_uid, case when v_uid is null then 'system' else 'user' end);
end;
$$;

-- Повтор операции по ключу. Нет движений с таким (вид, ключ) → false (выполнять). Есть и отпечаток совпал → true (повтор, ничего не менять).
-- Есть, но отпечаток другой → IDEMPOTENCY_KEY_REUSED: ключ уже использован для другого содержимого (другой заказ, товар, количество или причина).
create function public._op_replay(p_kind text, p_key uuid, p_hash text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  v_hash text;
begin
  select m.op_hash into v_hash from public.stock_movements m where m.kind = p_kind and m.op_key = p_key order by m.id limit 1;
  if not found then
    return false;
  end if;
  if v_hash is distinct from p_hash then
    raise exception using errcode = '23505', message = 'IDEMPOTENCY_KEY_REUSED', detail = p_kind;
  end if;
  return true;
end;
$$;

-- Единицу хранения нельзя менять, пока на товар что-то ссылается: движения (UNIT_LOCKED), рецептуры, черновики накладных и инвентаризаций (UNIT_IN_USE).
-- Защита в базе (триггер), а не только в функции; таблицы миграций 20–22 проверяются динамически (если миграция ещё не применена — пропускается).
create function public._product_unit_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_used boolean;
begin
  if exists (select 1 from public.stock_movements m where m.product_id = old.id) then
    raise exception using errcode = 'P0001', message = 'UNIT_LOCKED', detail = old.name;
  end if;
  if to_regclass('public.recipe_lines') is not null then
    execute 'select exists (select 1 from public.recipe_lines where product_id = $1)' into v_used using old.id;
    if v_used then
      raise exception using errcode = 'P0001', message = 'UNIT_IN_USE', detail = old.name || ': есть рецептуры';
    end if;
  end if;
  if to_regclass('public.stock_receipt_lines') is not null then
    execute 'select exists (select 1 from public.stock_receipt_lines l join public.stock_receipts r on r.id = l.receipt_id where l.product_id = $1 and r.status = ''draft'')' into v_used using old.id;
    if v_used then
      raise exception using errcode = 'P0001', message = 'UNIT_IN_USE', detail = old.name || ': есть черновик накладной';
    end if;
  end if;
  if to_regclass('public.stock_count_lines') is not null then
    execute 'select exists (select 1 from public.stock_count_lines l join public.stock_counts c on c.id = l.count_id where l.product_id = $1 and c.status = ''draft'')' into v_used using old.id;
    if v_used then
      raise exception using errcode = 'P0001', message = 'UNIT_IN_USE', detail = old.name || ': есть черновик инвентаризации';
    end if;
  end if;
  return new;
end;
$$;
create trigger stock_products_a_unit_guard before update of unit on public.stock_products
  for each row when (old.unit is distinct from new.unit) execute function public._product_unit_guard();

-- ---------- Функции администратора: единицы, категории, товары ----------
create function public.admin_add_unit(p_code text, p_dimension text, p_to_base numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public._require_admin();
  -- строго: код — в нижнем регистре, без пробелов по краям, не «шт» (занято синонимом «шт.»); коэффициент — не более 9 знаков после запятой и не меньше 0.000000001
  if p_code is null or p_code <> lower(btrim(p_code)) or length(p_code) not between 1 and 10 or p_code = 'шт' or p_dimension is null or p_dimension not in ('mass', 'volume', 'count')
     or p_to_base is null or p_to_base < 0.000000001 or p_to_base >= 1000000000 or not public._scale_ok(p_to_base, 9) then
    raise exception using errcode = '22023', message = 'INVALID_DATA';
  end if;
  begin
    insert into public.stock_units (code, dimension, to_base, sort) values (p_code, p_dimension, p_to_base, 100);
  exception when unique_violation then
    raise exception using errcode = '23505', message = 'UNIT_EXISTS';        -- такая единица уже есть или у величины уже есть базовая единица
  end;
  return jsonb_build_object('code', p_code);
end;
$$;

create function public.admin_list_units() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('code', u.code, 'dimension', u.dimension, 'to_base', u.to_base) order by u.sort, u.code), '[]'::jsonb) from public.stock_units u);
end;
$$;

create function public.admin_save_stock_category(p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_id bigint;
  v_name text;
  v_sort integer;
  v_active boolean;
begin
  perform public._require_admin();
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    raise exception using errcode = '22023', message = 'INVALID_DATA';
  end if;
  v_name := nullif(public._json_text(p_data, 'name', 50), '');
  v_sort := public._json_int(p_data, 'sort', -100000, 100000);
  v_active := public._json_bool(p_data, 'active');
  begin
    if p_id is null then
      if v_name is null then
        raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'name';
      end if;
      insert into public.stock_categories (name, sort, active) values (v_name, coalesce(v_sort, 0), coalesce(v_active, true)) returning id into v_id;
    else
      update public.stock_categories set name = coalesce(v_name, name), sort = coalesce(v_sort, sort), active = coalesce(v_active, active) where id = p_id returning id into v_id;
      if v_id is null then
        raise exception using errcode = 'P0002', message = 'CATEGORY_NOT_FOUND';
      end if;
    end if;
  exception when unique_violation then
    raise exception using errcode = '23505', message = 'CATEGORY_NAME_TAKEN';
  end;
  return jsonb_build_object('category_id', v_id);
end;
$$;

create function public.admin_list_stock_categories() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'sort', c.sort, 'active', c.active,
                    'products', (select count(*) from public.stock_products p where p.category_id = c.id)) order by c.sort, c.name), '[]'::jsonb)
            from public.stock_categories c);
end;
$$;

-- Создание: обязательны name и unit. Изменение: только переданные поля; единицу хранения нельзя менять после первого движения (UNIT_LOCKED).
-- Закупочная цена здесь НЕ редактируется: она появляется из поступлений или admin_set_purchase_price (миграция 20) и ведёт историю.
create function public.admin_save_stock_product(p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_id bigint;
  v_name text;
  v_unit text;
  v_cat bigint;
  v_min numeric;
  v_active boolean;
  v_ing text;
  v_note text;
  v_old public.stock_products;
begin
  perform public._require_admin();
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    raise exception using errcode = '22023', message = 'INVALID_DATA';
  end if;
  v_name := nullif(public._json_text(p_data, 'name', 100), '');
  v_unit := nullif(public._json_text(p_data, 'unit', 10), '');
  v_cat := public._json_int(p_data, 'category_id', 1, 2000000000);
  v_min := public._json_num(p_data, 'min_stock', 0, 1000000000);
  if v_min is not null and not public._scale_ok(v_min, 6) then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'min_stock: не более 6 знаков после запятой';
  end if;
  v_active := public._json_bool(p_data, 'active');
  v_ing := nullif(public._json_text(p_data, 'catalog_ingredient_id', 40), '');
  v_note := public._json_text(p_data, 'note', 300);
  if v_unit is not null then
    v_unit := public._unit_norm(v_unit);
    if not exists (select 1 from public.stock_units where code = v_unit) then
      raise exception using errcode = '22023', message = 'UNKNOWN_UNIT', detail = v_unit;
    end if;
  end if;
  if v_cat is not null and not exists (select 1 from public.stock_categories where id = v_cat) then
    raise exception using errcode = 'P0002', message = 'CATEGORY_NOT_FOUND';
  end if;
  if v_ing is not null and not exists (select 1 from public.ingredients where id = v_ing) then
    raise exception using errcode = 'P0002', message = 'INGREDIENT_NOT_FOUND', detail = v_ing;
  end if;
  begin
    if p_id is null then
      if v_name is null or v_unit is null then
        raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'name, unit';
      end if;
      insert into public.stock_products (name, category_id, unit, min_stock, active, catalog_ingredient_id, note)
      values (v_name, v_cat, v_unit, coalesce(v_min, 0), coalesce(v_active, true), v_ing, coalesce(v_note, '')) returning id into v_id;
    else
      select * into v_old from public.stock_products where id = p_id for update;
      if not found then
        raise exception using errcode = 'P0002', message = 'PRODUCT_NOT_FOUND';
      end if;
      -- смена единицы при наличии движений, рецептур или черновиков отклоняется триггером stock_products_a_unit_guard (UNIT_LOCKED / UNIT_IN_USE)
      update public.stock_products
         set name = coalesce(v_name, name), unit = coalesce(v_unit, unit),
             category_id = case when p_data ? 'category_id' then v_cat else category_id end,
             min_stock = coalesce(v_min, min_stock), active = coalesce(v_active, active),
             catalog_ingredient_id = case when p_data ? 'catalog_ingredient_id' then v_ing else catalog_ingredient_id end,
             note = coalesce(v_note, note)
       where id = p_id returning id into v_id;
    end if;
  exception when unique_violation then
    raise exception using errcode = '23505', message = 'PRODUCT_NAME_TAKEN';
  end;
  return jsonb_build_object('product_id', v_id);
end;
$$;

create function public.stock_products_list(p_only_low boolean default false) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'category_id', p.category_id, 'category', c.name, 'unit', p.unit,
                    'purchase_price', p.purchase_price, 'min_stock', p.min_stock, 'stock', p.stock, 'active', p.active,
                    'low', (p.min_stock > 0 and p.stock <= p.min_stock), 'catalog_ingredient_id', p.catalog_ingredient_id, 'note', p.note) order by p.name), '[]'::jsonb)
            from public.stock_products p left join public.stock_categories c on c.id = p.category_id
           where not coalesce(p_only_low, false) or (p.min_stock > 0 and p.stock <= p.min_stock));
end;
$$;

create function public.stock_product_history(p_product bigint, p_limit integer default 200) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  if not exists (select 1 from public.stock_products where id = p_product) then
    raise exception using errcode = 'P0002', message = 'PRODUCT_NOT_FOUND';
  end if;
  return (select coalesce(jsonb_agg(x order by (x ->> 'id')::bigint desc), '[]'::jsonb)
            from (select jsonb_build_object('id', m.id, 'created_at', m.created_at, 'delta', m.delta, 'balance_after', m.balance_after, 'kind', m.kind, 'order_id', m.order_id,
                         'ref_id', m.ref_id, 'reason', m.reason, 'unit_cost', m.unit_cost, 'actor_name', pr.full_name, 'actor_kind', m.actor_kind) as x
                    from public.stock_movements m left join public.profiles pr on pr.id = m.actor
                   where m.product_id = p_product order by m.id desc limit least(greatest(coalesce(p_limit, 200), 1), 1000)) t);
end;
$$;

-- Сверка журнала и остатков: возвращает ТОЛЬКО расхождения (пустой массив = всё сходится)
create function public.stock_ledger_check() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('product_id', p.id, 'name', p.name, 'stock', p.stock, 'ledger', coalesce(s.total, 0), 'last_balance', l.balance_after)
                           order by p.id), '[]'::jsonb)
            from public.stock_products p
            left join (select product_id, sum(delta) as total from public.stock_movements group by product_id) s on s.product_id = p.id
            left join lateral (select m.balance_after from public.stock_movements m where m.product_id = p.id order by m.id desc limit 1) l on true
           where p.stock <> coalesce(s.total, 0) or (l.balance_after is not null and l.balance_after <> p.stock));
end;
$$;

-- ---------- Функции администратора: поставщики ----------
create function public.admin_save_supplier(p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_id bigint;
  v_name text;
  v_comment text;
  v_active boolean;
begin
  perform public._require_admin();
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    raise exception using errcode = '22023', message = 'INVALID_DATA';
  end if;
  v_name := nullif(public._json_text(p_data, 'name', 100), '');
  v_comment := public._json_text(p_data, 'comment', 500);
  v_active := public._json_bool(p_data, 'active');
  begin
    if p_id is null then
      if v_name is null then
        raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'name';
      end if;
      insert into public.suppliers (name, comment, active) values (v_name, coalesce(v_comment, ''), coalesce(v_active, true)) returning id into v_id;
    else
      update public.suppliers set name = coalesce(v_name, name), comment = coalesce(v_comment, comment), active = coalesce(v_active, active) where id = p_id returning id into v_id;
      if v_id is null then
        raise exception using errcode = 'P0002', message = 'SUPPLIER_NOT_FOUND';
      end if;
    end if;
  exception when unique_violation then
    raise exception using errcode = '23505', message = 'SUPPLIER_NAME_TAKEN';
  end;
  return jsonb_build_object('supplier_id', v_id);
end;
$$;

create function public.admin_save_supplier_contact(p_supplier_id bigint, p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_id bigint;
  v_kind text;
  v_value text;
  v_note text;
begin
  perform public._require_admin();
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    raise exception using errcode = '22023', message = 'INVALID_DATA';
  end if;
  if not exists (select 1 from public.suppliers where id = p_supplier_id) then
    raise exception using errcode = 'P0002', message = 'SUPPLIER_NOT_FOUND';
  end if;
  v_kind := nullif(public._json_text(p_data, 'kind', 20), '');
  v_value := nullif(public._json_text(p_data, 'value', 200), '');
  v_note := public._json_text(p_data, 'note', 200);
  if v_kind is not null and v_kind not in ('person', 'phone', 'email', 'address', 'other') then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'kind';
  end if;
  if p_id is null then
    if v_kind is null or v_value is null then
      raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'kind, value';
    end if;
    insert into public.supplier_contacts (supplier_id, kind, value, note) values (p_supplier_id, v_kind, v_value, coalesce(v_note, '')) returning id into v_id;
  else
    update public.supplier_contacts set kind = coalesce(v_kind, kind), value = coalesce(v_value, value), note = coalesce(v_note, note)
     where id = p_id and supplier_id = p_supplier_id returning id into v_id;
    if v_id is null then
      raise exception using errcode = 'P0002', message = 'CONTACT_NOT_FOUND';
    end if;
  end if;
  return jsonb_build_object('contact_id', v_id);
end;
$$;

create function public.admin_delete_supplier_contact(p_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_count integer;
begin
  perform public._require_admin();
  delete from public.supplier_contacts where id = p_id;
  get diagnostics v_count = row_count;
  if v_count = 0 then
    raise exception using errcode = 'P0002', message = 'CONTACT_NOT_FOUND';
  end if;
  return jsonb_build_object('deleted', true);
end;
$$;

create function public.admin_list_suppliers() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'comment', s.comment, 'active', s.active,
                    'contacts', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'kind', c.kind, 'value', c.value, 'note', c.note) order by c.id)
                                            from public.supplier_contacts c where c.supplier_id = s.id), '[]'::jsonb)) order by s.name), '[]'::jsonb)
            from public.suppliers s);
end;
$$;

-- ---------- Права на функции: отзыв у PUBLIC, anon, authenticated; GRANT authenticated — только функциям администратора ----------
do $$
declare
  f record;
  v_internal text[] := array['_unit_norm', '_unit_factor', '_unit_convert', '_scale_ok', 'convert_qty', '_append_only', '_stock_post', '_op_replay', '_product_unit_guard', '_json_num'];
  v_admin text[] := array['admin_add_unit', 'admin_list_units', 'admin_save_stock_category', 'admin_list_stock_categories', 'admin_save_stock_product', 'stock_products_list',
                          'stock_product_history', 'stock_ledger_check', 'admin_save_supplier', 'admin_list_suppliers', 'admin_save_supplier_contact', 'admin_delete_supplier_contact'];
begin
  for f in select p.proname, format('%I.%I(%s)', 'public', p.proname, pg_get_function_identity_arguments(p.oid)) as sig
             from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = any (v_internal || v_admin) loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname = any (v_admin) then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end;
$$;

-- ---------- Проверка результата внутри транзакции: при несоответствии миграция откатывается ----------
do $$
declare
  t text;
  f record;
  v_bad text[] := '{}';
  v_found integer := 0;
  v_internal text[] := array['_unit_norm', '_unit_factor', '_unit_convert', '_scale_ok', 'convert_qty', '_append_only', '_stock_post', '_op_replay', '_product_unit_guard', '_json_num'];
  v_admin text[] := array['admin_add_unit', 'admin_list_units', 'admin_save_stock_category', 'admin_list_stock_categories', 'admin_save_stock_product', 'stock_products_list',
                          'stock_product_history', 'stock_ledger_check', 'admin_save_supplier', 'admin_list_suppliers', 'admin_save_supplier_contact', 'admin_delete_supplier_contact'];
begin
  foreach t in array array['stock_units', 'stock_categories', 'stock_products', 'suppliers', 'supplier_contacts', 'stock_movements'] loop
    if not (select relrowsecurity from pg_class where oid = ('public.' || t)::regclass) then v_bad := v_bad || (t || ': RLS выключен'); end if;
    if exists (select 1 from pg_policies where schemaname = 'public' and tablename = t) then v_bad := v_bad || (t || ': есть политики'); end if;
    if has_table_privilege('anon', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger') then v_bad := v_bad || (t || ': права у anon'); end if;
    if has_table_privilege('authenticated', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger') then v_bad := v_bad || (t || ': права у authenticated'); end if;
    if exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a where c.oid = ('public.' || t)::regclass and a.grantee = 0) then
      v_bad := v_bad || (t || ': права у PUBLIC');
    end if;
  end loop;
  foreach t in array array['stock_categories_id_seq', 'stock_products_id_seq', 'suppliers_id_seq', 'supplier_contacts_id_seq', 'stock_movements_id_seq'] loop
    if has_sequence_privilege('anon', 'public.' || t, 'usage,select,update') or has_sequence_privilege('authenticated', 'public.' || t, 'usage,select,update') then
      v_bad := v_bad || (t || ': права у клиентов');
    end if;
  end loop;
  for f in select p.oid, p.proname, p.proacl, p.proowner from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = any (v_internal || v_admin) loop
    v_found := v_found + 1;
    if exists (select 1 from aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) a where a.grantee = 0) then v_bad := v_bad || (f.proname || ': EXECUTE у PUBLIC'); end if;
    if has_function_privilege('anon', f.oid, 'execute') then v_bad := v_bad || (f.proname || ': доступна anon'); end if;
    if f.proname = any (v_internal) and has_function_privilege('authenticated', f.oid, 'execute') then v_bad := v_bad || (f.proname || ': внутренняя функция доступна authenticated'); end if;
    if f.proname = any (v_admin) and not has_function_privilege('authenticated', f.oid, 'execute') then v_bad := v_bad || (f.proname || ': недоступна authenticated'); end if;
  end loop;
  if v_found <> cardinality(v_internal) + cardinality(v_admin) then v_bad := v_bad || ('создано функций ' || v_found || ' вместо ' || (cardinality(v_internal) + cardinality(v_admin))); end if;
  if (select count(*) from public.stock_units) <> 5 then v_bad := v_bad || 'справочник единиц: не 5 строк'; end if;
  if (select count(*) from pg_trigger where tgrelid = 'public.stock_movements'::regclass and not tgisinternal) <> 2 then v_bad := v_bad || 'у журнала движений не 2 защитных триггера'; end if;
  if (select count(*) from pg_trigger where tgrelid = 'public.stock_units'::regclass and not tgisinternal) <> 2 then v_bad := v_bad || 'у справочника единиц не 2 защитных триггера'; end if;
  if not exists (select 1 from pg_trigger where tgrelid = 'public.stock_products'::regclass and tgname = 'stock_products_a_unit_guard' and tgenabled = 'O') then v_bad := v_bad || 'нет триггера stock_products_a_unit_guard'; end if;
  if v_bad <> '{}' then
    raise exception 'ОСТАНОВЛЕНО (post-check внутри миграции 19): %', array_to_string(v_bad, '; ');
  end if;
end;
$$;

notify pgrst, 'reload schema';
commit;
