// =====================================================================
//  «Пчела» — общее для страниц Фрезерка и Сборка:
//  вход, загрузка заказов и работ, шапка с меню, смена пароля, выход, тема.
// =====================================================================
const ROLE_NAMES = { admin: 'Администратор', worker: 'Токарь', miller: 'Фрезеровщик', customer: 'Заказчик' };
const MONTHS_FULL = ['Январь', 'Февраль', 'Март', 'Апрель', 'Май', 'Июнь', 'Июль', 'Август', 'Сентябрь', 'Октябрь', 'Ноябрь', 'Декабрь'];
const $ = id => document.getElementById(id);
const esc = s => String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
const errText = e => (e && (e.message || e.error_description)) || String(e);
function plural(n, one, few, many) {
  const m10 = n % 10, m100 = n % 100;
  return m10 === 1 && m100 !== 11 ? one : m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14) ? few : many;
}
const pad2 = n => String(n).padStart(2, '0');
const todayIso = () => { const d = new Date(); return `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())}`; };
function fmtD(iso) { const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso || ''); return m ? `${m[3]}.${m[2]}.${m[1]}` : ''; }
const money = v => new Intl.NumberFormat('ru-RU', { maximumFractionDigits: 0 }).format(Math.round(v || 0));
const num2 = v => (Math.round((v || 0) * 100) / 100).toLocaleString('ru-RU');

let ME = null, STAFF = false;

async function withRetry(fn, tries = 3) {
  let last;
  for (let i = 0; i < tries; i++) {
    try { return await fn(); } catch (e) { last = e; await new Promise(r => setTimeout(r, 900 * (i + 1))); }
  }
  throw last;
}

/* Проверка входа. allowed — роли, которым можно на эту страницу; остальных — на «Общую» */
async function guardPage(allowed) {
  const { data: { session } } = await sb.auth.getSession();
  if (!session) { location.href = 'index.html'; return false; }
  const { data: me, error } = await sb.rpc('my_profile');
  if (error) throw error;
  if (!me || !me.verified) { await sb.auth.signOut({ scope: 'local' }); location.href = 'index.html'; return false; }
  if (!allowed.includes(me.role)) { location.replace('overview.html'); return false; }
  ME = me;
  STAFF = ['admin', 'worker'].includes(me.role);
  renderNav();
  if (me.mustChange) showPw(true);
  return true;
}

/* ---------- Шапка: вкладки страниц и блок пользователя ---------- */
function renderNav() {
  const page = location.pathname.split('/').pop() || 'app.html';
  const r = ME.role, staff = STAFF, mill = staff || r === 'miller';
  const tabs = [
    ['overview.html', '🗂 Общая', r !== 'customer'],
    ['app.html', '🔧 Токарка', staff],
    ['milling.html', '🛠 Фрезерка', mill],
    ['assembly.html', '🔩 Сборка', mill],
    ['analytics.html', '📊 Аналитика', staff],
  ].filter(l => l[2]);
  const pt = $('pageTabs');
  if (pt) {
    pt.innerHTML = tabs.length > 1 ? tabs.map(([h, t]) => `<a href="${h}"${h === page ? ' class="cur"' : ''}>${t}</a>`).join('') : '';
    pt.hidden = tabs.length <= 1;
  }
  const ub = $('userBox');
  if (ub) ub.innerHTML = `<div class="u-who"><b>${esc(ME.name || ME.email)}</b> <span>${esc(ROLE_NAMES[r] || '')}${r === 'customer' && ME.customer ? ' · ' + esc(ME.customer) : ''}</span></div>`
    + (staff ? '<a href="documents.html">📁 Документы</a><a href="app.html#telegram" title="Уведомления в Telegram — настраиваются на странице «Токарка»">🔔 Telegram</a>' : '')
    + (r === 'admin' ? '<a href="users.html">👥 Пользователи</a>' : '')
    + `<button id="themeBtn" onclick="toggleTheme()" title="Светлая / тёмная тема">${document.documentElement.dataset.theme === 'dark' ? '☀️ Светлая тема' : '🌙 Тёмная тема'}</button>`
    + '<button onclick="showPw(false)">Пароль</button><button onclick="logout()">Выйти</button>';
}
function toggleTheme() {
  const t = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
  document.documentElement.dataset.theme = t;
  try { localStorage.setItem('pchela_theme', t); } catch (e) {}
  const b = $('themeBtn'); if (b) b.textContent = t === 'dark' ? '☀️ Светлая тема' : '🌙 Тёмная тема';
}

/* ---------- Заказы ---------- */
/* Сотрудники — из памяти браузера + только изменения (как на «Токарке»);
   фрезеровщик — через базу, все заказы без цен токарки */
async function loadOrdersList(prev) {
  if (!STAFF) {
    return withRetry(async () => {
      const { data, error } = await sb.rpc('overview_orders');
      if (error) throw error;
      return data || [];
    });
  }
  const key = 'pchela_cache_1_' + ME.id;
  let cache = null;
  try { cache = JSON.parse(localStorage.getItem(key) || 'null'); if (!cache || cache.v !== 1 || !cache.rows) cache = null; } catch (e) {}
  const known = new Map(cache ? Object.entries(cache.rows).map(([id, r]) => [+id, r]) : []);
  if (cache && prev && !prev.length && typeof onCachePaint === 'function') onCachePaint([...known.values()].map(r => r.d));
  const stamps = await withRetry(async () => {
    const all = [];
    for (let from = 0; ; from += 1000) {
      const { data, error } = await sb.from('orders').select('id, updated_at').order('id').range(from, from + 999);
      if (error) throw error;
      all.push(...data);
      if (data.length < 1000) break;
    }
    return all;
  });
  const need = stamps.filter(r => !known.has(r.id) || known.get(r.id).u !== r.updated_at).map(r => r.id);
  for (let i = 0; i < need.length; i += 100) {
    const ids = need.slice(i, i + 100);
    const rows = await withRetry(async () => {
      const { data, error } = await sb.from('orders').select('id, updated_at, data').in('id', ids);
      if (error) throw error;
      return data;
    });
    rows.forEach(r => known.set(r.id, { u: r.updated_at, d: r.data }));
  }
  const alive = new Set(stamps.map(r => r.id)), rows = {};
  known.forEach((r, id) => { if (alive.has(id)) rows[id] = r; });
  if (need.length || !cache || Object.keys(cache.rows).length !== Object.keys(rows).length) {
    try {
      let rates = cache ? cache.rates : null;
      if (!rates) { const { data } = await sb.from('settings').select('value').eq('key', 'rates').maybeSingle(); rates = (data && data.value) || {}; }
      localStorage.setItem(key, JSON.stringify({ v: 1, rows, rates }));
    } catch (e) { /* память браузера переполнена — не страшно */ }
  }
  return Object.values(rows).map(r => r.d);
}
/* Работы на участках: Map id заказа → {mill, asm} */
async function loadWork() {
  const map = new Map();
  for (let from = 0; ; from += 1000) {
    const data = await withRetry(async () => {
      const { data, error } = await sb.from('order_work').select('order_id, mill, asm').order('order_id').range(from, from + 999);
      if (error) throw error;
      return data;
    });
    data.forEach(r => map.set(r.order_id, { mill: Array.isArray(r.mill) ? r.mill : [], asm: r.asm || {} }));
    if (data.length < 1000) break;
  }
  return map;
}
async function loadSetting(key) {
  const { data, error } = await sb.from('settings').select('value').eq('key', key).maybeSingle();
  if (error) throw error;
  return (data && data.value) || {};
}

/* ---------- Пароль и выход ---------- */
let pwForced = false;
function ensurePwModal() {
  if ($('pwBg')) return;
  const d = document.createElement('div');
  d.className = 'modal-bg'; d.id = 'pwBg';
  d.innerHTML = `<div class="modal" style="width:min(420px,94vw)"><h2>Смена пароля</h2>
    <div class="hint" id="pwHint"></div>
    <label>Новый пароль — не короче 8 символов, буквы и цифры</label><input id="pwNew" type="password" autocomplete="new-password">
    <label>Повторите новый пароль</label><input id="pwNew2" type="password" autocomplete="new-password">
    <div class="err" id="pwErr"></div>
    <div class="btns"><button id="pwCancel" onclick="closePw()">Отмена</button><button class="primary" onclick="changePw()">Сохранить</button></div></div>`;
  document.body.appendChild(d);
}
function showPw(forced) {
  ensurePwModal();
  pwForced = !!forced;
  ['pwNew', 'pwNew2'].forEach(id => { $(id).value = ''; });
  $('pwErr').textContent = '';
  $('pwCancel').hidden = pwForced;
  $('pwHint').textContent = pwForced ? 'Вы вошли с временным паролем, который выдал администратор. Придумайте свой — дальше входите с ним.' : '';
  $('pwBg').classList.add('open');
  $('pwNew').focus();
}
function closePw() { if (!pwForced) $('pwBg').classList.remove('open'); }
async function changePw() {
  const pw = $('pwNew').value;
  if (pw !== $('pwNew2').value) { $('pwErr').textContent = 'Новые пароли не совпадают'; return; }
  if (pw.length < 8 || !/\d/.test(pw) || !/\D/.test(pw)) { $('pwErr').textContent = 'Нужно не короче 8 символов, буквы и цифры'; return; }
  try {
    const { error } = await sb.auth.updateUser({ password: pw });
    if (error) throw new Error(/different from the old/i.test(error.message) ? 'Новый пароль должен отличаться от старого' : error.message);
    const r = await sb.rpc('password_changed');
    if (r.error) throw r.error;
    pwForced = false;
    $('pwBg').classList.remove('open');
    alert('Пароль изменён');
  } catch (e) { $('pwErr').textContent = errText(e); }
}
async function logout() {
  if (typeof pendingWork !== 'undefined' && pendingWork() && !confirm('Ещё идёт сохранение. Всё равно выйти?')) return;
  try { await sb.rpc('logout_session'); } catch (e) {}
  try { Object.keys(localStorage).filter(k => k.startsWith('pchela_cache_')).forEach(k => localStorage.removeItem(k)); } catch (e) {}
  await sb.auth.signOut({ scope: 'local' });
  location.href = 'index.html';
}

/* ---------- Excel: импорт, экспорт, шаблон ---------- */
let XLSX_P = null;
function loadXLSX() {
  if (window.XLSX) return Promise.resolve(window.XLSX);
  if (!XLSX_P) XLSX_P = new Promise((res, rej) => {
    const sc = document.createElement('script');
    sc.src = 'https://cdn.jsdelivr.net/npm/xlsx@0.18.5/dist/xlsx.full.min.js';
    sc.onload = () => res(window.XLSX);
    sc.onerror = () => { XLSX_P = null; rej(new Error('Не загрузилась библиотека Excel — проверьте интернет')); };
    document.head.appendChild(sc);
  });
  return XLSX_P;
}
/* Сохранить таблицу в .xlsx: headers — заголовки, rows — массивы значений */
async function saveXlsx(fileName, sheetName, headers, rows, widths) {
  const X = await loadXLSX();
  const ws = X.utils.aoa_to_sheet([headers, ...rows]);
  ws['!cols'] = headers.map((h, i) => ({ wch: (widths && widths[i]) || Math.max(10, String(h).length + 2) }));
  const wb = X.utils.book_new();
  X.utils.book_append_sheet(wb, ws, sheetName.slice(0, 31));
  X.writeFile(wb, fileName);
}
/* Прочитать первый лист: массив строк-объектов { 'заголовок в нижнем регистре': значение } */
async function readXlsx(file) {
  const X = await loadXLSX();
  const wb = X.read(await file.arrayBuffer(), { type: 'array', cellDates: true });
  const ws = wb.Sheets[wb.SheetNames[0]];
  const aoa = X.utils.sheet_to_json(ws, { header: 1, raw: true, defval: '' });
  // строка заголовков — первая, где есть «наименование»
  const hi = aoa.findIndex(r => r.some(c => /наименование/i.test(String(c))));
  if (hi < 0) throw new Error('Не нашёл строку заголовков (должен быть столбец «Наименование заказа»). Скачайте «Шаблон импорта».');
  const heads = aoa[hi].map(h => String(h).toLowerCase().replace(/\s+/g, ' ').trim());
  return aoa.slice(hi + 1).filter(r => r.some(c => String(c).trim() !== ''))
    .map(r => Object.fromEntries(heads.map((h, i) => [h, r[i]])));
}
/* Взять значение по началу заголовка: col(row, 'дата пост') */
function col(row, ...starts) {
  for (const st of starts) {
    const k = Object.keys(row).find(h => h.startsWith(st));
    if (k !== undefined && String(row[k]).trim() !== '') return row[k];
  }
  return '';
}
/* Дата из Excel → «ГГГГ-ММ-ДД» */
function xDate(v) {
  if (v instanceof Date && !isNaN(v)) { const d = new Date(v.getTime() + 12 * 3600e3); return `${d.getUTCFullYear()}-${pad2(d.getUTCMonth() + 1)}-${pad2(d.getUTCDate())}`; }
  if (typeof v === 'number' && v > 20000 && v < 80000) { const d = new Date(Math.round((v - 25569) * 864e5)); return `${d.getUTCFullYear()}-${pad2(d.getUTCMonth() + 1)}-${pad2(d.getUTCDate())}`; }
  const s = String(v || '').trim();
  let m = /^(\d{1,2})[.\/-](\d{1,2})[.\/-](\d{2,4})/.exec(s);
  if (m) { const y = m[3].length === 2 ? '20' + m[3] : m[3]; return `${y}-${pad2(+m[2])}-${pad2(+m[1])}`; }
  m = /^(\d{4})-(\d{2})-(\d{2})/.exec(s);
  return m ? `${m[1]}-${m[2]}-${m[3]}` : '';
}
const yes = v => /^(да|1|true|✓|готов|готово|\+|x|х)$/i.test(String(v ?? '').trim());
/* Найти заказ по наименованию (и заказчику, если указан) — или null */
function findOrder(list, name, cust) {
  const n = String(name).trim().toLowerCase(), c = String(cust || '').trim().toLowerCase();
  const same = list.filter(o => String(o.part || '').trim().toLowerCase() === n);
  return (c && same.find(o => String(o.customer || '').trim().toLowerCase() === c)) || same[0] || null;
}
/* Новый заказ (без деталей токарки) — в базу */
async function insertOrder(list, fields) {
  const used = new Set(list.map(o => o.id));
  let id = Date.now(); while (used.has(id)) id++;
  const o = { id, customer: '', part: '', drawDate: todayIso(), qty: 1, due: '', parts: [], status: 'В работе', notes: '', ...fields };
  const { error } = await sb.from('orders').insert({ id, data: o });
  if (error) throw error;
  list.push(o);
  return o;
}

/* =====================================================================
   «Удалить данные за месяц / за год» на страницах Общая, Фрезерка, Сборка.
   Период — месяц (или год), открытый в календаре шапки, по дате заказа.
   ===================================================================== */
function periodOf(scope) {
  const c = window.MiniCal && MiniCal.current ? MiniCal.current() : { year: new Date().getFullYear(), month: new Date().getMonth() };
  return scope === 'month'
    ? { prefix: `${c.year}-${pad2(c.month + 1)}`, label: `${MONTHS_FULL[c.month].toLowerCase()} ${c.year}` }
    : { prefix: String(c.year), label: `${c.year} год` };
}
function confirmWipe(what, per, list) {
  const names = list.slice(0, 5).map(o => `${o.customer ? o.customer + ': ' : ''}${o.part || 'без названия'}`).join('; ');
  const more = list.length > 5 ? `\n… и ещё ${list.length - 5}` : '';
  return confirm(`${what} за ${per.label} — заказов: ${list.length}\n${names}${more}\n\nВернуть можно будет из «Корзины» на вкладке «Токарка». Продолжить?`);
}
const cleanOrder = o => { const d = {}; for (const k in o) if (k[0] !== '_') d[k] = o[k]; return d; };
/* Удалить заказы целиком (вместе с данными фрезерки/сборки и чертежами) */
async function deleteOrdersFully(list) {
  const ids = list.map(o => o.id);
  const files = list.flatMap(o => (o.parts || []).map(p => p && p.pdf && p.pdf.path).filter(Boolean));
  for (let i = 0; i < ids.length; i += 200) {
    const { error } = await sb.from('orders').delete().in('id', ids.slice(i, i + 200));
    if (error) throw error;
  }
  if (files.length) { const { error } = await sb.storage.from('drawings').remove(files); if (error) console.warn('Чертежи не удалились', error); }
}
/* Стереть данные одного участка ('mill' — фрезерка, 'asm' — сборка) у заказов.
   Если заказ заводили только под этот участок и больше в нём ничего нет — удаляется целиком.
   Возвращает id удалённых целиком заказов. */
async function wipeAreaData(list, area, WORK) {
  const full = [];
  const hasAsm = w => !!(w && w.asm && Object.values(w.asm).some(v => v !== '' && v != null && v !== false));
  for (const o of list) {
    const w = WORK.get(o.id);
    const otherWork = area === 'mill' ? hasAsm(w) : !!(w && w.mill && w.mill.length);
    let areas = Array.isArray(o.areas) ? o.areas.filter(a => a !== area) : null;
    if (areas && !areas.length) {
      if ((o.parts || []).length) areas = ['turn'];
      else if (otherWork) areas = [area === 'mill' ? 'asm' : 'mill'];
      else { full.push(o); continue; }
    }
    if (w) {
      const patch = area === 'mill' ? { mill: [] } : { asm: {} };
      const { error } = await sb.from('order_work').upsert({ order_id: o.id, ...patch }, { onConflict: 'order_id' });
      if (error) throw error;
      Object.assign(w, patch);
    }
    if (areas && JSON.stringify(areas) !== JSON.stringify(o.areas)) {
      o.areas = areas;
      const { error } = await sb.from('orders').upsert({ id: o.id, data: cleanOrder(o) });
      if (error) throw error;
    }
  }
  if (full.length) await deleteOrdersFully(full);
  full.forEach(o => WORK.delete(o.id));
  return full.map(o => o.id);
}
/* Переход к заказу по ссылке страница.html#order=<номер> (со страницы «Общая») */
function orderIdFromHash() {
  const m = /^#order=([^&]+)$/.exec(location.hash);
  if (!m) return null;
  history.replaceState(null, '', location.pathname + location.search);
  return decodeURIComponent(m[1]);
}
function flashOrderRow(tr) {
  if (!tr) return;
  tr.scrollIntoView({ block: 'center' });
  tr.classList.add('flash');
  setTimeout(() => tr.classList.remove('flash'), 2700);
}
