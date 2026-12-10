-- =====================================================================
-- 22. Инвентаризация: документы, фактические остатки, расхождения, подтверждение с корректирующими движениями; явная корректировка
-- Зависимости: 19 (склад). Миграции 20 и 21 не требуются.
-- Решение D17: при вводе факта по товару запоминается остаток на момент ввода (expected_at_entry); подтверждение проводит «факт − остаток при вводе», поэтому продажи, поступления
-- и списания ПОСЛЕ ввода факта сохраняются (итог = факт + все движения после ввода). Если итог уходит ниже нуля — COUNT_CONFLICT, ничего не проводится, документ остаётся черновиком.
-- Подтверждённый и отменённый документ неизменяем (триггеры); исправить можно НОВОЙ инвентаризацией или явной admin_stock_adjust (причина обязательна, остаток не ниже нуля).
-- Начальные остатки вносятся документом инвентаризации (причина «начальный остаток»); прямой записи остатка не существует.
-- Права: как в 19; подтверждать инвентаризацию может только администратор.
-- НЕ ПРИМЕНЯТЬ без отдельного разрешения; сначала — только на изолированной тестовой базе.
-- =====================================================================
begin;

-- ---------- Предусловия ----------
do $$
declare
  v_missing text[] := '{}';
  v_taken text[];
begin
  if to_regclass('public.stock_products') is null or to_regclass('public.stock_movements') is null then v_missing := v_missing || 'миграция 19'; end if;
  if to_regprocedure('public._stock_post(bigint,numeric,text,bigint,bigint,uuid,text,numeric,text)') is null then v_missing := v_missing || '_stock_post() (19)'; end if;
  if to_regprocedure('public._json_num(jsonb,text,numeric,numeric)') is null or to_regprocedure('public._require_admin()') is null then v_missing := v_missing || '_json_num() (19), _require_admin() (18)'; end if;
  if to_regprocedure('public._op_replay(text,uuid,text)') is null or to_regprocedure('public._scale_ok(numeric,integer)') is null then v_missing := v_missing || '_op_replay(), _scale_ok() (19, исправленная версия)'; end if;
  if v_missing <> '{}' then
    raise exception 'ОСТАНОВЛЕНО: нет зависимостей: %', array_to_string(v_missing, ', ');
  end if;
  select array_agg(x) into v_taken from unnest(array['stock_counts', 'stock_count_lines']) x where to_regclass('public.' || x) is not null;
  if v_taken is not null then
    raise exception 'ОСТАНОВЛЕНО: миграция 22 уже применена (или применена частично): таблицы %', array_to_string(v_taken, ', ');
  end if;
  select array_agg(proname::text) into v_taken from pg_proc
   where pronamespace = 'public'::regnamespace
     and proname in ('_count_guard', '_count_lines_guard', 'admin_create_count', 'admin_set_count_line', 'admin_confirm_count', 'admin_cancel_count', 'admin_stock_adjust',
                     'admin_count_get', 'admin_counts_list');
  if v_taken is not null then
    raise exception 'ОСТАНОВЛЕНО: имена функций уже заняты: %', array_to_string(v_taken, ', ');
  end if;
end;
$$;

-- ---------- Таблицы ----------
create table public.stock_counts (
  id                bigint generated always as identity primary key,
  client_request_id uuid not null unique,
  request_hash      text not null,                                       -- отпечаток содержимого: тот же идентификатор с другим содержимым — IDEMPOTENCY_KEY_REUSED
  status            text not null default 'draft' check (status in ('draft', 'confirmed', 'cancelled')),
  note              text not null default '' check (length(note) <= 500),
  adjusted          integer check (adjusted >= 0),                       -- сколько корректировок проведено при подтверждении
  created_by        uuid,
  created_at        timestamptz not null default now(),
  confirmed_by      uuid,
  confirmed_at      timestamptz,
  cancelled_by      uuid,
  cancelled_at      timestamptz,
  cancel_reason     text check (length(cancel_reason) <= 300),
  constraint stock_counts_state check (
       (status = 'draft' and confirmed_at is null and cancelled_at is null)
    or (status = 'confirmed' and confirmed_at is not null and cancelled_at is null and adjusted is not null)
    or (status = 'cancelled' and cancelled_at is not null and cancel_reason is not null))
);

-- Строка создаётся при вводе факта: actual — фактический остаток, expected_at_entry — остаток на момент ввода (повторный ввод обновляет оба значения)
create table public.stock_count_lines (
  count_id          bigint not null references public.stock_counts (id) on delete restrict,
  product_id        bigint not null references public.stock_products (id) on delete restrict,
  actual            numeric(18, 6) not null check (actual >= 0),
  expected_at_entry numeric(18, 6) not null check (expected_at_entry >= 0),
  entry_movement_id bigint not null,                                   -- последний номер движения по товару на момент ввода (товар заблокирован): позже появившееся движение 'count' — другая инвентаризация
  entered_at        timestamptz not null default now(),
  reason            text check (length(reason) <= 300),
  primary key (count_id, product_id)
);
create index stock_count_lines_product_idx on public.stock_count_lines (product_id);

-- Защита от двойного движения на уровне базы: одна корректировка на товар в документе
create unique index stock_movements_count_once_idx on public.stock_movements (ref_id, product_id) where kind = 'count';

alter table public.stock_counts      enable row level security;
alter table public.stock_count_lines enable row level security;
revoke all on table public.stock_counts, public.stock_count_lines from public, anon, authenticated;
revoke all on sequence public.stock_counts_id_seq from public, anon, authenticated;

-- ---------- Триггеры защиты ----------
create function public._count_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op = 'DELETE' then
    raise exception using errcode = '42501', message = 'COUNT_IS_PERMANENT';
  end if;
  if old.status = 'draft' then
    return new;
  end if;
  raise exception using errcode = '42501', message = 'COUNT_IS_FROZEN';
end;
$$;
create trigger stock_counts_a_guard before update or delete on public.stock_counts for each row execute function public._count_guard();

create function public._count_lines_guard() returns trigger
language plpgsql set search_path = '' as $$
declare
  v_status text;
begin
  select c.status into v_status from public.stock_counts c where c.id = case when tg_op = 'DELETE' then old.count_id else new.count_id end;
  if v_status is distinct from 'draft' then
    raise exception using errcode = '42501', message = 'COUNT_IS_FROZEN';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$$;
create trigger stock_count_lines_a_guard before insert or update or delete on public.stock_count_lines for each row execute function public._count_lines_guard();

-- ---------- Функции администратора ----------
create function public.admin_create_count(p_request_id uuid, p_note text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_id bigint;
  v_old record;
  v_hash text := md5(jsonb_build_object('n', coalesce(btrim(p_note), ''))::text);
begin
  perform public._require_admin();
  if p_request_id is null or length(coalesce(p_note, '')) > 500 then
    raise exception using errcode = '22023', message = 'INVALID_DATA';
  end if;
  select c.id, c.status, c.request_hash into v_old from public.stock_counts c where c.client_request_id = p_request_id;
  if found then
    if v_old.request_hash <> v_hash then
      raise exception using errcode = '23505', message = 'IDEMPOTENCY_KEY_REUSED', detail = 'count';
    end if;
    return jsonb_build_object('count_id', v_old.id, 'status', v_old.status, 'duplicate', true);
  end if;
  begin
    insert into public.stock_counts (client_request_id, request_hash, note, created_by) values (p_request_id, v_hash, coalesce(btrim(p_note), ''), auth.uid()) returning id into v_id;
  exception when unique_violation then
    select c.id, c.status, c.request_hash into v_old from public.stock_counts c where c.client_request_id = p_request_id;
    if v_old.request_hash <> v_hash then
      raise exception using errcode = '23505', message = 'IDEMPOTENCY_KEY_REUSED', detail = 'count';
    end if;
    return jsonb_build_object('count_id', v_old.id, 'status', v_old.status, 'duplicate', true);
  end;
  return jsonb_build_object('count_id', v_id, 'status', 'draft', 'duplicate', false);
end;
$$;

-- Ввод факта по товару (любой активный товар, в том числе добавленный после создания документа). Запоминает остаток на момент ввода.
create function public.admin_set_count_line(p_count_id bigint, p_product_id bigint, p_actual numeric, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_status text;
  v_stock numeric;
  v_mov bigint;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  perform public._require_admin();
  if p_actual is null or p_actual < 0 or p_actual >= 1000000000 then
    raise exception using errcode = '22023', message = 'NEGATIVE_ACTUAL';
  end if;
  if not public._scale_ok(p_actual, 6) then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'actual: не более 6 знаков после запятой';
  end if;
  if v_reason is not null and length(v_reason) > 300 then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'reason';
  end if;
  select c.status into v_status from public.stock_counts c where c.id = p_count_id for share;
  if not found then
    raise exception using errcode = 'P0002', message = 'COUNT_NOT_FOUND';
  end if;
  if v_status <> 'draft' then
    raise exception using errcode = 'P0001', message = 'COUNT_NOT_DRAFT', detail = v_status;
  end if;
  -- Товар блокируется FOR SHARE: любое движение по нему пишется под FOR UPDATE, поэтому остаток и последний номер движения читаются согласованно,
  -- а смена единицы товара на время ввода невозможна.
  select p.stock into v_stock from public.stock_products p where p.id = p_product_id and p.active for share;
  if not found then
    raise exception using errcode = 'P0002', message = 'PRODUCT_NOT_FOUND';
  end if;
  select coalesce(max(m.id), 0) into v_mov from public.stock_movements m where m.product_id = p_product_id;
  insert into public.stock_count_lines (count_id, product_id, actual, expected_at_entry, entry_movement_id, entered_at, reason)
  values (p_count_id, p_product_id, round(p_actual, 6), v_stock, v_mov, now(), v_reason)
  on conflict (count_id, product_id) do update set actual = excluded.actual, expected_at_entry = excluded.expected_at_entry, entry_movement_id = excluded.entry_movement_id,
                                                   entered_at = excluded.entered_at, reason = excluded.reason;
  return jsonb_build_object('count_id', p_count_id, 'product_id', p_product_id, 'expected_at_entry', v_stock, 'diff', round(p_actual, 6) - v_stock);
end;
$$;

-- Подтверждение. Порядок проверок: документ → причины у всех расхождений → конфликты (итог ниже нуля) → проведение. При любой ошибке ничего не проводится.
create function public.admin_confirm_count(p_count_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c public.stock_counts;
  l record;
  v_reason_missing text;
  v_conflict text;
  v_superseded text;
  v_adjusted integer := 0;
begin
  perform public._require_admin();
  select * into c from public.stock_counts where id = p_count_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'COUNT_NOT_FOUND';
  end if;
  if c.status = 'confirmed' then
    return jsonb_build_object('count_id', c.id, 'duplicate', true, 'adjusted', c.adjusted,
      'diffs', (select coalesce(jsonb_object_agg(x.product_id::text, x.actual - x.expected_at_entry), '{}'::jsonb) from public.stock_count_lines x where x.count_id = c.id));
  end if;
  if c.status = 'cancelled' then
    raise exception using errcode = 'P0001', message = 'COUNT_CANCELLED';
  end if;
  if not exists (select 1 from public.stock_count_lines where count_id = c.id) then
    raise exception using errcode = 'P0001', message = 'COUNT_EMPTY';
  end if;
  perform 1 from public.stock_products where id in (select product_id from public.stock_count_lines where count_id = c.id) order by id for update;
  select string_agg(p.name, ', ' order by p.id) into v_reason_missing
    from public.stock_count_lines x join public.stock_products p on p.id = x.product_id
   where x.count_id = c.id and x.actual <> x.expected_at_entry and length(coalesce(x.reason, '')) < 3;
  if v_reason_missing is not null then
    raise exception using errcode = '22023', message = 'REASON_REQUIRED', detail = v_reason_missing;
  end if;
  -- Пересекающиеся инвентаризации: если по товару после ввода факта уже проведена ДРУГАЯ инвентаризация (движение 'count'), эта строка устарела — подтверждение
  -- отклоняется целиком (COUNT_SUPERSEDED): иначе расхождение применилось бы дважды. Факт нужно ввести заново (остаток на момент ввода обновится).
  select string_agg(p.name, ', ' order by p.id) into v_superseded
    from public.stock_count_lines x join public.stock_products p on p.id = x.product_id
   where x.count_id = c.id and exists (select 1 from public.stock_movements m where m.product_id = x.product_id and m.kind = 'count' and m.id > x.entry_movement_id);
  if v_superseded is not null then
    raise exception using errcode = 'P0001', message = 'COUNT_SUPERSEDED', detail = v_superseded;
  end if;
  select string_agg(p.name, ', ' order by p.id) into v_conflict
    from public.stock_count_lines x join public.stock_products p on p.id = x.product_id
   where x.count_id = c.id and p.stock + (x.actual - x.expected_at_entry) < 0;
  if v_conflict is not null then
    raise exception using errcode = 'P0001', message = 'COUNT_CONFLICT', detail = v_conflict;
  end if;
  for l in select x.product_id, x.actual - x.expected_at_entry as delta, x.reason, p.purchase_price
             from public.stock_count_lines x join public.stock_products p on p.id = x.product_id where x.count_id = c.id order by x.product_id loop
    if l.delta <> 0 then
      perform public._stock_post(l.product_id, l.delta, 'count', null, c.id, null, l.reason, l.purchase_price);   -- автор — auth.uid(); причина — введённая по строке
      v_adjusted := v_adjusted + 1;
    end if;
  end loop;
  update public.stock_counts set status = 'confirmed', confirmed_by = auth.uid(), confirmed_at = now(), adjusted = v_adjusted where id = c.id;
  return jsonb_build_object('count_id', c.id, 'duplicate', false, 'adjusted', v_adjusted,
    'diffs', (select coalesce(jsonb_object_agg(x.product_id::text, x.actual - x.expected_at_entry), '{}'::jsonb) from public.stock_count_lines x where x.count_id = c.id));
end;
$$;

-- Отмена черновика (подтверждённый документ отменить нельзя — только корректирующая операция)
create function public.admin_cancel_count(p_count_id bigint, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c public.stock_counts;
  v_reason text := btrim(coalesce(p_reason, ''));
begin
  perform public._require_admin();
  if length(v_reason) < 3 or length(v_reason) > 300 then
    raise exception using errcode = '22023', message = 'REASON_REQUIRED';
  end if;
  select * into c from public.stock_counts where id = p_count_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'COUNT_NOT_FOUND';
  end if;
  if c.status = 'cancelled' then
    return jsonb_build_object('count_id', c.id, 'status', 'cancelled', 'duplicate', true);
  end if;
  if c.status = 'confirmed' then
    raise exception using errcode = 'P0001', message = 'COUNT_CONFIRMED_IMMUTABLE';
  end if;
  update public.stock_counts set status = 'cancelled', cancelled_by = auth.uid(), cancelled_at = now(), cancel_reason = v_reason where id = c.id;
  return jsonb_build_object('count_id', c.id, 'status', 'cancelled', 'duplicate', false);
end;
$$;

-- Явная корректировка остатка (в том числе исправление после подтверждённой инвентаризации): причина обязательна, остаток не ниже нуля, дельта — не более 6 знаков.
-- Ключ p_op_key привязан к содержимому (товар, дельта, причина): повтор с тем же содержимым ничего не меняет, тот же ключ с другим содержимым — IDEMPOTENCY_KEY_REUSED.
create function public.admin_stock_adjust(p_op_key uuid, p_product_id bigint, p_delta numeric, p_reason text) returns jsonb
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
  if p_op_key is null or p_delta is null or p_delta = 0 or abs(p_delta) >= 1000000000 or not public._scale_ok(p_delta, 6) then
    raise exception using errcode = '22023', message = 'INVALID_LINE';
  end if;
  v_hash := md5(jsonb_build_object('p', p_product_id, 'd', trim_scale(p_delta), 'r', v_reason)::text);
  if public._op_replay('adjust', p_op_key, v_hash) then
    return jsonb_build_object('duplicate', true);
  end if;
  select p.name, p.unit, p.stock, p.purchase_price into v_name, v_unit, v_have, v_cost from public.stock_products p where p.id = p_product_id for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'PRODUCT_NOT_FOUND';
  end if;
  if public._op_replay('adjust', p_op_key, v_hash) then            -- повторная проверка под блокировкой товара
    return jsonb_build_object('duplicate', true);
  end if;
  if v_have + p_delta < 0 then
    raise exception using errcode = 'P0001', message = 'INSUFFICIENT_STOCK', detail = format('%s: корректировка %s %s, есть %s %s', v_name, p_delta, v_unit, v_have, v_unit);
  end if;
  begin
    perform public._stock_post(p_product_id, p_delta, 'adjust', null, null, p_op_key, v_reason, v_cost, v_hash);
  exception when unique_violation then
    if public._op_replay('adjust', p_op_key, v_hash) then
      return jsonb_build_object('duplicate', true);
    end if;
    raise;
  end;
  return jsonb_build_object('duplicate', false, 'product_id', p_product_id, 'delta', p_delta);
end;
$$;

create function public.admin_count_get(p_count_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  c public.stock_counts;
begin
  perform public._require_admin();
  select * into c from public.stock_counts where id = p_count_id;
  if not found then
    raise exception using errcode = 'P0002', message = 'COUNT_NOT_FOUND';
  end if;
  return jsonb_build_object('id', c.id, 'status', c.status, 'note', c.note, 'adjusted', c.adjusted, 'created_at', c.created_at, 'confirmed_at', c.confirmed_at,
    'cancelled_at', c.cancelled_at, 'cancel_reason', c.cancel_reason,
    'lines', coalesce((select jsonb_agg(jsonb_build_object('product_id', x.product_id, 'product', p.name, 'unit', p.unit, 'actual', x.actual, 'expected_at_entry', x.expected_at_entry,
                'diff', x.actual - x.expected_at_entry, 'entered_at', x.entered_at, 'reason', x.reason, 'current_stock', p.stock) order by x.product_id)
                from public.stock_count_lines x join public.stock_products p on p.id = x.product_id where x.count_id = c.id), '[]'::jsonb));
end;
$$;

create function public.admin_counts_list(p_status text default null, p_limit integer default 100) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public._require_admin();
  if p_status is not null and p_status not in ('draft', 'confirmed', 'cancelled') then
    raise exception using errcode = '22023', message = 'INVALID_DATA', detail = 'status';
  end if;
  return (select coalesce(jsonb_agg(x order by (x ->> 'id')::bigint desc), '[]'::jsonb)
            from (select jsonb_build_object('id', c.id, 'status', c.status, 'note', c.note, 'adjusted', c.adjusted, 'created_at', c.created_at, 'confirmed_at', c.confirmed_at,
                         'lines', (select count(*) from public.stock_count_lines l where l.count_id = c.id)) as x
                    from public.stock_counts c where p_status is null or c.status = p_status order by c.id desc limit least(greatest(coalesce(p_limit, 100), 1), 500)) t);
end;
$$;

-- ---------- Права на функции ----------
do $$
declare
  f record;
  v_internal text[] := array['_count_guard', '_count_lines_guard'];
  v_admin text[] := array['admin_create_count', 'admin_set_count_line', 'admin_confirm_count', 'admin_cancel_count', 'admin_stock_adjust', 'admin_count_get', 'admin_counts_list'];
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
  v_internal text[] := array['_count_guard', '_count_lines_guard'];
  v_admin text[] := array['admin_create_count', 'admin_set_count_line', 'admin_confirm_count', 'admin_cancel_count', 'admin_stock_adjust', 'admin_count_get', 'admin_counts_list'];
begin
  foreach t in array array['stock_counts', 'stock_count_lines'] loop
    if not (select relrowsecurity from pg_class where oid = ('public.' || t)::regclass) then v_bad := v_bad || (t || ': RLS выключен'); end if;
    if exists (select 1 from pg_policies where schemaname = 'public' and tablename = t) then v_bad := v_bad || (t || ': есть политики'); end if;
    if has_table_privilege('anon', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger') then v_bad := v_bad || (t || ': права у anon'); end if;
    if has_table_privilege('authenticated', 'public.' || t, 'select,insert,update,delete,truncate,references,trigger') then v_bad := v_bad || (t || ': права у authenticated'); end if;
    if exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a where c.oid = ('public.' || t)::regclass and a.grantee = 0) then
      v_bad := v_bad || (t || ': права у PUBLIC');
    end if;
  end loop;
  if has_sequence_privilege('anon', 'public.stock_counts_id_seq', 'usage,select,update') or has_sequence_privilege('authenticated', 'public.stock_counts_id_seq', 'usage,select,update') then
    v_bad := v_bad || 'stock_counts_id_seq: права у клиентов';
  end if;
  for f in select p.oid, p.proname, p.proacl, p.proowner from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = any (v_internal || v_admin) loop
    v_found := v_found + 1;
    if exists (select 1 from aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) a where a.grantee = 0) then v_bad := v_bad || (f.proname || ': EXECUTE у PUBLIC'); end if;
    if has_function_privilege('anon', f.oid, 'execute') then v_bad := v_bad || (f.proname || ': доступна anon'); end if;
    if f.proname = any (v_internal) and has_function_privilege('authenticated', f.oid, 'execute') then v_bad := v_bad || (f.proname || ': внутренняя функция доступна authenticated'); end if;
    if f.proname = any (v_admin) and not has_function_privilege('authenticated', f.oid, 'execute') then v_bad := v_bad || (f.proname || ': недоступна authenticated'); end if;
  end loop;
  if v_found <> cardinality(v_internal) + cardinality(v_admin) then v_bad := v_bad || ('создано функций ' || v_found || ' вместо ' || (cardinality(v_internal) + cardinality(v_admin))); end if;
  if (select count(*) from pg_trigger where tgrelid in ('public.stock_counts'::regclass, 'public.stock_count_lines'::regclass) and not tgisinternal) <> 2 then v_bad := v_bad || 'защитных триггеров должно быть 2'; end if;
  if v_bad <> '{}' then
    raise exception 'ОСТАНОВЛЕНО (post-check внутри миграции 22): %', array_to_string(v_bad, '; ');
  end if;
end;
$$;

notify pgrst, 'reload schema';
commit;
