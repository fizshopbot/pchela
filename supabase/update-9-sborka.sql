-- =====================================================================
--  «Пчела» — обновление 9: на странице «Сборка» появились слесарка и одна галочка «Готово».
--  Заказчику на «Общей» нужно видеть эту галочку. Вставьте ВЕСЬ файл в
--  Supabase → SQL Editor → New query → Run. Можно запускать повторно.
-- =====================================================================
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
