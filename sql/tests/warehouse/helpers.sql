-- Общие помощники SQL-проверок склада (подключаются командой \ir из файлов sql/tests/19_…, 20_…, 21_…, 22_… внутри их транзакции).
-- Всё создаётся во временной схеме и исчезает вместе с транзакцией (rollback). Роли имитируются так же, как в Supabase: claims (request.jwt.claims) + set local role.
create function pg_temp.try_as(p_role text, p_uid uuid, p_sql text) returns text language plpgsql as $$
declare v text; d text;
begin
  perform set_config('request.jwt.claims', case when p_uid is null then json_build_object('role', p_role)::text else json_build_object('sub', p_uid::text, 'role', p_role)::text end, true);
  execute format('set local role %I', p_role);
  begin
    execute p_sql into v;
    execute 'reset role';
    return 'OK|' || coalesce(v, '');
  exception when others then
    get stacked diagnostics d = pg_exception_detail;
    execute 'reset role';
    return 'ERR|' || sqlstate || '|' || sqlerrm || '|' || coalesce(d, '');
  end;
end $$;
create temp table ctx (k text primary key, v text);
create function pg_temp.adm(p_sql text) returns text language sql as $$ select pg_temp.try_as('authenticated', '00000000-0000-4000-8000-0000000000a1'::uuid, p_sql) $$;
create function pg_temp.cas(p_sql text) returns text language sql as $$ select pg_temp.try_as('authenticated', '00000000-0000-4000-8000-0000000000c1'::uuid, p_sql) $$;
create function pg_temp.kit(p_sql text) returns text language sql as $$ select pg_temp.try_as('authenticated', '00000000-0000-4000-8000-0000000000d1'::uuid, p_sql) $$;
create function pg_temp.bar(p_sql text) returns text language sql as $$ select pg_temp.try_as('authenticated', '00000000-0000-4000-8000-0000000000e1'::uuid, p_sql) $$;
create function pg_temp.ina(p_sql text) returns text language sql as $$ select pg_temp.try_as('authenticated', '00000000-0000-4000-8000-0000000000f1'::uuid, p_sql) $$;
create function pg_temp.anon(p_sql text) returns text language sql as $$ select pg_temp.try_as('anon', null, p_sql) $$;
create function pg_temp.ok(p_cond boolean, p_msg text) returns void language plpgsql as $$ begin if p_cond is not true then raise exception 'FAIL: %', p_msg; end if; end $$;
create function pg_temp.good(p_res text, p_msg text) returns jsonb language plpgsql as $$
begin
  if p_res not like 'OK|%' then raise exception 'FAIL: % — ожидался успех, получено %', p_msg, p_res; end if;
  return nullif(substr(p_res, 4), '')::jsonb;
end $$;
create function pg_temp.bad(p_res text, p_code text, p_msg text) returns void language plpgsql as $$
begin
  if p_res not like 'ERR|%' or split_part(p_res, '|', 3) <> p_code then raise exception 'FAIL: % — ожидалась ошибка %, получено %', p_msg, p_code, p_res; end if;
end $$;
create function pg_temp.denied(p_res text, p_msg text) returns void language plpgsql as $$
begin
  if p_res not like 'ERR|42501|%' then raise exception 'FAIL: % — ожидался отказ в доступе (42501), получено %', p_msg, p_res; end if;
end $$;
create function pg_temp.pid(n text) returns bigint language sql as $$ select id from public.stock_products where name = n $$;
create function pg_temp.did(n text) returns bigint language sql as $$ select id from public.menu_items where name = n and rejected_at is null $$;
create function pg_temp.u(s text) returns uuid language sql as $$ select md5(s)::uuid $$;
create function pg_temp.stock(n text) returns numeric language sql as $$ select stock from public.stock_products where name = n $$;
create function pg_temp.nmov() returns integer language sql as $$ select count(*)::integer from public.stock_movements $$;

insert into auth.users (id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, confirmation_token, recovery_token, email_change_token_new, email_change)
select x.id::uuid, 'authenticated', 'authenticated', x.email, extensions.crypt('x', extensions.gen_salt('bf')), now(), now(), now(), '', '', '', ''
  from (values ('00000000-0000-4000-8000-0000000000a1', 'w-admin@bistro.local'), ('00000000-0000-4000-8000-0000000000c1', 'w-cashier@bistro.local'),
               ('00000000-0000-4000-8000-0000000000d1', 'w-kitchen@bistro.local'), ('00000000-0000-4000-8000-0000000000e1', 'w-bar@bistro.local'),
               ('00000000-0000-4000-8000-0000000000f1', 'w-inactive@bistro.local')) x(id, email);
insert into public.profiles (id, full_name, role, is_active, employee_code) values
  ('00000000-0000-4000-8000-0000000000a1', 'Склад Админ', 'admin', true, '6001'), ('00000000-0000-4000-8000-0000000000c1', 'Склад Кассир', 'cashier', true, '6002'),
  ('00000000-0000-4000-8000-0000000000d1', 'Склад Кухня', 'kitchen', true, '6003'), ('00000000-0000-4000-8000-0000000000e1', 'Склад Бар', 'bar', true, '6004'),
  ('00000000-0000-4000-8000-0000000000f1', 'Склад Неактивный', 'admin', false, '6005');
insert into public.menu_categories (name) values ('СКЛАД-ТЕСТ');
