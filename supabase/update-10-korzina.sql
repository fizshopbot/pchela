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
