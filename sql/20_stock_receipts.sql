-- =====================================================================
-- 20. Закупки и приёмка: приходные накладные (черновик → подтверждена → отменена), позиции, история закупочных цен
-- Зависимости: 19 (stock_products, suppliers, stock_units, _stock_post, _unit_convert, _scale_ok, _op_replay, _json_num, _append_only, _product_unit_guard) и 18 (_require_admin, _json_*).
-- Эта миграция ЗАМЕНЯЕТ функцию _product_unit_guard() из миграции 19 (create or replace; файл миграции 19 не меняется): к прежним проверкам добавлена охрана смены единицы товара
-- при минимальном остатке, закупочной цене и истории цен (UNIT_IN_USE) — иначе число «5 кг» или цена «2500 за кг» молча получили бы другой смысл.
-- Остаток меняют ТОЛЬКО подтверждение и отмена приёмки, через _stock_post в одной транзакции: повторное подтверждение или отмена ничего не меняют,
-- подтверждённая накладная неизменяема (триггеры), удалить накладную нельзя. Поступление пишет движение 'receipt', отмена — 'receipt_cancel' (ничего не стирается).
-- Деньги: цена за единицу документа numeric(14,4), цена за единицу ХРАНЕНИЯ numeric(18,8) (не теряет точность при хранении в г/мл), суммы numeric(14,2). Долги поставщикам и бухгалтерия НЕ вводятся.
-- Права: как в 19 (RLS без политик, REVOKE PUBLIC/anon/authenticated, GRANT authenticated только функциям администратора).
-- НЕ ПРИМЕНЯТЬ без отдельного разрешения; сначала — только на изолированной тестовой базе.
-- =====================================================================
begin;

-- ---------- Предусловия ----------
do $$
declare
  v_missing text[] := '{}';
  v_taken text[];
begin
  if to_regclass('public.stock_products') is null or to_regclass('public.suppliers') is null or to_regclass('public.stock_movements') is null or to_regclass('public.stock_units') is null then
    v_missing := v_missing || 'миграция 19 (stock_products, suppliers, stock_movements, stock_units)';
  end if;
  if to_regprocedure('public._stock_post(bigint,numeric,text,bigint,bigint,uuid,text,numeric,text)') is null then v_missing := v_missing || '_stock_post() (19)'; end if;
  if to_regprocedure('public._unit_factor(text,text)') is null or to_regprocedure('public._json_num(jsonb,text,numeric,numeric)') is null then v_missing := v_missing || '_unit_factor(), _json_num() (19)'; end if;
  if to_regprocedure('public._append_only()') is null then v_missing := v_missing || '_append_only() (19)'; end if;
  if to_regprocedure('public._unit_convert(numeric,text,text,integer)') is null or to_regprocedure('public._scale_ok(numeric,integer)') is null
     or to_regprocedure('public._op_replay(text,uuid,text)') is null then v_missing := v_missing || '_unit_convert(), _scale_ok(), _op_replay() (19, исправленная версия)'; end if;
  if to_regprocedure('public._require_admin()') is null then v_missing := v_missing || '_require_admin() (18)'; end if;
  if to_regprocedure('public._product_unit_guard()') is null or not exists (select 1 from pg_trigger where tgname = 'stock_products_a_unit_guard' and tgrelid = 'public.stock_products'::regclass) then
    v_missing := v_missing || '_product_unit_guard() и триггер stock_products_a_unit_guard (19)';
  end if;
  if v_missing <> '{}' then
    raise exception 'ОСТАНОВЛЕНО: нет зависимостей: %', array_to_string(v_missing, ', ');
  end if;
  select array_agg(x) into v_taken from unnest(array['stock_receipts', 'stock_receipt_lines', 'stock_price_history']) x where to_regclass('public.' || x) is not null;
  if v_taken is not null then
    raise exception 'ОСТАНОВЛЕНО: миграция 20 уже применена (или применена частично): таблицы %', array_to_string(v_taken, ', ');
  end if;
  select array_agg(proname::text) into v_taken from pg_proc
   where pronamespace = 'public'::regnamespace
     and proname in ('_receipt_guard', '_receipt_lines_guard', '_receipt_norm_lines', '_receipt_set_lines', '_apply_receipt_price', '_recalc_purchase_price', 'admin_create_receipt',
                     'admin_update_receipt_draft', 'admin_confirm_receipt', 'admin_cancel_receipt', 'admin_set_purchase_price', 'admin_receipt_get', 'admin_receipts_list',
                     'stock_price_history_list', 'supplier_summary');
  if v_taken is not null then
    raise exception 'ОСТАНОВЛЕНО: имена функций уже заняты: %', array_to_string(v_taken, ', ');
  end if;
end;
$$;

-- ---------- Таблицы ----------
create table public.stock_receipts (
  id                bigint generated always as identity primary key,
  client_request_id uuid not null unique,                                  -- защита от повторной отправки формы
  request_hash      text not null,                                         -- отпечаток содержимого: тот же идентификатор с другим содержимым — IDEMPOTENCY_KEY_REUSED
  supplier_id       bigint not null references public.suppliers (id) on delete restrict,
  doc_number        text check (length(doc_number) <= 40),
  doc_date          date not null default current_date,
  comment           text not null default '' check (length(comment) <= 500),
  status            text not null default 'draft' check (status in ('draft', 'confirmed', 'cancelled')),
  total             numeric(14, 2) not null default 0 check (total >= 0),
  created_by        uuid,
  created_at        timestamptz not null default now(),
  confirmed_by      uuid,
  confirmed_at      timestamptz,
  cancelled_by      uuid,
  cancelled_at      timestamptz,
  cancel_reason     text check (length(cancel_reason) <= 300),
  constraint stock_receipts_state check (
       (status = 'draft' and confirmed_at is null and cancelled_at is null)
    or (status = 'confirmed' and confirmed_at is not null and cancelled_at is null)
    or (status = 'cancelled' and cancelled_at is not null and cancel_reason is not null))
);
create index stock_receipts_supplier_idx on public.stock_receipts (supplier_id, doc_date desc);
create index stock_receipts_status_idx on public.stock_receipts (status, doc_date desc);

-- qty/unit/unit_price — как в документе; qty_storage и price_storage — пересчёт в единицу хранения (фиксируется при вводе строки)
create table public.stock_receipt_lines (
  id            bigint generated always as identity primary key,
  receipt_id    bigint not null references public.stock_receipts (id) on delete restrict,
  product_id    bigint not null references public.stock_products (id) on delete restrict,
  qty           numeric(18, 6) not null check (qty > 0),
  unit          text not null references public.stock_units (code) on update restrict on delete restrict,
  unit_price    numeric(14, 4) not null check (unit_price >= 0),
  line_total    numeric(14, 2) not null check (line_total >= 0),
  qty_storage   numeric(18, 6) not null check (qty_storage > 0),
  price_storage numeric(18, 8) not null check (price_storage >= 0),
  unique (receipt_id, product_id)
);
create index stock_receipt_lines_product_idx on public.stock_receipt_lines (product_id);

-- История закупочных цен (только добавление): цена за единицу ХРАНЕНИЯ
create table public.stock_price_history (
  id         bigint generated always as identity primary key,
  product_id bigint not null references public.stock_products (id) on delete restrict,
  price      numeric(18, 8) check (price >= 0),                       -- NULL допустим только для 'receipt_cancel': после отмены действующей цены не осталось
  source     text not null check (source in ('receipt', 'receipt_cancel', 'manual')),
  constraint stock_price_history_null_chk check (price is not null or source = 'receipt_cancel'),
  receipt_id bigint,
  reason     text check (length(reason) <= 300),
  set_by     uuid,
  set_at     timestamptz not null default now()
);
create index stock_price_history_product_idx on public.stock_price_history (product_id, id desc);

-- Защита от двойного движения на уровне базы: одно поступление и одна отмена на товар в документе
create unique index stock_movements_receipt_once_idx on public.stock_movements (ref_id, product_id) where kind = 'receipt';
create unique index stock_movements_receipt_cancel_once_idx on public.stock_movements (ref_id, product_id) where kind = 'receipt_cancel';

alter table public.stock_receipts      enable row level security;
alter table public.stock_receipt_lines enable row level security;
alter table public.stock_price_history enable row level security;

revoke all on table public.stock_receipts, public.stock_receipt_lines, public.stock_price_history from public, anon, authenticated;
revoke all on sequence public.stock_receipts_id_seq, public.stock_receipt_lines_id_seq, public.stock_price_history_id_seq from public, anon, authenticated;

-- ---------- Триггеры защиты ----------
-- Накладную нельзя удалить; черновик меняется свободно (через функции); подтверждённая меняется только переходом «подтверждена → отменена» с заполнением полей отмены.
create function public._receipt_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op = 'DELETE' then
    raise exception using errcode = '42501', message = 'RECEIPT_IS_PERMANENT';
  end if;
  if old.status = 'draft' then
    return new;
  end if;
  if old.status = 'confirmed' and new.status = 'cancelled'
     and (new.supplier_id, new.doc_number, new.doc_date, new.comment, new.total, new.client_request_id, new.request_hash, new.created_by, new.created_at, new.confirmed_by, new.confirmed_at)
         is not distinct from
         (old.supplier_id, old.doc_number, old.doc_date, old.comment, old.total, old.client_request_id, old.request_hash, old.created_by, old.created_at, old.confirmed_by, old.confirmed_at) then
    return new;
  end if;
  raise exception using errcode = '42501', message = 'RECEIPT_IS_FROZEN';
end;
$$;
create trigger stock_receipts_a_guard before update or delete on public.stock_receipts for each row execute function public._receipt_guard();

-- Строки меняются только пока накладная — черновик
create function public._receipt_lines_guard() returns trigger
language plpgsql set search_path = '' as $$
declare
  v_status text;
begin
  select r.status into v_status from public.stock_receipts r where r.id = case when tg_op = 'DELETE' then old.receipt_id else new.receipt_id end;
  if v_status is distinct from 'draft' then
    raise exception using errcode = '42501', message = 'RECEIPT_IS_FROZEN';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$$;
create trigger stock_receipt_lines_a_guard before insert or update or delete on public.stock_receipt_lines for each row execute function public._receipt_lines_guard();

create trigger stock_price_history_a_no_change before update or delete on public.stock_price_history for each row execute function public._append_only();
create trigger stock_price_history_a_no_truncate before truncate on public.stock_price_history for each statement execute function public._append_only();

-- ---------- Охрана смены единицы товара (замена функции из миграции 19) ----------
-- Единица хранения нельзя менять, пока число или цена у товара имеют привязанный смысл: движения (UNIT_LOCKED); теперь ещё — минимальный остаток > 0, закупочная цена,
-- запись в истории цен (UNIT_IN_USE; цена и история — за ЕДИНИЦУ ХРАНЕНИЯ, смена единицы исказила бы их в разы); как и раньше — рецептуры, черновики накладных и инвентаризаций (UNIT_IN_USE).
-- Таблицы stock_price_history и stock_receipt_lines созданы выше (порядок важен: функция обращается к ним). Рецептуры (21) и инвентаризации (22) проверяются динамически — их может ещё не быть.
-- Чтобы сменить единицу, администратор сначала обнуляет минимальный остаток; при заданной цене или истории цен смена единицы невозможна (создайте новый товар).
-- create or replace сохраняет владельца и права (EXECUTE у клиентов отозван в миграции 19); триггер stock_products_a_unit_guard не пересоздаётся.
create or replace function public._product_unit_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_used boolean;
begin
  if exists (select 1 from public.stock_movements m where m.product_id = old.id) then
    raise exception using errcode = 'P0001', message = 'UNIT_LOCKED', detail = old.name;
  end if;
  if old.min_stock > 0 then
    raise exception using errcode = 'P0001', message = 'UNIT_IN_USE', detail = old.name || ': задан минимальный остаток';
  end if;
  if old.purchase_price is not null then
    raise exception using errcode = 'P0001', message = 'UNIT_IN_USE', detail = old.name || ': задана закупочная цена';
  end if;
  if exists (select 1 from public.stock_price_history h where h.product_id = old.id) then
    raise exception using errcode = 'P0001', message = 'UNIT_IN_USE', detail = old.name || ': есть история закупочных цен';
  end if;
  if to_regclass('public.recipe_lines') is not null then
    execute 'select exists (select 1 from public.recipe_lines where product_id = $1)' into v_used using old.id;
    if v_used then
      raise exception using errcode = 'P0001', message = 'UNIT_IN_USE', detail = old.name || ': есть рецептуры';
    end if;
  end if;
  if exists (select 1 from public.stock_receipt_lines l join public.stock_receipts r on r.id = l.receipt_id where l.product_id = old.id and r.status = 'draft') then
    raise exception using errcode = 'P0001', message = 'UNIT_IN_USE', detail = old.name || ': есть черновик накладной';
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

-- ---------- Внутренние функции ----------
-- Разбор и проверка строк накладной → каноническая форма [{p: товар, q: количество, u: единица, x: цена за единицу документа}], отсортированная (для отпечатка содержимого).
-- Строго: количество — не более 6 знаков, цена — не более 4 (иначе значение молча округлилось бы при записи). Ошибки: INVALID_DATA (структура), INVALID_LINE (строка).
create function public._receipt_norm_lines(p_lines jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  e jsonb;
  v_pid bigint;
  v_qty numeric;
  v_price numeric;
  v_unit text;
  v_out jsonb := '[]'::jsonb;
begin
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) not between 1 and 100 then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'lines';
  end if;
  for e in select x from jsonb_array_elements(p_lines) x loop
    if jsonb_typeof(e) <> 'object' then
      raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'lines';
    end if;
    v_pid := public._json_int(e, 'product_id', 1, 2000000000);
    v_qty := public._json_num(e, 'qty', -1000000000, 1000000000);
    v_price := public._json_num(e, 'unit_price', -1000000000, 1000000000);
    v_unit := nullif(public._json_text(e, 'unit', 10), '');
    if v_pid is null or v_qty is null or v_price is null or v_unit is null or v_qty <= 0 or v_price < 0 then
      raise exception using errcode = '22023', message = 'INVALID_LINE';
    end if;
    if not public._scale_ok(v_qty, 6) or not public._scale_ok(v_price, 4) then
      raise exception using errcode = '22023', message = 'INVALID_LINE', detail = 'precision: количество — до 6 знаков, цена — до 4';
    end if;
    v_out := v_out || jsonb_build_array(jsonb_build_object('p', v_pid, 'q', trim_scale(v_qty), 'u', public._unit_norm(v_unit), 'x', trim_scale(v_price)));
  end loop;
  return (select jsonb_agg(z order by (z ->> 'p')::bigint, (z ->> 'q')::numeric) from jsonb_array_elements(v_out) z);
end;
$$;

-- Заменяет строки черновика; возвращает сумму документа. Товар блокируется FOR SHARE: пока строка не сохранена, единицу товара сменить нельзя (и наоборот).
-- Ошибки: INVALID_DATA, INVALID_LINE (в том числе потеря точности при пересчёте единиц), UNIT_MISMATCH/UNKNOWN_UNIT.
create function public._receipt_set_lines(p_receipt_id bigint, p_lines jsonb) returns numeric
language plpgsql security definer set search_path = '' as $$
declare
  e jsonb;
  v_norm jsonb := public._receipt_norm_lines(p_lines);
  v_pid bigint;
  v_qty numeric;
  v_unit text;
  v_prod public.stock_products;
  v_qs numeric;
  v_ps numeric;
  v_total numeric := 0;
  v_lt numeric;
begin
  delete from public.stock_receipt_lines where receipt_id = p_receipt_id;
  for e in select x from jsonb_array_elements(v_norm) x loop
    v_pid := (e ->> 'p')::bigint;
    v_qty := (e ->> 'q')::numeric;
    v_unit := e ->> 'u';
    select * into v_prod from public.stock_products where id = v_pid and active for share;
    if not found then
      raise exception using errcode = '22023', message = 'INVALID_LINE', detail = 'product ' || v_pid::text;
    end if;
    v_qs := public._unit_convert(v_qty, v_unit, v_prod.unit, 6);
    if v_qs <= 0 then
      raise exception using errcode = '22023', message = 'INVALID_LINE', detail = 'qty too small';
    end if;
    if public._unit_convert(v_qs, v_prod.unit, v_unit, 9) <> v_qty then
      raise exception using errcode = '22023', message = 'INVALID_LINE', detail = 'precision: при пересчёте в единицу хранения теряются знаки (' || v_prod.name || ')';
    end if;
    v_ps := public._unit_convert((e ->> 'x')::numeric, v_prod.unit, v_unit, 8);
    v_lt := round(v_qty * (e ->> 'x')::numeric, 2);
    begin
      insert into public.stock_receipt_lines (receipt_id, product_id, qty, unit, unit_price, line_total, qty_storage, price_storage)
      values (p_receipt_id, v_pid, v_qty, v_unit, (e ->> 'x')::numeric, v_lt, v_qs, v_ps);
    exception when unique_violation then
      raise exception using errcode = '22023', message = 'INVALID_LINE', detail = 'duplicate product ' || v_pid::text;
    end;
    v_total := v_total + v_lt;
  end loop;
  return v_total;
end;
$$;

-- МЕТОД РАСЧЁТА ЗАКУПОЧНОЙ ЦЕНЫ (см. docs/WAREHOUSE.md, «Себестоимость»): действующая цена товара — цена самой «свежей» записи истории среди ДЕЙСТВУЮЩИХ записей:
-- запись вида 'manual' или 'receipt' по ПОДТВЕРЖДЁННОЙ накладной; дата записи — дата документа накладной (для ручной цены — дата установки), при равенстве дат побеждает более поздняя запись.
-- Отменённая накладная и записи 'receipt_cancel' в расчёте не участвуют. Если действующих записей нет, цена товара = NULL (продажа проходит, но с предупреждением no_price).
-- p_log = true (отмена приёмки): изменение цены записывается в историю строкой 'receipt_cancel' (при NULL — price IS NULL).
create function public._recalc_purchase_price(p_product bigint, p_receipt bigint, p_log boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_price numeric;
  v_cur numeric;
begin
  select h.price into v_price
    from public.stock_price_history h
    left join public.stock_receipts r on r.id = h.receipt_id and h.source = 'receipt'
   where h.product_id = p_product and h.source in ('manual', 'receipt') and (h.source = 'manual' or r.status = 'confirmed')
   order by coalesce(r.doc_date, h.set_at::date) desc, h.id desc limit 1;
  select purchase_price into v_cur from public.stock_products where id = p_product;
  if v_price is distinct from v_cur then
    update public.stock_products set purchase_price = v_price where id = p_product;
    if p_log then
      insert into public.stock_price_history (product_id, price, source, receipt_id, reason, set_by)
      values (p_product, v_price, 'receipt_cancel', p_receipt, 'отмена приёмки №' || p_receipt::text, auth.uid());
    end if;
  end if;
end;
$$;

-- Цена поступления: запись в историю (за единицу хранения) и пересчёт действующей цены. Накладная к этому моменту уже в статусе «подтверждена».
create function public._apply_receipt_price(p_product bigint, p_price numeric, p_receipt bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.stock_price_history (product_id, price, source, receipt_id, set_by) values (p_product, p_price, 'receipt', p_receipt, auth.uid());
  perform public._recalc_purchase_price(p_product, p_receipt, false);
end;
$$;

-- ---------- Функции администратора ----------
create function public.admin_create_receipt(p_request_id uuid, p_supplier_id bigint, p_doc_number text, p_doc_date date, p_comment text, p_lines jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_id bigint;
  v_total numeric;
  v_old record;
  v_hash text;
  v_date date := coalesce(p_doc_date, current_date);
begin
  perform public._require_admin();
  if p_request_id is null then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'request_id';
  end if;
  v_hash := md5(jsonb_build_object('s', p_supplier_id, 'n', nullif(btrim(p_doc_number), ''), 'd', p_doc_date, 'c', coalesce(btrim(p_comment), ''), 'l', public._receipt_norm_lines(p_lines))::text);
  select r.id, r.status, r.total, r.request_hash into v_old from public.stock_receipts r where r.client_request_id = p_request_id;
  if found then
    if v_old.request_hash <> v_hash then
      raise exception using errcode = '23505', message = 'IDEMPOTENCY_KEY_REUSED', detail = 'receipt';
    end if;
    return jsonb_build_object('receipt_id', v_old.id, 'status', v_old.status, 'total', v_old.total, 'duplicate', true);
  end if;
  if not exists (select 1 from public.suppliers where id = p_supplier_id and active) then
    raise exception using errcode = 'P0002', message = 'SUPPLIER_NOT_FOUND';
  end if;
  if length(coalesce(p_doc_number, '')) > 40 or length(coalesce(p_comment, '')) > 500 then
    raise exception using errcode = '22023', message = 'INVALID_DATA';
  end if;
  if v_date > current_date + 1 or v_date < current_date - 366 then
    raise exception using errcode = '22023', message = 'INVALID_DOC_DATE', detail = v_date::text;      -- не позже завтра и не старше года
  end if;
  begin
    insert into public.stock_receipts (client_request_id, request_hash, supplier_id, doc_number, doc_date, comment, created_by)
    values (p_request_id, v_hash, p_supplier_id, nullif(btrim(p_doc_number), ''), v_date, coalesce(btrim(p_comment), ''), auth.uid()) returning id into v_id;
  exception when unique_violation then
    select r.id, r.status, r.total, r.request_hash into v_old from public.stock_receipts r where r.client_request_id = p_request_id;
    if v_old.request_hash <> v_hash then
      raise exception using errcode = '23505', message = 'IDEMPOTENCY_KEY_REUSED', detail = 'receipt';
    end if;
    return jsonb_build_object('receipt_id', v_old.id, 'status', v_old.status, 'total', v_old.total, 'duplicate', true);
  end;
  v_total := public._receipt_set_lines(v_id, p_lines);
  update public.stock_receipts set total = v_total where id = v_id;
  return jsonb_build_object('receipt_id', v_id, 'status', 'draft', 'total', v_total, 'duplicate', false);
end;
$$;

create function public.admin_update_receipt_draft(p_receipt_id bigint, p_supplier_id bigint, p_doc_number text, p_doc_date date, p_comment text, p_lines jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  r public.stock_receipts;
  v_total numeric;
  v_date date;
begin
  perform public._require_admin();
  select * into r from public.stock_receipts where id = p_receipt_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'RECEIPT_NOT_FOUND';
  end if;
  if r.status <> 'draft' then
    raise exception using errcode = 'P0001', message = 'RECEIPT_NOT_DRAFT', detail = r.status;
  end if;
  if not exists (select 1 from public.suppliers where id = p_supplier_id and active) then
    raise exception using errcode = 'P0002', message = 'SUPPLIER_NOT_FOUND';
  end if;
  if length(coalesce(p_doc_number, '')) > 40 or length(coalesce(p_comment, '')) > 500 then
    raise exception using errcode = '22023', message = 'INVALID_DATA';
  end if;
  v_date := coalesce(p_doc_date, r.doc_date);
  if v_date > current_date + 1 or v_date < current_date - 366 then
    raise exception using errcode = '22023', message = 'INVALID_DOC_DATE', detail = v_date::text;
  end if;
  v_total := public._receipt_set_lines(p_receipt_id, p_lines);
  update public.stock_receipts
     set supplier_id = p_supplier_id, doc_number = nullif(btrim(p_doc_number), ''), doc_date = v_date, comment = coalesce(btrim(p_comment), ''), total = v_total
   where id = p_receipt_id;
  return jsonb_build_object('receipt_id', p_receipt_id, 'status', 'draft', 'total', v_total);
end;
$$;

-- Подтверждение: документ блокируется, товары — в порядке id; повтор ничего не меняет. ПЕРЕД проведением строки перепроверяются по текущему состоянию товаров:
-- товар активен (PRODUCT_INACTIVE), единица хранения та же, что при вводе строки, и пересчёт количества и цены не изменился (RECEIPT_STALE — черновик надо сохранить заново),
-- поставщик активен (SUPPLIER_INACTIVE), дата документа не в будущем (INVALID_DOC_DATE). Любая ошибка — ничего не проведено.
create function public.admin_confirm_receipt(p_receipt_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  r public.stock_receipts;
  l record;
begin
  perform public._require_admin();
  select * into r from public.stock_receipts where id = p_receipt_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'RECEIPT_NOT_FOUND';
  end if;
  if r.status = 'confirmed' then
    return jsonb_build_object('receipt_id', r.id, 'status', 'confirmed', 'total', r.total, 'duplicate', true);
  end if;
  if r.status = 'cancelled' then
    raise exception using errcode = 'P0001', message = 'RECEIPT_CANCELLED';
  end if;
  if not exists (select 1 from public.stock_receipt_lines where receipt_id = r.id) then
    raise exception using errcode = 'P0001', message = 'RECEIPT_EMPTY';
  end if;
  if not exists (select 1 from public.suppliers where id = r.supplier_id and active) then
    raise exception using errcode = 'P0001', message = 'SUPPLIER_INACTIVE';
  end if;
  if r.doc_date > current_date + 1 then
    raise exception using errcode = '22023', message = 'INVALID_DOC_DATE', detail = r.doc_date::text;
  end if;
  perform 1 from public.stock_products where id in (select product_id from public.stock_receipt_lines where receipt_id = r.id) order by id for update;
  for l in select x.product_id, x.qty, x.unit, x.unit_price, x.qty_storage, x.price_storage, p.unit as storage_unit, p.active, p.name
             from public.stock_receipt_lines x join public.stock_products p on p.id = x.product_id where x.receipt_id = r.id order by x.product_id loop
    if not l.active then
      raise exception using errcode = 'P0001', message = 'PRODUCT_INACTIVE', detail = l.name;
    end if;
    if public._unit_convert(l.qty, l.unit, l.storage_unit, 6) <> l.qty_storage or public._unit_convert(l.unit_price, l.storage_unit, l.unit, 8) <> l.price_storage then
      raise exception using errcode = 'P0001', message = 'RECEIPT_STALE', detail = l.name;
    end if;
  end loop;
  update public.stock_receipts set status = 'confirmed', confirmed_by = auth.uid(), confirmed_at = now() where id = r.id;
  for l in select x.product_id, x.qty_storage, x.price_storage from public.stock_receipt_lines x where x.receipt_id = r.id order by x.product_id loop
    perform public._stock_post(l.product_id, l.qty_storage, 'receipt', null, r.id, null,
                               'приход по накладной №' || r.id::text || coalesce(' (документ ' || r.doc_number || ')', ''), l.price_storage);
    perform public._apply_receipt_price(l.product_id, l.price_storage, r.id);
  end loop;
  return jsonb_build_object('receipt_id', r.id, 'status', 'confirmed', 'total', r.total, 'duplicate', false);
end;
$$;

-- Отмена: черновик просто закрывается; подтверждённая откатывает приход движениями 'receipt_cancel', если товар ещё не израсходован
-- (иначе RECEIPT_CANNOT_CANCEL с названиями; расхождения исправляются списанием или инвентаризацией). Повтор ничего не меняет.
-- После отмены действующая цена пересчитывается (в том числе до NULL, если это была единственная подтверждённая закупка), изменение пишется в историю.
create function public.admin_cancel_receipt(p_receipt_id bigint, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  r public.stock_receipts;
  l record;
  v_reason text := btrim(coalesce(p_reason, ''));
  v_short text;
begin
  perform public._require_admin();
  if length(v_reason) < 3 or length(v_reason) > 300 then
    raise exception using errcode = '22023', message = 'REASON_REQUIRED';
  end if;
  select * into r from public.stock_receipts where id = p_receipt_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'RECEIPT_NOT_FOUND';
  end if;
  if r.status = 'cancelled' then
    return jsonb_build_object('receipt_id', r.id, 'status', 'cancelled', 'duplicate', true);
  end if;
  if r.status = 'draft' then
    update public.stock_receipts set status = 'cancelled', cancelled_by = auth.uid(), cancelled_at = now(), cancel_reason = v_reason where id = r.id;
    return jsonb_build_object('receipt_id', r.id, 'status', 'cancelled', 'duplicate', false, 'discarded_draft', true);
  end if;
  perform 1 from public.stock_products where id in (select product_id from public.stock_receipt_lines where receipt_id = r.id) order by id for update;
  select string_agg(p.name, ', ' order by p.id) into v_short
    from public.stock_receipt_lines x join public.stock_products p on p.id = x.product_id where x.receipt_id = r.id and p.stock < x.qty_storage;
  if v_short is not null then
    raise exception using errcode = 'P0001', message = 'RECEIPT_CANNOT_CANCEL', detail = v_short;
  end if;
  for l in select x.product_id, x.qty_storage, x.price_storage from public.stock_receipt_lines x where x.receipt_id = r.id order by x.product_id loop
    perform public._stock_post(l.product_id, -l.qty_storage, 'receipt_cancel', null, r.id, null, v_reason, l.price_storage);
  end loop;
  update public.stock_receipts set status = 'cancelled', cancelled_by = auth.uid(), cancelled_at = now(), cancel_reason = v_reason where id = r.id;
  for l in select x.product_id from public.stock_receipt_lines x where x.receipt_id = r.id order by x.product_id loop
    perform public._recalc_purchase_price(l.product_id, r.id, true);
  end loop;
  return jsonb_build_object('receipt_id', r.id, 'status', 'cancelled', 'duplicate', false, 'discarded_draft', false);
end;
$$;

-- Ручное изменение закупочной цены (за единицу хранения, до 8 знаков) с причиной; всегда пишет историю; действующая цена пересчитывается по тому же правилу
create function public.admin_set_purchase_price(p_product_id bigint, p_price numeric, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_reason text := btrim(coalesce(p_reason, ''));
  v_now numeric;
begin
  perform public._require_admin();
  if p_price is null or p_price < 0 or p_price >= 1000000000 or not public._scale_ok(p_price, 8) then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'price';
  end if;
  if length(v_reason) < 3 or length(v_reason) > 300 then
    raise exception using errcode = '22023', message = 'REASON_REQUIRED';
  end if;
  perform 1 from public.stock_products where id = p_product_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'PRODUCT_NOT_FOUND';
  end if;
  insert into public.stock_price_history (product_id, price, source, reason, set_by) values (p_product_id, p_price, 'manual', v_reason, auth.uid());
  perform public._recalc_purchase_price(p_product_id, null, false);
  select purchase_price into v_now from public.stock_products where id = p_product_id;
  return jsonb_build_object('product_id', p_product_id, 'price', p_price, 'effective_price', v_now);
end;
$$;

create function public.admin_receipt_get(p_receipt_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  r public.stock_receipts;
begin
  perform public._require_admin();
  select * into r from public.stock_receipts where id = p_receipt_id;
  if not found then
    raise exception using errcode = 'P0002', message = 'RECEIPT_NOT_FOUND';
  end if;
  return jsonb_build_object('id', r.id, 'supplier_id', r.supplier_id, 'supplier', (select s.name from public.suppliers s where s.id = r.supplier_id), 'doc_number', r.doc_number,
    'doc_date', r.doc_date, 'comment', r.comment, 'status', r.status, 'total', r.total, 'created_at', r.created_at, 'confirmed_at', r.confirmed_at, 'cancelled_at', r.cancelled_at,
    'cancel_reason', r.cancel_reason,
    'lines', coalesce((select jsonb_agg(jsonb_build_object('product_id', l.product_id, 'product', p.name, 'qty', l.qty, 'unit', l.unit, 'unit_price', l.unit_price, 'line_total', l.line_total,
                'qty_storage', l.qty_storage, 'storage_unit', p.unit, 'price_storage', l.price_storage) order by l.product_id)
                from public.stock_receipt_lines l join public.stock_products p on p.id = l.product_id where l.receipt_id = r.id), '[]'::jsonb));
end;
$$;

create function public.admin_receipts_list(p_supplier_id bigint default null, p_status text default null, p_from date default null, p_to date default null, p_limit integer default 100) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  if p_status is not null and p_status not in ('draft', 'confirmed', 'cancelled') then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'status';
  end if;
  return (select coalesce(jsonb_agg(x order by (x ->> 'id')::bigint desc), '[]'::jsonb)
            from (select jsonb_build_object('id', r.id, 'supplier_id', r.supplier_id, 'supplier', s.name, 'doc_number', r.doc_number, 'doc_date', r.doc_date, 'status', r.status,
                         'total', r.total, 'created_at', r.created_at, 'confirmed_at', r.confirmed_at) as x
                    from public.stock_receipts r join public.suppliers s on s.id = r.supplier_id
                   where (p_supplier_id is null or r.supplier_id = p_supplier_id) and (p_status is null or r.status = p_status)
                     and (p_from is null or r.doc_date >= p_from) and (p_to is null or r.doc_date <= p_to)
                   order by r.id desc limit least(greatest(coalesce(p_limit, 100), 1), 500)) t);
end;
$$;

create function public.stock_price_history_list(p_product_id bigint, p_limit integer default 200) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  if not exists (select 1 from public.stock_products where id = p_product_id) then
    raise exception using errcode = 'P0002', message = 'PRODUCT_NOT_FOUND';
  end if;
  return (select coalesce(jsonb_agg(x order by (x ->> 'id')::bigint desc), '[]'::jsonb)
            from (select jsonb_build_object('id', h.id, 'price', h.price, 'source', h.source, 'receipt_id', h.receipt_id, 'reason', h.reason, 'set_at', h.set_at, 'set_by_name', pr.full_name) as x
                    from public.stock_price_history h left join public.profiles pr on pr.id = h.set_by
                   where h.product_id = p_product_id order by h.id desc limit least(greatest(coalesce(p_limit, 200), 1), 1000)) t);
end;
$$;

-- Сумма закупок по поставщику (только подтверждённые, не отменённые) и список документов; долга нет
create function public.supplier_summary(p_supplier_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  if not exists (select 1 from public.suppliers where id = p_supplier_id) then
    raise exception using errcode = 'P0002', message = 'SUPPLIER_NOT_FOUND';
  end if;
  return jsonb_build_object('supplier_id', p_supplier_id,
    'purchases_total', (select coalesce(sum(total), 0) from public.stock_receipts where supplier_id = p_supplier_id and status = 'confirmed'),
    'receipts', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'doc_number', doc_number, 'doc_date', doc_date, 'total', total, 'status', status, 'confirmed_at', confirmed_at) order by id desc), '[]'::jsonb)
                   from public.stock_receipts where supplier_id = p_supplier_id and status in ('confirmed', 'cancelled')));
end;
$$;

-- ---------- Права на функции ----------
do $$
declare
  f record;
  v_internal text[] := array['_receipt_guard', '_receipt_lines_guard', '_receipt_norm_lines', '_receipt_set_lines', '_apply_receipt_price', '_recalc_purchase_price'];
  v_admin text[] := array['admin_create_receipt', 'admin_update_receipt_draft', 'admin_confirm_receipt', 'admin_cancel_receipt', 'admin_set_purchase_price', 'admin_receipt_get',
                          'admin_receipts_list', 'stock_price_history_list', 'supplier_summary'];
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

-- ---------- Проверка результата внутри транзакции ----------
do $$
declare
  t text;
  f record;
  v_bad text[] := '{}';
  v_found integer := 0;
  v_internal text[] := array['_receipt_guard', '_receipt_lines_guard', '_receipt_norm_lines', '_receipt_set_lines', '_apply_receipt_price', '_recalc_purchase_price'];
  v_admin text[] := array['admin_create_receipt', 'admin_update_receipt_draft', 'admin_confirm_receipt', 'admin_cancel_receipt', 'admin_set_purchase_price', 'admin_receipt_get',
                          'admin_receipts_list', 'stock_price_history_list', 'supplier_summary'];
begin
  foreach t in array array['stock_receipts', 'stock_receipt_lines', 'stock_price_history'] loop
    if not (select relrowsecurity from pg_class where oid = ('public.' || t)::regclass) then v_bad := v_bad || (t || ': RLS выключен'); end if;
    if exists (select 1 from pg_policies where schemaname = 'public' and tablename = t) then v_bad := v_bad || (t || ': есть политики'); end if;
    if has_table_privilege('anon', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger') then v_bad := v_bad || (t || ': права у anon'); end if;
    if has_table_privilege('authenticated', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger') then v_bad := v_bad || (t || ': права у authenticated'); end if;
    if exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a where c.oid = ('public.' || t)::regclass and a.grantee = 0) then
      v_bad := v_bad || (t || ': права у PUBLIC');
    end if;
  end loop;
  foreach t in array array['stock_receipts_id_seq', 'stock_receipt_lines_id_seq', 'stock_price_history_id_seq'] loop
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
  if (select count(*) from pg_trigger where tgrelid in ('public.stock_receipts'::regclass, 'public.stock_receipt_lines'::regclass, 'public.stock_price_history'::regclass) and not tgisinternal) <> 4 then
    v_bad := v_bad || 'защитных триггеров должно быть 4';
  end if;
  if not exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = '_product_unit_guard' and p.prosecdef and p.prosrc like '%stock_price_history%' and p.prosrc like '%UNIT_LOCKED%' and p.prosrc like '%old.min_stock > 0%'
                  and exists (select 1 from unnest(coalesce(p.proconfig, '{}'::text[])) cfg where cfg in ('search_path=""', 'search_path='))) then
    v_bad := v_bad || '_product_unit_guard не обновлена (охрана смены единицы по min_stock, цене и истории цен)';
  end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = '_product_unit_guard'
              and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('authenticated', p.oid, 'execute')
                   or exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0))) then
    v_bad := v_bad || '_product_unit_guard: появились права у клиентов или PUBLIC';
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'stock_products_a_unit_guard' and tgrelid = 'public.stock_products'::regclass and tgenabled = 'O') then
    v_bad := v_bad || 'триггер stock_products_a_unit_guard отсутствует или выключен';
  end if;
  if v_bad <> '{}' then
    raise exception 'ОСТАНОВЛЕНО (post-check внутри миграции 20): %', array_to_string(v_bad, '; ');
  end if;
end;
$$;

notify pgrst, 'reload schema';
commit;
