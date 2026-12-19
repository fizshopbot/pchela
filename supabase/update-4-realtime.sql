-- =====================================================================
--  «Пчела» — обновление 4: мгновенная синхронизация между пользователями.
--  Вставьте ВЕСЬ файл в Supabase → SQL Editor → New query → Run.
--  Можно запускать повторно.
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
