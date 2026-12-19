-- =====================================================================
--  «Пчела» — обновление 5: закрытые документы (видят только админ и рабочие).
--  Вставьте ВЕСЬ файл в Supabase → SQL Editor → New query → Run.
--  Можно запускать повторно.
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
