-- =====================================================================
--  «Пчела» — обновление 6: контроль места на бесплатном тарифе Supabase.
--  Вставьте ВЕСЬ файл в Supabase → SQL Editor → New query → Run.
--  Можно запускать повторно.
-- =====================================================================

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
