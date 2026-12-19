/* =====================================================================
   Спасательная копия заказов на этом компьютере.
   Браузер помнит заказы с прошлого захода. Если с сервера вдруг пришло
   намного меньше заказов, чем было (база очищена, сбой), прежняя копия
   НЕ затирается, а сохраняется отдельно — и её можно скачать файлом
   и вернуть на Токарке кнопкой «Восстановить из файла».
   Подключать первым скриптом на страницах с заказами.
   ===================================================================== */
(function () {
  const CACHE = /^pchela_cache_1_/, RESCUE = 'pchela_rescue_';
  let orig;
  try { orig = Storage.prototype.setItem; } catch (e) { return; }
  const count = c => (c && c.rows ? Object.keys(c.rows).length : 0);
  Storage.prototype.setItem = function (k, v) {
    if (this === window.localStorage && CACHE.test(k)) {
      try {
        const old = JSON.parse(this.getItem(k) || 'null');
        const n0 = count(old), n1 = count(JSON.parse(v));
        const rk = RESCUE + k.replace(CACHE, '');
        if (n0 >= 10 && n1 < n0 / 2 && !this.getItem(rk)) {
          orig.call(this, rk, JSON.stringify({
            saved: new Date().toISOString(), count: n0,
            orders: Object.values(old.rows).map(r => r.d), rates: old.rates || {},
          }));
        }
      } catch (e) { /* не хватило памяти — копию не сделать, но и мешать не будем */ }
    }
    return orig.call(this, k, v);
  };

  function keys() {
    try { return Object.keys(localStorage).filter(k => k.startsWith(RESCUE)); } catch (e) { return []; }
  }
  window.downloadRescue = function () {
    keys().forEach(k => {
      const r = JSON.parse(localStorage.getItem(k));
      const blob = new Blob([JSON.stringify({ orders: r.orders, rates: r.rates, saved: r.saved, rescued: true }, null, 2)], { type: 'application/json' });
      const a = document.createElement('a');
      a.href = URL.createObjectURL(blob);
      a.download = `Пчела_копия_с_компьютера_${r.saved.slice(0, 10)}_${r.count}_заказов.json`;
      document.body.appendChild(a); a.click(); a.remove();
      setTimeout(() => URL.revokeObjectURL(a.href), 2000);
    });
  };
  window.dropRescue = function () {
    if (!confirm('Удалить спасательную копию заказов с этого компьютера? Сначала лучше скачать её файлом.')) return;
    keys().forEach(k => localStorage.removeItem(k));
    const b = document.getElementById('rescueBar'); if (b) b.remove();
  };
  function showBar() {
    const ks = keys(); if (!ks.length || window.__rescueHidden || document.getElementById('rescueBar')) return;
    let r; try { r = JSON.parse(localStorage.getItem(ks[0])); } catch (e) { return; }
    const when = new Date(r.saved).toLocaleString('ru-RU', { day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit' });
    const bar = document.createElement('div');
    bar.id = 'rescueBar';
    bar.style.cssText = 'position:fixed;left:12px;right:12px;bottom:12px;z-index:50;background:#fff7ed;color:#7c2d12;border:2px solid #fb923c;border-radius:12px;padding:12px 16px;font:14px/1.4 system-ui,sans-serif;box-shadow:0 6px 24px rgba(0,0,0,.18);display:flex;gap:10px;align-items:center;flex-wrap:wrap';
    bar.innerHTML = `<b>⚠ На этом компьютере сохранена копия ${r.count} заказов</b>
      <span>(${when} с сервера пришло намного меньше заказов, и прежний список не стёрт).</span>
      <span style="flex:1"></span>
      <button onclick="downloadRescue()" style="background:#ea580c;color:#fff;border:0;border-radius:8px;padding:7px 12px;font-weight:600;cursor:pointer">Скачать копию</button>
      <button onclick="window.__rescueHidden=true; this.parentNode.remove()" style="background:#fff;border:1px solid #fdba74;border-radius:8px;padding:7px 12px;cursor:pointer">Скрыть</button>
      <button onclick="dropRescue()" style="background:#fff;border:1px solid #fdba74;border-radius:8px;padding:7px 12px;cursor:pointer;color:#9a3412">Удалить копию</button>`;
    document.body.appendChild(bar);
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', showBar); else showBar();
  setInterval(showBar, 3000); // копия могла появиться уже после загрузки страницы
})();
