-- =====================================================================
--  «Пчела» — обновление 8: страницы «Фрезерка» и «Сборка».
--  Вставьте ВЕСЬ файл в Supabase → SQL Editor → New query → Run.
--  Можно запускать повторно. Сначала должно быть поставлено обновление 7.
-- =====================================================================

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
