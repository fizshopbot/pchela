-- =====================================================================
--  «Пчела» — обновление 2: чертежи в хранилище + история изменений заказа.
--  Вставьте ВЕСЬ файл в Supabase → SQL Editor → New query → Run.
--  Можно запускать повторно.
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
