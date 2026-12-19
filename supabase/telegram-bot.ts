// «Пчела» — функция telegram-bot: Telegram-бот уведомлений.
// Supabase → Edge Functions → Deploy a new function → Via Editor, имя: telegram-bot
// ВАЖНО: в настройках функции выключить «Verify JWT» (Telegram не умеет его присылать —
// функция сама проверяет, кто её вызывает).
// Секрет функции: TELEGRAM_BOT_TOKEN — токен от @BotFather.
//
// Кто вызывает функцию:
//  1) Telegram — сообщения пользователей боту (заголовок x-telegram-bot-api-secret-token);
//  2) база данных — смена статуса заказа и утренняя сводка + проверка места (заголовок x-pchela-secret);
//  3) сайт — «Настроить бота» (админ) и «Проверка» (сотрудник), с токеном входа.
import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
const esc = (s: unknown) => String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const FINISHED = ['Отгружено', 'Оплачено'];

async function sha256hex(s: string): Promise<string> {
  const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s));
  return Array.from(new Uint8Array(buf), (b) => b.toString(16).padStart(2, '0')).join('');
}
function fmtDate(iso?: string | null): string {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso || '');
  return m ? `${m[3]}.${m[2]}` : '—';
}
/* Сегодняшняя дата по Москве: 'ГГГГ-ММ-ДД' (+ сдвиг в днях) */
function mskDate(addDays = 0): string {
  return new Date(Date.now() + 3 * 3600_000 + addDays * 86400_000).toISOString().slice(0, 10);
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'POST only' }, 405);

  const URL_ = Deno.env.get('SUPABASE_URL')!;
  const db = createClient(URL_, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
  const TOKEN = Deno.env.get('TELEGRAM_BOT_TOKEN') ?? '';

  const tg = async (method: string, payload: Record<string, unknown>) => {
    const r = await fetch(`https://api.telegram.org/bot${TOKEN}/${method}`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(payload),
    });
    return await r.json().catch(() => ({ ok: false, description: 'bad response' }));
  };
  const cfg = async (key: string): Promise<string | null> => {
    const { data } = await db.from('bot_config').select('value').eq('key', key).maybeSingle();
    return data?.value ?? null;
  };
  const setCfg = (key: string, value: string) => db.from('bot_config').upsert({ key, value });
  const siteButton = async () => {
    const site = await cfg('site_url');
    return site ? { inline_keyboard: [[{ text: 'Открыть «Пчелу»', url: site }]] } : undefined;
  };
  /* Отправить сообщение; если человек заблокировал бота — отвязываем */
  const send = async (chatId: number, text: string, markup?: unknown) => {
    const r = await tg('sendMessage', {
      chat_id: chatId, text, parse_mode: 'HTML', disable_web_page_preview: true,
      ...(markup ? { reply_markup: markup } : {}),
    });
    if (!r.ok && r.error_code === 403) {
      await db.from('profiles').update({ telegram_chat_id: null, telegram_name: null }).eq('telegram_chat_id', chatId);
    }
    return r;
  };
  /* Кому слать: активные админы и рабочие с подключённым Telegram */
  const recipients = async (exceptUser?: string | null, roles = ['admin', 'worker']) => {
    const { data } = await db.from('profiles').select('id, telegram_chat_id')
      .in('role', roles).eq('active', true).eq('tg_notify', true).not('telegram_chat_id', 'is', null);
    return (data ?? []).filter((p) => p.id !== exceptUser).map((p) => p.telegram_chat_id as number);
  };
  /* Сводка по срокам: просрочено / сегодня / завтра */
  const digestText = async (): Promise<string | null> => {
    const all: Array<Record<string, any>> = [];
    for (let from = 0; ; from += 1000) {
      const { data, error } = await db.from('orders').select('data').range(from, from + 999);
      if (error) throw error;
      all.push(...(data ?? []).map((r) => r.data));
      if (!data || data.length < 1000) break;
    }
    const today = mskDate(0), tomorrow = mskDate(1);
    const open = all.filter((o) => o.due && !FINISHED.includes(o.status));
    const late = open.filter((o) => o.due < today).sort((a, b) => a.due.localeCompare(b.due));
    const now = open.filter((o) => o.due === today);
    const next = open.filter((o) => o.due === tomorrow);
    if (!late.length && !now.length && !next.length) return null;
    const line = (o: Record<string, any>, withDate = false) =>
      `• ${esc(o.part)} — ${esc(o.customer || '—')}${withDate ? ` (срок ${fmtDate(o.due)})` : ''} · <i>${esc(o.status || '')}</i>`;
    const block = (title: string, list: Array<Record<string, any>>, withDate = false) => {
      if (!list.length) return '';
      const shown = list.slice(0, 15).map((o) => line(o, withDate)).join('\n');
      return `\n\n${title} (${list.length}):\n${shown}${list.length > 15 ? `\n…и ещё ${list.length - 15}` : ''}`;
    };
    return `☀️ <b>Сроки на ${fmtDate(today)}</b>`
      + block('🔴 <b>Просрочено</b>', late, true)
      + block('🟠 <b>Сдать сегодня</b>', now)
      + block('🟡 <b>Сдать завтра</b>', next);
  };

  /* Место на бесплатном тарифе: файлы (1 ГБ) и база (500 МБ) */
  const usage = async () => {
    const { data, error } = await db.rpc('usage_stats');
    if (error) throw error;
    const u = data as Record<string, number>;
    const pf = u.files / u.files_limit, pd = u.db / u.db_limit;
    return { u, pf, pd, worst: Math.max(pf, pd) };
  };
  const mb = (b: number) => b >= 1024 ** 3 ? String(+(b / 1024 ** 3).toFixed(2)).replace('.', ',') + ' ГБ'
    : Math.round(b / 1024 ** 2).toLocaleString('ru-RU') + ' МБ';
  const pctBar = (p: number) => {
    const n = Math.min(10, Math.round(p * 10));
    return '▓'.repeat(n) + '░'.repeat(10 - n) + ` ${Math.round(p * 100)}%`;
  };
  const usageText = (x: Awaited<ReturnType<typeof usage>>) =>
    `📁 Файлы (чертежи + документы): <b>${mb(x.u.files)}</b> из ${mb(x.u.files_limit)}\n${pctBar(x.pf)}\n`
    + `   чертежи — ${mb(x.u.drawings)}, документы — ${mb(x.u.documents)}\n\n`
    + `🗄 База (заказы, история): <b>${mb(x.u.db)}</b> из ${mb(x.u.db_limit)}\n${pctBar(x.pd)}`;
  /* Предупредить админа, когда занято 80%, 90%, 95% (каждый порог — один раз; от 95% — каждый день) */
  const checkUsage = async () => {
    const x = await usage();
    const level = x.worst >= 0.95 ? 95 : x.worst >= 0.9 ? 90 : x.worst >= 0.8 ? 80 : 0;
    const last = Number(await cfg('usage_warned') ?? 0) || 0;
    if (level !== last) await setCfg('usage_warned', String(level));
    if (!level || (level <= last && level < 95)) return 0;
    const text = `⚠️ <b>Заканчивается место на сервере «Пчелы»</b> — занято ${Math.round(x.worst * 100)}%\n\n`
      + usageText(x) + '\n\n'
      + 'Когда место закончится, новые чертежи и документы перестанут загружаться.\n'
      + 'Что можно сделать: удалить ненужные файлы на странице «📁 Документы» или PDF-чертежи старых заказов, '
      + 'либо перейти на платный тариф Supabase.';
    const chats = await recipients(null, ['admin']);
    await Promise.all(chats.map((c) => send(c, text)));
    return chats.length;
  };

  try {
    // ---------- 1) Сообщения от Telegram ----------
    const tgSecret = req.headers.get('x-telegram-bot-api-secret-token');
    if (tgSecret !== null) {
      if (tgSecret !== (await cfg('notify_secret'))) return json({ error: 'forbidden' }, 403);
      const upd = await req.json();
      const msg = upd.message;
      if (!msg?.chat?.id || typeof msg.text !== 'string') return json({ ok: true });
      const chatId = msg.chat.id as number;
      const text = msg.text.trim();
      const { data: linked } = await db.from('profiles').select('id, name, email, role, active')
        .eq('telegram_chat_id', chatId).maybeSingle();

      if (text.startsWith('/start')) {
        const code = text.split(/\s+/)[1] ?? '';
        if (!code) {
          await send(chatId, linked
            ? `Вы уже подключены как <b>${esc(linked.name || linked.email)}</b> 👍\nКоманды: /sroki — сроки, /mesto — свободное место, /stop — отключить уведомления.`
            : 'Это бот уведомлений сайта «Пчела».\nЧтобы подключиться, откройте сайт → кнопка <b>🔔 Telegram</b> → «Открыть бота».');
          return json({ ok: true });
        }
        const hash = await sha256hex(code);
        const { data: row } = await db.from('tg_link_codes').select('user_id, expires').eq('code_hash', hash).maybeSingle();
        if (!row || new Date(row.expires) < new Date()) {
          await send(chatId, 'Ссылка устарела. Нажмите на сайте <b>🔔 Telegram</b> ещё раз и откройте новую ссылку.');
          return json({ ok: true });
        }
        await db.from('tg_link_codes').delete().eq('code_hash', hash);
        // один Telegram — один аккаунт
        await db.from('profiles').update({ telegram_chat_id: null, telegram_name: null }).eq('telegram_chat_id', chatId);
        const tgName = msg.from?.username ? '@' + msg.from.username : (msg.from?.first_name ?? '');
        const { data: prof } = await db.from('profiles')
          .update({ telegram_chat_id: chatId, telegram_name: tgName, tg_notify: true })
          .eq('id', row.user_id).select('name, email').maybeSingle();
        await send(chatId,
          `✅ Готово, <b>${esc(prof?.name || prof?.email || '')}</b>!\n\n`
          + 'Буду присылать:\n• смену статуса заказов (📦 — когда заказ готов к отгрузке);\n'
          + '• каждое утро в 8:00 — что просрочено и что сдавать сегодня/завтра.\n\n'
          + 'Команды: /sroki — сроки прямо сейчас, /mesto — свободное место, /stop — отключить уведомления.',
          await siteButton());
        return json({ ok: true });
      }
      if (text.startsWith('/stop')) {
        if (linked) await db.from('profiles').update({ telegram_chat_id: null, telegram_name: null }).eq('id', linked.id);
        await send(chatId, 'Уведомления отключены. Подключить снова — на сайте, кнопка 🔔 Telegram.');
        return json({ ok: true });
      }
      if (text.startsWith('/sroki')) {
        if (!linked || !linked.active || !['admin', 'worker'].includes(linked.role)) {
          await send(chatId, 'Сначала подключитесь: на сайте «Пчела» кнопка <b>🔔 Telegram</b>.');
          return json({ ok: true });
        }
        await send(chatId, (await digestText()) ?? '👌 Просроченных заказов нет, на сегодня и завтра сроков нет.', await siteButton());
        return json({ ok: true });
      }
      if (text.startsWith('/mesto')) {
        if (!linked || !linked.active || !['admin', 'worker'].includes(linked.role)) {
          await send(chatId, 'Сначала подключитесь: на сайте «Пчела» кнопка <b>🔔 Telegram</b>.');
          return json({ ok: true });
        }
        const x = await usage();
        await send(chatId, `💾 <b>Место на сервере</b>\n\n${usageText(x)}`
          + (x.worst >= 0.8 ? '\n\n⚠️ Место заканчивается — удалите ненужные файлы.' : '\n\n👌 Места достаточно.'));
        return json({ ok: true });
      }
      await send(chatId, 'Я понимаю команды: /sroki — сроки, /mesto — свободное место, /stop — отключить уведомления.');
      return json({ ok: true });
    }

    // ---------- 2) События из базы ----------
    const dbSecret = req.headers.get('x-pchela-secret');
    if (dbSecret !== null) {
      if (dbSecret !== (await cfg('notify_secret'))) return json({ error: 'forbidden' }, 403);
      if (!TOKEN) return json({ error: 'TELEGRAM_BOT_TOKEN не задан' }, 500);
      const ev = await req.json();

      if (ev.action === 'status') {
        let who = 'кто-то';
        if (ev.by) {
          const { data } = await db.from('profiles').select('name, email').eq('id', ev.by).maybeSingle();
          if (data) who = data.name || data.email;
        }
        const ready = ev.new === 'Готов к отгрузке';
        const icon = ready ? '📦' : ev.new === 'Остановлен' ? '⛔️' : ev.new === 'Отгружено' ? '🚚' : ev.new === 'Оплачено' ? '💰' : '🔄';
        const text = `${icon} <b>${ready ? 'Готов к отгрузке!' : 'Статус изменён'}</b>\n\n`
          + `<b>${esc(ev.part)}</b>\nЗаказчик: ${esc(ev.customer || '—')}\n`
          + `${esc(ev.old || '—')} → <b>${esc(ev.new || '—')}</b>\n`
          + (ev.due ? `Срок: ${fmtDate(ev.due)}\n` : '')
          + `Изменил(а): ${esc(who)}`;
        const markup = await siteButton();
        const chats = await recipients(ev.by);
        await Promise.all(chats.map((c) => send(c, text, markup)));
        return json({ ok: true, sent: chats.length });
      }
      if (ev.action === 'digest') {
        // проверка места — каждое утро вместе со сводкой; её сбой не должен мешать сводке
        let warned = 0;
        try { warned = await checkUsage(); } catch (_) { /* функция usage_stats ещё не создана */ }
        const text = await digestText();
        if (!text) return json({ ok: true, sent: 0, warned });
        const markup = await siteButton();
        const chats = await recipients(null);
        await Promise.all(chats.map((c) => send(c, text, markup)));
        return json({ ok: true, sent: chats.length, warned });
      }
      return json({ error: 'unknown action' }, 400);
    }

    // ---------- 3) Запросы с сайта ----------
    const token = (req.headers.get('Authorization') ?? '').replace(/^Bearer\s+/i, '');
    const { data: meData, error: meErr } = await db.auth.getUser(token);
    if (meErr || !meData?.user) return json({ error: 'Нужно войти заново' }, 401);
    let sessionId = '';
    try {
      const part = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
      sessionId = JSON.parse(atob(part + '='.repeat((4 - part.length % 4) % 4))).session_id ?? '';
    } catch (_) { /* ниже будет отказ */ }
    const { data: me } = await db.from('profiles').select('id, role, active, telegram_chat_id')
      .eq('id', meData.user.id).maybeSingle();
    const { data: verified } = await db.from('verified_sessions').select('session_id')
      .eq('session_id', sessionId || '00000000-0000-0000-0000-000000000000').eq('user_id', meData.user.id)
      .gt('expires', new Date().toISOString()).maybeSingle();
    if (!me || !me.active || !verified || !['admin', 'worker'].includes(me.role)) {
      return json({ error: 'Нет доступа' }, 403);
    }
    const b = await req.json();

    if (b.action === 'setup') {
      if (me.role !== 'admin') return json({ error: 'Настроить бота может только администратор' }, 403);
      if (!TOKEN) {
        return json({ error: 'Не задан секрет TELEGRAM_BOT_TOKEN: Supabase → Edge Functions → Secrets (см. инструкцию)' }, 400);
      }
      const bot = await tg('getMe', {});
      if (!bot.ok) return json({ error: 'Telegram не принял токен бота — проверьте TELEGRAM_BOT_TOKEN' }, 400);
      const fnUrl = `${URL_}/functions/v1/telegram-bot`;
      const hook = await tg('setWebhook', {
        url: fnUrl, secret_token: await cfg('notify_secret'), allowed_updates: ['message'], drop_pending_updates: true,
      });
      if (!hook.ok) return json({ error: 'Не удалось подключить бота: ' + (hook.description ?? '') }, 400);
      await tg('setMyCommands', { commands: [
        { command: 'sroki', description: 'Сроки: просрочено, сегодня, завтра' },
        { command: 'mesto', description: 'Сколько свободного места на сервере' },
        { command: 'stop', description: 'Отключить уведомления' },
      ] });
      await setCfg('bot_username', bot.result.username);
      await setCfg('function_url', fnUrl);
      if (typeof b.site_url === 'string' && /^https:\/\//.test(b.site_url)) await setCfg('site_url', b.site_url);
      return json({ ok: true, bot: bot.result.username });
    }
    if (b.action === 'test') {
      if (!me.telegram_chat_id) return json({ error: 'Сначала подключите Telegram' }, 400);
      const r = await send(me.telegram_chat_id, '✅ Проверка: уведомления «Пчелы» работают.');
      return r.ok ? json({ ok: true }) : json({ error: 'Telegram: ' + (r.description ?? 'ошибка') }, 400);
    }
    return json({ error: 'Неизвестное действие' }, 400);
  } catch (e) {
    return json({ error: String((e as Error)?.message ?? e) }, 500);
  }
});
