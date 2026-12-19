-- =====================================================================
--  «Пчела» — обновление 7: роль «Фрезеровщик» и страница «Общая».
--  Вставьте ВЕСЬ файл в Supabase → SQL Editor → New query → Run.
--  Можно запускать повторно.
--
--  Роли:  admin    — Администратор (всё)
--         worker   — Токарь (бывший «Рабочий»: все страницы, кроме пользователей)
--         miller   — Фрезеровщик (пока — страница «Общая»; фрезерка и сборка — следующим этапом)
--         customer — Заказчик (страница «Общая», только свои заказы)
-- =====================================================================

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
