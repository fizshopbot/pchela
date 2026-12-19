// =====================================================================
//  «Пчела» — участки на странице «Общая»: Токарка, Фрезерка (пластика), Слесарка/Сборка.
//  Готовность считается сама:
//   • Токарка — по маршрутам деталей на странице «Токарка» (участок готов, когда все детали его прошли);
//   • Фрезерка (пластика) — по странице «Фрезерка»: позиции, отмеченные «готово»;
//   • Слесарка / Сборка — по слесарке в маршрутах деталей и по галочке «готово» на странице «Сборка».
//  Общий файл для страниц Токарка, Общая, Фрезерка, Сборка.
// =====================================================================
const STAGES = [
  { key: 'turn',  name: 'Токарка',             re: /токар/i },
  { key: 'plate', name: 'Фрезерка (пластика)', work: 'plate' },
  { key: 'fit',   name: 'Слесарка / Сборка',   re: /слесар|сборк/i, asm: true, work: 'asm' },
];
const SHIPPED = ['Отгружено', 'Оплачено'];
const numV = v => { const n = parseFloat(String(v ?? '').replace(',', '.')); return isFinite(n) ? n : 0; };

/* Состояние участка у заказа: { need, total, done, started, opsTotal, workAts }
   withWork=false — только маршруты деталей (для отметок дат на странице «Токарка») */
function stageState(o, st, withWork = true) {
  let total = 0, done = 0, started = 0, opsTotal = 0;
  const workAts = [];
  if (st.re) (o.parts || []).forEach(p => {
    if (p.type === 'assembly') {
      if (!st.asm) return;
      total++; opsTotal++;
      if (p.asmDone) { done++; started++; }
      return;
    }
    const ops = p.ops || [];
    let first = -1, last = -1;
    ops.forEach((op, i) => { if (st.re.test(op)) { if (first < 0) first = i; last = i; } });
    if (first < 0) return;
    total++; opsTotal++;
    const cur = +p.curIdx || 0;
    if (cur > last) done++;
    if (cur >= first) started++;
  });
  const w = withWork && o._w;
  if (w && st.work === 'plate') {
    (Array.isArray(w.mill) ? w.mill : []).forEach(m => {
      total++;
      if (m && m.done) { done++; started++; workAts.push(m.doneAt || ''); }
    });
  }
  if (w && w.asm && st.work === 'asm') {
    const a = w.asm, fin = asmDoneOf(a), hours = asmHours(w);
    if (hours > 0 || fin) {
      total++;
      if (fin) { done++; started++; workAts.push(a.doneAt || a.asmAt || ''); }
      else if (hours > 0) started++;
    }
  }
  if (SHIPPED.includes(o.status)) done = total; // отгруженный заказ изготовлен целиком
  return { need: total > 0, total, done, started: started > 0, opsTotal, workAts };
}

/* Дата готовности участка: самая поздняя из известных ('' — если неизвестна) */
function stageDate(o, st, s) {
  const ds = [...s.workAts];
  if (s.opsTotal) ds.push((o.stageAt || {})[st.key] || '');
  const known = ds.filter(Boolean).sort();
  return known.length ? known[known.length - 1] : '';
}

/* Запомнить даты: когда участок (по маршрутам деталей) стал готов и когда заказ отгрузили.
   Для заказов, которые были готовы ещё до этой версии сайта, дата неизвестна — пишем ''.
   Возвращает true, если что-то поменялось. */
function stampStages(o, today) {
  const before = JSON.stringify([o.stageAt, o.shippedAt]);
  const init = !o.stageAt || typeof o.stageAt !== 'object';
  if (init) o.stageAt = {};
  STAGES.forEach(st => {
    if (!st.re) return;
    const s = stageState(o, st, false);
    const complete = s.need && s.done === s.total;
    if (complete && !(st.key in o.stageAt)) o.stageAt[st.key] = init ? '' : today;
    if (!complete && st.key in o.stageAt) delete o.stageAt[st.key];
  });
  if (SHIPPED.includes(o.status)) { if (o.shippedAt === undefined) o.shippedAt = init ? '' : today; }
  else delete o.shippedAt;
  return JSON.stringify([o.stageAt, o.shippedAt]) !== before;
}

/* ---------- Деньги фрезерки и сборки ---------- */
/* Ставка года: rates = {2026: 150, …}; если на год нет — ставка текущего года */
function rateOfYear(rates, iso) {
  const m = /^(\d{4})/.exec(iso || ''), y = m ? m[1] : String(new Date().getFullYear());
  if (rates && rates[y] !== undefined && rates[y] !== '') return numV(rates[y]);
  return numV(rates && rates[new Date().getFullYear()]);
}
/* Фрезерка: стоимость за ед. = материал/кооп (₽) + погонный метраж × цена метра года;
   сумма позиции = стоимость за ед. × кол-во деталей (не указано — 1 шт.) */
const millPcs = m => numV(m.qty) || 1;
/* Погонный метраж у позиции вводится в мм, цена в шапке — за метр */
function millPosUnit(o, m, millRates) { return numV(m.mat) + numV(m.len) / 1000 * rateOfYear(millRates, o.drawDate); }
function millPosSum(o, m, millRates) { return millPosUnit(o, m, millRates) * millPcs(m); }
function millSum(o, w, millRates) { return ((w && w.mill) || []).reduce((s, m) => s + millPosSum(o, m, millRates), 0); }
function millMatSum(w) { return ((w && w.mill) || []).reduce((s, m) => s + numV(m.mat) * millPcs(m), 0); }
/* метраж заказа, мм (метраж позиции × кол-во) */
function millLen(w) { return ((w && w.mill) || []).reduce((s, m) => s + numV(m.len) * millPcs(m), 0); }
function millQty(w) { return ((w && w.mill) || []).reduce((s, m) => s + (numV(m.qty) || 0), 0); }
/* Сборка: сумма = (слесарка + сборка + упаковка, ч) × цена нормочаса сборки года */
function asmHours(w) { const a = (w && w.asm) || {}; return numV(a.fitH) + numV(a.asmH) + numV(a.packH); }
/* «Готово» на странице «Сборка» (раньше было две галочки — сборка и упаковка) */
function asmDoneOf(a) { return !!(a && (a.done || (a.done == null && a.asmDone && (a.packDone || !numV(a.packH))))); }
function asmSum(o, w, asmRates) { return asmHours(w) * rateOfYear(asmRates, o.drawDate); }
