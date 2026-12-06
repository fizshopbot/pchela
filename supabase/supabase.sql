-- =====================================================================
--  «Пчела» — база данных в Supabase.
--  Вставьте ВЕСЬ этот файл в Supabase → SQL Editor → New query → Run.
--  Запускать можно повторно — ничего не сломается и данные не удалятся.
-- =====================================================================

-- ---------- Таблицы ----------
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  email       text not null default '',
  name        text not null default '',
  role        text not null check (role in ('admin', 'worker', 'customer')),
  customer    text not null default '',          -- для заказчика: чьи заказы он видит
  active      boolean not null default true,
  must_change boolean not null default true,     -- временный пароль — сменить при входе
  created_at  timestamptz not null default now(),
  last_login  timestamptz
);

create table if not exists public.orders (
  id          bigint primary key,
  customer    text not null default '',
  data        jsonb not null,
  updated_at  timestamptz not null default now(),
  updated_by  uuid
);
create index if not exists orders_customer_idx on public.orders (lower(customer));

create table if not exists public.settings (
  key   text primary key,
  value jsonb not null
);
insert into public.settings (key, value) values
  ('rates', '{"2024": 1500, "2025": 1800, "2026": 2000}'),
  ('show_sum_to_customer', 'true')
on conflict (key) do nothing;

-- Шаг входа «пароль верный» (живёт 10 минут) и подтверждённые кодом сессии
create table if not exists public.login_nonces (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  nonce_hash text not null,
  expires    timestamptz not null
);
create table if not exists public.verified_sessions (
  session_id uuid primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  expires    timestamptz not null
);
create index if not exists verified_sessions_user_idx on public.verified_sessions (user_id);

create table if not exists public.audit (
  id      bigserial primary key,
  ts      timestamptz not null default now(),
  user_id uuid,
  email   text,
  action  text,
  detail  text
);

alter table public.profiles          enable row level security;
alter table public.orders            enable row level security;
alter table public.settings          enable row level security;
alter table public.login_nonces      enable row level security;
alter table public.verified_sessions enable row level security;
alter table public.audit             enable row level security;

-- ---------- Кто я ----------
create or replace function public.current_session_id() returns uuid
language sql stable as $$
  select nullif(auth.jwt() ->> 'session_id', '')::uuid
$$;

-- Роль текущего пользователя, ТОЛЬКО если эта сессия подтверждена кодом из письма.
-- Без кода (только пароль) — null, и никакие данные не видны.
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select p.role
  from profiles p
  join verified_sessions v on v.user_id = p.id
  where p.id = auth.uid() and p.active
    and v.session_id = current_session_id() and v.expires > now()
$$;

create or replace function public.my_customer() returns text
language sql stable security definer set search_path = public as $$
  select p.customer from profiles p where p.id = auth.uid() and my_role() = 'customer'
$$;

create or replace function public.used_password() returns boolean
language sql stable as $$
  select coalesce(auth.jwt() -> 'amr' @> '[{"method": "password"}]'::jsonb, false)
$$;

-- ---------- Вход: шаг 1 — пароль верный ----------
-- Вызывается сразу после входа по паролю. Возвращает одноразовый ключ,
-- без которого вход по коду из письма не засчитается.
create or replace function public.start_second_factor() returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n   text;
begin
  if uid is null or not used_password() then
    raise exception 'Сначала войдите по паролю';
  end if;
  if not exists (select 1 from profiles where id = uid and active) then
    raise exception 'У этой учётной записи нет доступа к сайту. Обратитесь к администратору.';
  end if;
  n := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  insert into login_nonces (user_id, nonce_hash, expires)
  values (uid, encode(sha256(convert_to(n, 'UTF8')), 'hex'), now() + interval '10 minutes')
  on conflict (user_id) do update set nonce_hash = excluded.nonce_hash, expires = excluded.expires;
  return n;
end $$;

-- ---------- Вход: шаг 2 — код из письма верный ----------
create or replace function public.confirm_second_factor(p_nonce text) returns boolean
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  sid uuid := current_session_id();
  ok  boolean;
begin
  if uid is null or sid is null then
    raise exception 'Нет входа';
  end if;
  if used_password() then
    raise exception 'Нужен код из письма';
  end if;
  delete from login_nonces
   where user_id = uid
     and nonce_hash = encode(sha256(convert_to(coalesce(p_nonce, ''), 'UTF8')), 'hex')
     and expires > now()
  returning true into ok;
  if not coalesce(ok, false) then
    raise exception 'Вход устарел — начните заново';
  end if;
  if not exists (select 1 from profiles where id = uid and active) then
    raise exception 'Нет доступа';
  end if;
  delete from verified_sessions where expires < now();
  insert into verified_sessions (session_id, user_id, expires)
  values (sid, uid, now() + interval '12 hours')
  on conflict (session_id) do update set expires = excluded.expires;
  update profiles set last_login = now() where id = uid;
  insert into audit (user_id, email, action) select uid, email, 'login_ok' from profiles where id = uid;
  return true;
end $$;

-- ---------- Профиль для сайта ----------
create or replace function public.my_profile() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', p.id, 'email', p.email, 'name', p.name, 'role', p.role, 'customer', p.customer,
    'mustChange', p.must_change, 'verified', my_role() is not null,
    'showSum', coalesce((select value from settings where key = 'show_sum_to_customer'), 'true'::jsonb))
  from profiles p where p.id = auth.uid() and p.active
$$;

create or replace function public.password_changed() returns void
language sql volatile security definer set search_path = public as $$
  update profiles set must_change = false where id = auth.uid() and my_role() is not null;
  insert into audit (user_id, email, action) select id, email, 'password_changed' from profiles where id = auth.uid();
$$;

create or replace function public.logout_session() returns void
language sql volatile security definer set search_path = public as $$
  delete from verified_sessions where session_id = current_session_id() and user_id = auth.uid();
$$;

-- ---------- Заказы для заказчика: только свои и без внутренних цен ----------
create or replace function public.safe_num(t text) returns numeric
language plpgsql immutable as $$
begin
  return t::numeric;
exception when others then
  return null;
end $$;

create or replace function public.strip_order(o jsonb, rates jsonb, show boolean) returns jsonb
language plpgsql stable as $$
declare
  y     text := substring(o ->> 'drawDate' from '^(\d{4})-');
  rate  numeric;
  parts jsonb := '[]'::jsonb;
  p     jsonb;
  unit  numeric;
  q     numeric;
  total numeric := 0;
begin
  rate := coalesce(safe_num(rates ->> y), safe_num(rates ->> extract(year from now())::int::text), 0);
  for p in select value from jsonb_array_elements(coalesce(o -> 'parts', '[]'::jsonb)) loop
    if jsonb_typeof(p) <> 'object' then continue; end if;
    unit := coalesce(safe_num(p ->> 'mat'), 0) + coalesce(safe_num(p ->> 'tmin'), 0) / 60 * rate;
    q := coalesce(nullif(safe_num(p ->> 'qty'), 0), 1);
    total := total + unit * q;
    p := p - 'mat' - 'tmin';
    if show then
      p := p || jsonb_build_object('_unit', round(unit, 2), '_sum', round(unit * q, 2));
    end if;
    parts := parts || jsonb_build_array(p);
  end loop;
  o := jsonb_set(o - '_open', '{parts}', parts);
  if show then
    o := o || jsonb_build_object('_sum', round(total, 2));
  end if;
  return o;
end $$;

create or replace function public.customer_orders() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  c     text := my_customer();
  rates jsonb;
  show  boolean;
  res   jsonb;
begin
  if my_role() is distinct from 'customer' then
    raise exception 'Нет доступа';
  end if;
  select value into rates from settings where key = 'rates';
  select coalesce((value #>> '{}')::boolean, true) into show from settings where key = 'show_sum_to_customer';
  select coalesce(jsonb_agg(strip_order(o.data, coalesce(rates, '{}'::jsonb), coalesce(show, true)) order by o.id), '[]'::jsonb)
    into res
    from orders o
   where coalesce(c, '') <> '' and lower(trim(o.customer)) = lower(trim(c));
  return res;
end $$;

-- Список заказчиков (для привязки пользователя-заказчика)
create or replace function public.customer_names() returns setof text
language sql stable security definer set search_path = public as $$
  select distinct customer from orders
  where customer <> '' and my_role() in ('admin', 'worker')
  order by 1
$$;

-- ---------- Защита ----------
-- Нельзя оставить сайт без администратора
create or replace function public.keep_one_admin() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.role = 'admin' and old.active
     and (tg_op = 'DELETE' or new.role <> 'admin' or not new.active)
     and not exists (select 1 from profiles where role = 'admin' and active and id <> old.id) then
    raise exception 'Должен остаться хотя бы один администратор';
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists keep_one_admin on public.profiles;
create trigger keep_one_admin before update or delete on public.profiles
  for each row execute function public.keep_one_admin();

-- Отключили или сменили роль — сразу выкидываем со всех устройств
create or replace function public.kill_sessions_on_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.active is distinct from old.active or new.role is distinct from old.role
     or new.customer is distinct from old.customer then
    delete from verified_sessions where user_id = new.id;
  end if;
  return new;
end $$;
drop trigger if exists kill_sessions_on_change on public.profiles;
create trigger kill_sessions_on_change after update on public.profiles
  for each row execute function public.kill_sessions_on_change();

-- Кто и когда менял заказ
create or replace function public.orders_stamp() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  new.customer := trim(coalesce(new.data ->> 'customer', ''));
  new.data := new.data - '_open';
  return new;
end $$;
drop trigger if exists orders_stamp on public.orders;
create trigger orders_stamp before insert or update on public.orders
  for each row execute function public.orders_stamp();

create or replace function public.orders_audit_delete() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into audit (user_id, email, action, detail)
  select auth.uid(), (select email from profiles where id = auth.uid()), 'order_deleted',
         old.id::text || ' ' || coalesce(old.data ->> 'part', '');
  return old;
end $$;
drop trigger if exists orders_audit_delete on public.orders;
create trigger orders_audit_delete after delete on public.orders
  for each row execute function public.orders_audit_delete();

-- ---------- Правила доступа (RLS) ----------
drop policy if exists orders_staff_select on public.orders;
drop policy if exists orders_staff_insert on public.orders;
drop policy if exists orders_staff_update on public.orders;
drop policy if exists orders_staff_delete on public.orders;
create policy orders_staff_select on public.orders for select to authenticated
  using (my_role() in ('admin', 'worker'));
create policy orders_staff_insert on public.orders for insert to authenticated
  with check (my_role() in ('admin', 'worker'));
create policy orders_staff_update on public.orders for update to authenticated
  using (my_role() in ('admin', 'worker')) with check (my_role() in ('admin', 'worker'));
create policy orders_staff_delete on public.orders for delete to authenticated
  using (my_role() in ('admin', 'worker'));
-- (заказчик читает заказы только через customer_orders(): свои и без цен)

drop policy if exists settings_staff_select on public.settings;
drop policy if exists settings_staff_insert on public.settings;
drop policy if exists settings_staff_update on public.settings;
create policy settings_staff_select on public.settings for select to authenticated
  using (my_role() in ('admin', 'worker'));
create policy settings_staff_insert on public.settings for insert to authenticated
  with check (my_role() in ('admin', 'worker'));
create policy settings_staff_update on public.settings for update to authenticated
  using (my_role() in ('admin', 'worker')) with check (my_role() in ('admin', 'worker'));

drop policy if exists profiles_admin_select on public.profiles;
create policy profiles_admin_select on public.profiles for select to authenticated
  using (my_role() = 'admin');
-- (создаёт, меняет и удаляет пользователей только функция admin-users)

drop policy if exists audit_admin_select on public.audit;
create policy audit_admin_select on public.audit for select to authenticated
  using (my_role() = 'admin');

-- Гостям (не вошедшим) функции не нужны
revoke execute on function public.start_second_factor(), public.confirm_second_factor(text),
  public.my_profile(), public.password_changed(), public.logout_session(),
  public.customer_orders(), public.customer_names() from anon, public;
grant execute on function public.start_second_factor(), public.confirm_second_factor(text),
  public.my_profile(), public.password_changed(), public.logout_session(),
  public.customer_orders(), public.customer_names(), public.my_role() to authenticated;
