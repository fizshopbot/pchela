// =====================================================================
//  «Пчела» — участки (Токарка, Фрезерка, Слесарка/Сборка, Упаковка).
//  Готовность участка считается по маршрутам деталей заказа:
//  участок готов, когда все детали, у которых он есть в маршруте, его прошли.
//  Общий файл для страниц «Токарка» (app.html) и «Общая» (overview.html).
// =====================================================================
const STAGES = [
  { key: 'turn', name: 'Токарка',           re: /токар/i },
  { key: 'mill', name: 'Фрезерка',          re: /фрез/i },
  { key: 'fit',  name: 'Слесарка / Сборка', re: /слесар|сборк/i, asm: true },
  { key: 'pack', name: 'Упаковка',          re: /упаков/i },
];
const SHIPPED = ['Отгружено', 'Оплачено'];

/* Состояние участка у заказа: { need, total, done, started } */
function stageState(o, st) {
  let total = 0, done = 0, started = 0;
  (o.parts || []).forEach(p => {
    if (p.type === 'assembly') {
      if (!st.asm) return;
      total++;
      if (p.asmDone) { done++; started++; }
      return;
    }
    const ops = p.ops || [];
    let first = -1, last = -1;
    ops.forEach((op, i) => { if (st.re.test(op)) { if (first < 0) first = i; last = i; } });
    if (first < 0) return;
    total++;
    const cur = +p.curIdx || 0;
    if (cur > last) done++;
    if (cur >= first) started++;
  });
  if (SHIPPED.includes(o.status)) done = total; // отгруженный заказ изготовлен целиком
  return { need: total > 0, total, done, started: started > 0 };
}

/* Запомнить даты: когда участок стал готов и когда заказ отгрузили.
   Для заказов, которые были готовы ещё до этой версии сайта, дата неизвестна — пишем ''.
   Возвращает true, если что-то поменялось. */
function stampStages(o, today) {
  const before = JSON.stringify([o.stageAt, o.shippedAt]);
  const init = !o.stageAt || typeof o.stageAt !== 'object';
  if (init) o.stageAt = {};
  STAGES.forEach(st => {
    const s = stageState(o, st);
    const complete = s.need && s.done === s.total;
    if (complete && !(st.key in o.stageAt)) o.stageAt[st.key] = init ? '' : today;
    if (!complete && st.key in o.stageAt) delete o.stageAt[st.key];
  });
  if (SHIPPED.includes(o.status)) { if (o.shippedAt === undefined) o.shippedAt = init ? '' : today; }
  else delete o.shippedAt;
  return JSON.stringify([o.stageAt, o.shippedAt]) !== before;
}
