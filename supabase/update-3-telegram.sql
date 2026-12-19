-- =====================================================================
--  «Пчела» — обновление 3: Telegram-бот уведомлений.
--  Вставьте ВЕСЬ файл в Supabase → SQL Editor → New query → Run.
--  Можно запускать повторно.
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
