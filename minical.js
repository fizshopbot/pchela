// =====================================================================
//  «Пчела» — маленький календарь сроков в шапке (Общая, Фрезерка, Сборка, Аналитика).
//  Такой же, как на «Токарке»: точка — срок отгрузки, красная — просрочено.
//  MiniCal.mount(элемент, () => заказы, { link: true }) ; MiniCal.render() — перерисовать.
// =====================================================================
(function () {
  const NAMES = ['янв', 'фев', 'мар', 'апр', 'май', 'июн', 'июл', 'авг', 'сен', 'окт', 'ноя', 'дек'];
  const CLOSED_ST = ['Готов к отгрузке', 'Отгружено', 'Оплачено'];
  const p2 = n => String(n).padStart(2, '0');
  const escH = s => String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  let el = null, getOrders = () => [], year, month, opts = {};

  function render() {
    if (!el) return;
    const now = new Date();
    if (year === undefined) { year = now.getFullYear(); month = now.getMonth(); }
    const todayIso = `${now.getFullYear()}-${p2(now.getMonth() + 1)}-${p2(now.getDate())}`;
    const due = new Map();
    (getOrders() || []).forEach(o => {
      if (!o || !o.due || CLOSED_ST.includes(o.status)) return;
      const m = due.get(o.due) || { late: false, list: [] };
      m.list.push(`${o.customer ? o.customer + ': ' : ''}${o.part} (${o.qty || 1} шт.)`);
      m.late = m.late || o.due < todayIso;
      due.set(o.due, m);
    });
    const first = new Date(year, month, 1), days = new Date(year, month + 1, 0).getDate(), off = (first.getDay() + 6) % 7;
    let g = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'].map(d => `<span class="dow">${d}</span>`).join('');
    for (let i = 0; i < off; i++) g += '<span class="day other"></span>';
    for (let d = 1; d <= days; d++) {
      const iso = `${year}-${p2(month + 1)}-${p2(d)}`, mk = due.get(iso);
      const tip = mk ? ` title="К отгрузке: ${escH(mk.list.join('; '))}${mk.late ? ' (ПРОСРОЧЕНО)' : ''}"` : '';
      g += `<span class="day${iso === todayIso ? ' today' : ''}${mk ? ' has-due' : ''}"${tip}>${d}${mk ? `<i class="dot ${mk.late ? 'late' : 'due'}"></i>` : ''}</span>`;
    }
    el.innerHTML = `<div class="cal-head"><button type="button" data-d="-1" title="Предыдущий месяц">‹</button>`
      + `<span class="month">${NAMES[month]} ${String(year).slice(-2)}</span><button type="button" data-d="1" title="Следующий месяц">›</button></div>`
      + `<div class="cal-grid">${g}</div>`
      + `<div class="cal-legend"><span><i style="background:var(--blue-dark)"></i> срок</span><span><i style="background:var(--danger)"></i> просрочен</span><span><i style="background:var(--blue)"></i> сегодня</span></div>`
      + (opts.link ? '<a href="calendar.html" class="cal-open">Открыть календарь сроков →</a>' : '');
  }
  function shift(d) {
    month += d;
    if (month < 0) { month = 11; year--; }
    if (month > 11) { month = 0; year++; }
    render();
  }
  window.MiniCal = {
    mount(node, fn, o) {
      el = node; getOrders = fn || (() => []); opts = o || {};
      if (!el) return;
      el.addEventListener('click', e => { const b = e.target.closest('button[data-d]'); if (b) shift(+b.dataset.d); });
      render();
    },
    render,
    // какой месяц сейчас открыт в календаре шапки (для «Удалить данные за месяц / за год»)
    current() { const n = new Date(); return { year: year === undefined ? n.getFullYear() : year, month: month === undefined ? n.getMonth() : month }; },
  };
})();
