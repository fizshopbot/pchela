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

/* ---------- Шапка: меню страниц ---------- */
function renderNav() {
  const page = location.pathname.split('/').pop() || 'app.html';
  const r = ME.role, staff = STAFF, mill = staff || r === 'miller';
  const links = [
    ['overview.html', '🗂 Общая', true],
    ['app.html', '🔧 Токарка', staff],
    ['milling.html', '🛠 Фрезерка', mill],
    ['assembly.html', '🔩 Сборка', mill],
    ['calendar.html', '📅 Сроки', staff],
    ['analytics.html', '📊 Аналитика', staff],
    ['documents.html', '📁 Документы', staff],
    ['users.html', 'Пользователи', r === 'admin'],
  ].filter(l => l[2]);
  $('nav').innerHTML = `<span class="who"><b>${esc(ME.name || ME.email)}</b> <span>${esc(ROLE_NAMES[r] || '')}</span></span>`
    + links.map(([h, t]) => `<a href="${h}"${h === page ? ' class="cur"' : ''}>${t}</a>`).join('')
    + `<button id="themeBtn" onclick="toggleTheme()" title="Светлая / тёмная тема">${document.documentElement.dataset.theme === 'dark' ? '☀️' : '🌙'}</button>`
    + '<button onclick="showPw(false)">Пароль</button><button onclick="logout()">Выйти</button>';
}
function toggleTheme() {
  const t = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
  document.documentElement.dataset.theme = t;
  try { localStorage.setItem('pchela_theme', t); } catch (e) {}
  const b = $('themeBtn'); if (b) b.textContent = t === 'dark' ? '☀️' : '🌙';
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
