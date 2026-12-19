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
  role        text not null check (role in ('admin', 'worker', 'miller', 'customer')),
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

-- ---------- Разрешения на таблицы ----------
-- В новых проектах Supabase таблицы из SQL не открыты автоматически —
-- без этого сайт пишет «permission denied for table orders».
-- (Что именно видно каждому — всё равно решают правила RLS ниже.)
grant usage on schema public to authenticated, service_role;
grant select, insert, update, delete on public.orders to authenticated;
grant select, insert, update on public.settings to authenticated;
grant select on public.profiles, public.audit to authenticated;
grant all on public.profiles, public.orders, public.settings, public.audit,
  public.verified_sessions, public.login_nonces to service_role;
grant usage, select on all sequences in schema public to service_role;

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

-- =====================================================================
--  Чертежи в хранилище + история изменений (обновление 2)
-- =====================================================================

-- ---------- Чертежи: отдельное хранилище (бакет drawings) ----------
-- Файл лежит по пути <номер заказа>/<имя>.pdf. Бакет закрытый: открыть файл
-- можно только по временной ссылке, которую выдаёт сайт вошедшему пользователю.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('drawings', 'drawings', false, 20971520, array['application/pdf'])
on conflict (id) do update
  set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- Это заказ текущего заказчика? (папка файла = номер заказа)
create or replace function public.customer_owns_order(p_order text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from orders o
    where o.id::text = p_order
      and my_role() = 'customer'
      and coalesce(my_customer(), '') <> ''
      and lower(trim(o.customer)) = lower(trim(my_customer())))
$$;
revoke execute on function public.customer_owns_order(text) from anon, public;
grant execute on function public.customer_owns_order(text) to authenticated;

drop policy if exists drawings_staff_select   on storage.objects;
drop policy if exists drawings_staff_insert   on storage.objects;
drop policy if exists drawings_staff_update   on storage.objects;
drop policy if exists drawings_staff_delete   on storage.objects;
drop policy if exists drawings_customer_select on storage.objects;
create policy drawings_staff_select on storage.objects for select to authenticated
  using (bucket_id = 'drawings' and public.my_role() in ('admin', 'worker'));
create policy drawings_staff_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'drawings' and public.my_role() in ('admin', 'worker'));
create policy drawings_staff_update on storage.objects for update to authenticated
  using (bucket_id = 'drawings' and public.my_role() in ('admin', 'worker'))
  with check (bucket_id = 'drawings' and public.my_role() in ('admin', 'worker'));
create policy drawings_staff_delete on storage.objects for delete to authenticated
  using (bucket_id = 'drawings' and public.my_role() in ('admin', 'worker'));
-- Заказчик может только открыть чертежи СВОИХ заказов
create policy drawings_customer_select on storage.objects for select to authenticated
  using (bucket_id = 'drawings' and public.customer_owns_order((storage.foldername(name))[1]));


-- ---------- История изменений заказа ----------
create table if not exists public.order_history (
  id       bigserial primary key,
  order_id bigint not null,
  ts       timestamptz not null default now(),
  user_id  uuid,
  who      text,
  changes  text[] not null
);
create index if not exists order_history_order_idx on public.order_history (order_id, id desc);
alter table public.order_history enable row level security;
grant select on public.order_history to authenticated;
grant all on public.order_history to service_role;
grant usage, select on all sequences in schema public to service_role;

drop policy if exists order_history_staff_select on public.order_history;
create policy order_history_staff_select on public.order_history for select to authenticated
  using (my_role() in ('admin', 'worker'));

-- Что поменялось в заказе — человеческими словами
create or replace function public.order_changes(o jsonb, n jsonb) returns text[]
language plpgsql stable as $$
declare
  lines  text[] := '{}';
  labels jsonb := '{"part": "Название", "customer": "Заказчик", "status": "Статус", "notes": "Примечание",
                    "due": "Срок сдачи", "drawDate": "Дата чертежей", "qty": "Кол-во"}';
  k      text;
  np     jsonb;
  op     jsonb;
  nm     text;
  ci     int;
  nops   int;
begin
  for k in select key from jsonb_each(labels) loop
    if (o ->> k) is distinct from (n ->> k) then
      lines := lines || format('%s: %s → %s', labels ->> k,
        coalesce(nullif(o ->> k, ''), '—'), coalesce(nullif(n ->> k, ''), '—'));
    end if;
  end loop;

  for np in select value from jsonb_array_elements(coalesce(n -> 'parts', '[]'::jsonb)) loop
    if jsonb_typeof(np) <> 'object' then continue; end if;
    nm := coalesce(np ->> 'name', '?');
    op := null;
    select value into op from jsonb_array_elements(coalesce(o -> 'parts', '[]'::jsonb))
     where jsonb_typeof(value) = 'object' and value ->> 'name' = np ->> 'name' limit 1;
    if op is null then
      lines := lines || format('Добавлена позиция «%s»', nm);
      continue;
    end if;
    if (op ->> 'qty') is distinct from (np ->> 'qty') then
      lines := lines || format('«%s»: кол-во %s → %s', nm, coalesce(op ->> 'qty', '—'), coalesce(np ->> 'qty', '—'));
    end if;
    if (op -> 'ops') is distinct from (np -> 'ops') then
      lines := lines || format('«%s»: изменён маршрут', nm);
    end if;
    if (op ->> 'curIdx') is distinct from (np ->> 'curIdx') and jsonb_typeof(np -> 'ops') = 'array' then
      ci := coalesce(safe_num(np ->> 'curIdx'), 0)::int;
      nops := jsonb_array_length(np -> 'ops');
      lines := lines || format('«%s»: %s', nm,
        case when ci >= nops then 'все операции выполнены'
             else 'сейчас — ' || coalesce(np -> 'ops' ->> ci, '?') end);
    end if;
    if (op ->> 'asmDone') is distinct from (np ->> 'asmDone') then
      lines := lines || format('«%s»: %s', nm,
        case when np ->> 'asmDone' = 'true' then 'собрано' else 'сборка снята' end);
    end if;
    if (op -> 'pdf' ->> 'name') is distinct from (np -> 'pdf' ->> 'name') then
      lines := lines || case when np -> 'pdf' is null or jsonb_typeof(np -> 'pdf') = 'null'
                             then format('«%s»: удалён чертёж', nm)
                             else format('«%s»: прикреплён чертёж %s', nm, np -> 'pdf' ->> 'name') end;
    end if;
  end loop;

  for op in select value from jsonb_array_elements(coalesce(o -> 'parts', '[]'::jsonb)) loop
    if jsonb_typeof(op) <> 'object' then continue; end if;
    if not exists (select 1 from jsonb_array_elements(coalesce(n -> 'parts', '[]'::jsonb)) x
                   where x.value ->> 'name' = op ->> 'name') then
      lines := lines || format('Удалена позиция «%s»', coalesce(op ->> 'name', '?'));
    end if;
  end loop;
  return lines;
end $$;

create or replace function public.orders_history() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  ch   text[];
  who  text;
  last order_history;
begin
  if tg_op = 'INSERT' then
    ch := array['Заказ создан'];
  else
    ch := order_changes(old.data, new.data);
  end if;
  if coalesce(array_length(ch, 1), 0) = 0 then
    return new;
  end if;
  select coalesce(nullif(name, ''), email) into who from profiles where id = auth.uid();
  -- Несколько правок одного человека подряд (в пределах 3 минут) — одной записью
  select * into last from order_history where order_id = new.id order by id desc limit 1;
  if tg_op = 'UPDATE' and found and last.user_id is not distinct from auth.uid()
     and last.ts > now() - interval '3 minutes' then
    update order_history set changes = last.changes || ch, ts = now() where id = last.id;
  else
    insert into order_history (order_id, user_id, who, changes) values (new.id, auth.uid(), who, ch);
  end if;
  return new;
end $$;
drop trigger if exists orders_history on public.orders;
create trigger orders_history after insert or update on public.orders
  for each row execute function public.orders_history();

-- =====================================================================
--  Telegram-бот уведомлений (обновление 3)
-- =====================================================================

-- Расширения: pg_net — база может сама отправлять запросы боту,
-- pg_cron — расписание (утренняя сводка по срокам).
create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;

-- ---------- Привязка Telegram к пользователю ----------
alter table public.profiles add column if not exists telegram_chat_id bigint;
alter table public.profiles add column if not exists telegram_name text;
alter table public.profiles add column if not exists tg_notify boolean not null default true;

-- Служебные настройки бота (секрет, адрес функции). Закрыто от всех, кроме сервера.
create table if not exists public.bot_config (
  key   text primary key,
  value text not null
);
alter table public.bot_config enable row level security;
revoke all on public.bot_config from anon, authenticated;
grant all on public.bot_config to service_role;
insert into public.bot_config (key, value)
values ('notify_secret', replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''))
on conflict (key) do nothing;

-- Одноразовые коды для привязки (живут 15 минут)
create table if not exists public.tg_link_codes (
  code_hash text primary key,
  user_id   uuid not null references auth.users(id) on delete cascade,
  expires   timestamptz not null
);
alter table public.tg_link_codes enable row level security;
revoke all on public.tg_link_codes from anon, authenticated;
grant all on public.tg_link_codes to service_role;

-- Получить ссылку на бота для привязки (сотрудникам)
create or replace function public.create_tg_link() returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  bot  text;
  code text;
begin
  if my_role() not in ('admin', 'worker') then
    raise exception 'Уведомления в Telegram доступны сотрудникам';
  end if;
  select value into bot from bot_config where key = 'bot_username';
  if bot is null then
    raise exception 'Бот ещё не настроен: администратор должен нажать «Настроить бота» на странице «Пользователи»';
  end if;
  code := replace(gen_random_uuid()::text, '-', '');
  delete from tg_link_codes where user_id = auth.uid() or expires < now();
  insert into tg_link_codes (code_hash, user_id, expires)
  values (encode(sha256(convert_to(code, 'UTF8')), 'hex'), auth.uid(), now() + interval '15 minutes');
  return jsonb_build_object('bot', bot, 'code', code, 'url', 'https://t.me/' || bot || '?start=' || code);
end $$;

create or replace function public.tg_unlink() returns void
language sql volatile security definer set search_path = public as $$
  update profiles set telegram_chat_id = null, telegram_name = null
  where id = auth.uid() and my_role() is not null;
$$;

create or replace function public.tg_set_notify(p_on boolean) returns void
language sql volatile security definer set search_path = public as $$
  update profiles set tg_notify = p_on where id = auth.uid() and my_role() is not null;
$$;

-- Профиль для сайта — теперь с Telegram
create or replace function public.my_profile() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', p.id, 'email', p.email, 'name', p.name, 'role', p.role, 'customer', p.customer,
    'mustChange', p.must_change, 'verified', my_role() is not null,
    'showSum', coalesce((select value from settings where key = 'show_sum_to_customer'), 'true'::jsonb),
    'telegram', p.telegram_chat_id is not null, 'telegramName', p.telegram_name, 'tgNotify', p.tg_notify,
    'botReady', exists (select 1 from bot_config where key = 'bot_username'))
  from profiles p where p.id = auth.uid() and p.active
$$;

revoke execute on function public.create_tg_link(), public.tg_unlink(), public.tg_set_notify(boolean) from anon, public;
grant execute on function public.create_tg_link(), public.tg_unlink(), public.tg_set_notify(boolean) to authenticated;

-- ---------- Отправка события боту ----------
create or replace function public.bot_call(payload jsonb) returns void
language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  url    text;
  secret text;
begin
  select value into url from bot_config where key = 'function_url';
  select value into secret from bot_config where key = 'notify_secret';
  if url is null or secret is null then
    return; -- бот ещё не настроен — молча ничего не делаем
  end if;
  perform net.http_post(
    url := url,
    body := payload,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-pchela-secret', secret),
    timeout_milliseconds := 10000);
exception when others then
  -- уведомление не должно мешать сохранению заказа
  raise warning 'Пчела: не удалось отправить событие боту: %', sqlerrm;
end $$;
revoke execute on function public.bot_call(jsonb) from anon, authenticated, public;

-- Смена статуса заказа → уведомление
create or replace function public.orders_notify_status() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (old.data ->> 'status') is distinct from (new.data ->> 'status') then
    perform bot_call(jsonb_build_object(
      'action', 'status',
      'order_id', new.id,
      'part', new.data ->> 'part',
      'customer', new.data ->> 'customer',
      'due', new.data ->> 'due',
      'old', old.data ->> 'status',
      'new', new.data ->> 'status',
      'by', auth.uid()));
  end if;
  return new;
end $$;
drop trigger if exists orders_notify_status on public.orders;
create trigger orders_notify_status after update on public.orders
  for each row execute function public.orders_notify_status();

-- Утренняя сводка по срокам: каждый день в 08:00 по Москве (05:00 UTC)
create or replace function public.send_digest() returns void
language sql volatile security definer set search_path = public as $$
  select bot_call(jsonb_build_object('action', 'digest'));
$$;
revoke execute on function public.send_digest() from anon, authenticated, public;

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'pchela-digest';
  perform cron.schedule('pchela-digest', '0 5 * * *', 'select public.send_digest()');
end $$;

-- =====================================================================
--  Мгновенная синхронизация (обновление 4)
-- =====================================================================
-- Включаем рассылку изменений таблиц заказов и настроек (Supabase Realtime).
-- Кто что получит — решают те же правила доступа: заказчик чужих заказов не увидит.
do $$
begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'orders') then
    alter publication supabase_realtime add table public.orders;
  end if;
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'settings') then
    alter publication supabase_realtime add table public.settings;
  end if;
end $$;

-- =====================================================================
--  Закрытые документы (обновление 5)
-- =====================================================================

-- Закрытое хранилище файлов (до 50 МБ на файл — предел бесплатного тарифа)
insert into storage.buckets (id, name, public, file_size_limit)
values ('documents', 'documents', false, 52428800)
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

drop policy if exists documents_staff_select on storage.objects;
drop policy if exists documents_staff_insert on storage.objects;
drop policy if exists documents_staff_update on storage.objects;
drop policy if exists documents_staff_delete on storage.objects;
create policy documents_staff_select on storage.objects for select to authenticated
  using (bucket_id = 'documents' and public.my_role() in ('admin', 'worker'));
create policy documents_staff_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'documents' and public.my_role() in ('admin', 'worker'));
create policy documents_staff_update on storage.objects for update to authenticated
  using (bucket_id = 'documents' and public.my_role() in ('admin', 'worker'))
  with check (bucket_id = 'documents' and public.my_role() in ('admin', 'worker'));
create policy documents_staff_delete on storage.objects for delete to authenticated
  using (bucket_id = 'documents' and public.my_role() in ('admin', 'worker'));
-- (для заказчиков правил нет — значит, им закрыто всё)

-- Список документов: настоящее имя файла (с русскими буквами), размер, кто загрузил
create table if not exists public.documents (
  id          bigserial primary key,
  path        text not null unique,
  name        text not null,
  size        bigint not null default 0,
  mime        text not null default '',
  note        text not null default '',
  uploaded_by uuid,
  who         text,
  created_at  timestamptz not null default now()
);
alter table public.documents enable row level security;
grant select, insert, update, delete on public.documents to authenticated;
grant usage, select on sequence public.documents_id_seq to authenticated;
grant all on public.documents to service_role;

drop policy if exists documents_rows_select on public.documents;
drop policy if exists documents_rows_insert on public.documents;
drop policy if exists documents_rows_update on public.documents;
drop policy if exists documents_rows_delete on public.documents;
create policy documents_rows_select on public.documents for select to authenticated
  using (my_role() in ('admin', 'worker'));
create policy documents_rows_insert on public.documents for insert to authenticated
  with check (my_role() in ('admin', 'worker'));
create policy documents_rows_update on public.documents for update to authenticated
  using (my_role() in ('admin', 'worker')) with check (my_role() in ('admin', 'worker'));
create policy documents_rows_delete on public.documents for delete to authenticated
  using (my_role() in ('admin', 'worker'));

-- Кто загрузил — записывает сама база (подделать нельзя)
create or replace function public.documents_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.uploaded_by := auth.uid();
  select coalesce(nullif(name, ''), email) into new.who from profiles where id = auth.uid();
  new.created_at := now();
  return new;
end $$;
drop trigger if exists documents_stamp on public.documents;
create trigger documents_stamp before insert on public.documents
  for each row execute function public.documents_stamp();

-- Удаление документа — в журнал на странице «Пользователи»
create or replace function public.documents_audit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into audit (user_id, email, action, detail)
  select auth.uid(), (select email from profiles where id = auth.uid()),
         case when tg_op = 'INSERT' then 'document_added' else 'document_deleted' end,
         case when tg_op = 'INSERT' then new.name else old.name end;
  return coalesce(new, old);
end $$;
drop trigger if exists documents_audit on public.documents;
create trigger documents_audit after insert or delete on public.documents
  for each row execute function public.documents_audit();

-- ---------- Контроль места (сколько занято на бесплатном тарифе) ----------
-- Сколько занято: файлы (чертежи + документы) и база данных.
-- Пределы бесплатного тарифа: файлы — 1 ГБ, база — 500 МБ.
-- Если перейдёте на платный тариф — поменяйте два числа ниже и запустите файл ещё раз.
create or replace function public.usage_stats() returns jsonb
language plpgsql stable security definer set search_path = public, storage as $$
declare
  r jsonb;
begin
  -- смотреть могут сотрудники и сам сервер (бот)
  if coalesce(auth.jwt() ->> 'role', '') <> 'service_role'
     and coalesce(public.my_role(), '') not in ('admin', 'worker') then
    raise exception 'Нет доступа';
  end if;
  select jsonb_build_object(
    'files_limit', 1024::bigint * 1024 * 1024,   -- 1 ГБ
    'db_limit',     500::bigint * 1024 * 1024,   -- 500 МБ
    'db',           pg_database_size(current_database()),
    'files',        coalesce(sum(coalesce((o.metadata ->> 'size')::bigint, 0)), 0),
    'drawings',     coalesce(sum(coalesce((o.metadata ->> 'size')::bigint, 0)) filter (where o.bucket_id = 'drawings'), 0),
    'documents',    coalesce(sum(coalesce((o.metadata ->> 'size')::bigint, 0)) filter (where o.bucket_id = 'documents'), 0),
    'drawings_n',   count(*) filter (where o.bucket_id = 'drawings'),
    'documents_n',  count(*) filter (where o.bucket_id = 'documents'))
  into r
  from storage.objects o;
  return r;
end $$;
revoke execute on function public.usage_stats() from public, anon;
grant execute on function public.usage_stats() to authenticated, service_role;

-- ---------- Роль «Фрезеровщик» и страница «Общая» ----------
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('admin', 'worker', 'miller', 'customer'));

-- Заказы для страницы «Общая» у фрезеровщика: все заказы, но без цен
-- (без стоимости материала и нормочасов). Сотрудники берут заказы напрямую,
-- заказчик — через customer_orders().
create or replace function public.overview_orders() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  res jsonb;
begin
  if coalesce(my_role(), '') not in ('admin', 'worker', 'miller') then
    raise exception 'Нет доступа';
  end if;
  select coalesce(jsonb_agg(strip_order(o.data, '{}'::jsonb, false) order by o.id), '[]'::jsonb)
    into res
    from orders o;
  return res;
end $$;
revoke execute on function public.overview_orders() from public, anon;
grant execute on function public.overview_orders() to authenticated;

-- ---------- Страницы «Фрезерка» и «Сборка» ----------
-- Работы по заказу на участках: фрезерка (позиции) и сборка/упаковка (часы).
-- Одна строка на заказ; удаляется вместе с заказом.
create table if not exists public.order_work (
  order_id    bigint primary key references public.orders (id) on delete cascade,
  mill        jsonb not null default '[]'::jsonb,   -- [{name, src, qty, len, mark, thick, done, doneAt}]
  asm         jsonb not null default '{}'::jsonb,   -- {asmH, packH, asmDone, packDone, asmAt, packAt, note}
  updated_at  timestamptz not null default now(),
  updated_by  uuid
);
alter table public.order_work enable row level security;
grant select, insert, update, delete on public.order_work to authenticated;
grant all on public.order_work to service_role;

create or replace function public.order_work_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end $$;
drop trigger if exists order_work_stamp on public.order_work;
create trigger order_work_stamp before insert or update on public.order_work
  for each row execute function public.order_work_stamp();

drop policy if exists work_select on public.order_work;
drop policy if exists work_insert on public.order_work;
drop policy if exists work_update on public.order_work;
drop policy if exists work_delete on public.order_work;
create policy work_select on public.order_work for select to authenticated
  using (my_role() in ('admin', 'worker', 'miller'));
create policy work_insert on public.order_work for insert to authenticated
  with check (my_role() in ('admin', 'worker', 'miller'));
create policy work_update on public.order_work for update to authenticated
  using (my_role() in ('admin', 'worker', 'miller')) with check (my_role() in ('admin', 'worker', 'miller'));
create policy work_delete on public.order_work for delete to authenticated
  using (my_role() in ('admin', 'worker'));

-- Фрезеровщик может завести новый заказ (например, только пластины) прямо со своей страницы
drop policy if exists orders_miller_insert on public.orders;
create policy orders_miller_insert on public.orders for insert to authenticated
  with check (my_role() = 'miller');

-- Фрезеровщик видит цены фрезерки и сборки (но не токарки); меняют их админ и токарь
drop policy if exists settings_miller_select on public.settings;
create policy settings_miller_select on public.settings for select to authenticated
  using (my_role() = 'miller' and key in ('mill_rates', 'asm_rates'));

-- Для заказчика — только готовность участков, без метража, часов и сумм
create or replace function public.work_public(w jsonb) returns jsonb
language sql immutable as $$
  select case when w is null then null else jsonb_build_object(
    'mill', coalesce((select jsonb_agg(jsonb_build_object('done', coalesce(m ->> 'done', 'false')::boolean, 'doneAt', m -> 'doneAt'))
                        from jsonb_array_elements(case when jsonb_typeof(w -> 'mill') = 'array' then w -> 'mill' else '[]'::jsonb end) m
                       where jsonb_typeof(m) = 'object'), '[]'::jsonb),
    'asm', jsonb_build_object(
      'asmH',  case when coalesce(nullif(w #>> '{asm,asmH}', ''), '0') ~ '^[0-9.,]+$'
                     and replace(coalesce(nullif(w #>> '{asm,asmH}', ''), '0'), ',', '.')::numeric > 0 then 1 else 0 end,
      'packH', case when coalesce(nullif(w #>> '{asm,packH}', ''), '0') ~ '^[0-9.,]+$'
                     and replace(coalesce(nullif(w #>> '{asm,packH}', ''), '0'), ',', '.')::numeric > 0 then 1 else 0 end,
      'asmDone', w -> 'asm' -> 'asmDone', 'packDone', w -> 'asm' -> 'packDone',
      'asmAt', w -> 'asm' -> 'asmAt', 'packAt', w -> 'asm' -> 'packAt')) end
$$;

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
  select coalesce(jsonb_agg(
           strip_order(o.data, coalesce(rates, '{}'::jsonb), coalesce(show, true))
           || jsonb_build_object('_w', case when w.order_id is null then null else work_public(jsonb_build_object('mill', w.mill, 'asm', w.asm)) end)
           order by o.id), '[]'::jsonb)
    into res
    from orders o
    left join order_work w on w.order_id = o.id
   where coalesce(c, '') <> '' and lower(trim(o.customer)) = lower(trim(c));
  return res;
end $$;

create or replace function public.overview_orders() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  res jsonb;
begin
  if coalesce(my_role(), '') not in ('admin', 'worker', 'miller') then
    raise exception 'Нет доступа';
  end if;
  select coalesce(jsonb_agg(strip_order(o.data, '{}'::jsonb, false) order by o.id), '[]'::jsonb)
    into res
    from orders o;
  return res;
end $$;
revoke execute on function public.overview_orders() from public, anon;
grant execute on function public.overview_orders() to authenticated;

-- Мгновенная синхронизация страниц Фрезерка и Сборка между сессиями
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'order_work') then
    alter publication supabase_realtime add table public.order_work;
  end if;
end $$;

-- ---------- Сборка: слесарка и одна галочка «Готово» ----------
-- число из текста («2», «2,5», пусто) — для проверки «часы есть»
create or replace function public.work_num(t text) returns numeric
language sql immutable as $$
  select case when coalesce(t, '') ~ '^\s*[0-9]+([.,][0-9]+)?\s*$' then replace(trim(t), ',', '.')::numeric else 0 end
$$;

create or replace function public.work_public(w jsonb) returns jsonb
language sql immutable as $$
  select case when w is null then null else jsonb_build_object(
    'mill', coalesce((select jsonb_agg(jsonb_build_object('done', coalesce(m ->> 'done', 'false')::boolean, 'doneAt', m -> 'doneAt'))
                        from jsonb_array_elements(case when jsonb_typeof(w -> 'mill') = 'array' then w -> 'mill' else '[]'::jsonb end) m
                       where jsonb_typeof(m) = 'object'), '[]'::jsonb),
    'asm', jsonb_build_object(
      -- часы заказчику не показываем — только «есть / нет»
      'fitH',  case when public.work_num(w #>> '{asm,fitH}')  > 0 then 1 else 0 end,
      'asmH',  case when public.work_num(w #>> '{asm,asmH}')  > 0 then 1 else 0 end,
      'packH', case when public.work_num(w #>> '{asm,packH}') > 0 then 1 else 0 end,
      'done', w -> 'asm' -> 'done', 'doneAt', w -> 'asm' -> 'doneAt',
      'asmDone', w -> 'asm' -> 'asmDone', 'packDone', w -> 'asm' -> 'packDone',
      'asmAt', w -> 'asm' -> 'asmAt', 'packAt', w -> 'asm' -> 'packAt')) end
$$;
-- =====================================================================
--  Обновление 15: «Корзина» — удалённые заказы можно вернуть
--  Запустить один раз: Supabase → SQL Editor → New query → вставить всё → Run
-- =====================================================================

-- Сюда база сама кладёт копию каждого удалённого заказа (вместе с фрезеркой и сборкой)
create table if not exists public.orders_trash (
  id         bigint primary key,          -- номер заказа
  data       jsonb not null,              -- сам заказ (как был перед удалением)
  work       jsonb,                       -- фрезерка/сборка этого заказа
  deleted_at timestamptz not null default now(),
  user_id    uuid,
  who        text
);
create index if not exists orders_trash_time_idx on public.orders_trash (deleted_at desc);
alter table public.orders_trash enable row level security;
grant select on public.orders_trash to authenticated;
grant all on public.orders_trash to service_role;
drop policy if exists orders_trash_staff_select on public.orders_trash;
create policy orders_trash_staff_select on public.orders_trash for select to authenticated
  using (my_role() in ('admin', 'worker'));

-- Перед удалением заказа (ещё до того, как сотрутся его фрезерка и сборка) — копия в корзину
create or replace function public.orders_to_trash() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into orders_trash (id, data, work, user_id, who)
  select old.id, old.data,
         (select jsonb_build_object('mill', w.mill, 'asm', w.asm) from order_work w where w.order_id = old.id),
         auth.uid(),
         (select coalesce(nullif(name, ''), email) from profiles where id = auth.uid())
  on conflict (id) do update
    set data = excluded.data, work = excluded.work, deleted_at = now(),
        user_id = excluded.user_id, who = excluded.who;
  return old;
end $$;
drop trigger if exists orders_to_trash on public.orders;
create trigger orders_to_trash before delete on public.orders
  for each row execute function public.orders_to_trash();

-- Вернуть заказ из корзины (кнопка «Вернуть» на странице «Токарка» → «Корзина»)
create or replace function public.restore_order(oid bigint) returns boolean
language plpgsql security definer set search_path = public as $$
declare t orders_trash;
begin
  if my_role() not in ('admin', 'worker') then raise exception 'Нет доступа'; end if;
  select * into t from orders_trash where id = oid;
  if not found then return false; end if;
  insert into orders (id, data) values (t.id, t.data) on conflict (id) do nothing;
  if t.work is not null then
    insert into order_work (order_id, mill, asm)
    values (t.id, coalesce(t.work -> 'mill', '[]'::jsonb), coalesce(t.work -> 'asm', '{}'::jsonb))
    on conflict (order_id) do nothing;
  end if;
  delete from orders_trash where id = oid;
  insert into audit (user_id, email, action, detail)
  select auth.uid(), (select email from profiles where id = auth.uid()), 'order_restored',
         t.id::text || ' ' || coalesce(t.data ->> 'part', '');
  return true;
end $$;
revoke all on function public.restore_order(bigint) from public, anon;
grant execute on function public.restore_order(bigint) to authenticated;

-- Корзина хранит заказы 180 дней — старее чистятся сами при каждом новом удалении
create or replace function public.trash_cleanup() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from orders_trash where deleted_at < now() - interval '180 days';
  return null;
end $$;
drop trigger if exists orders_trash_cleanup on public.orders;
create trigger orders_trash_cleanup after delete on public.orders
  for each statement execute function public.trash_cleanup();
