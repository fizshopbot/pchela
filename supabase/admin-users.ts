// «Пчела» — функция admin-users: создать / изменить / новый пароль / удалить пользователя.
// Вызывать может только администратор, вошедший с кодом из письма.
// Вставляется в Supabase → Edge Functions → Deploy a new function → Via Editor, имя: admin-users
import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

const ROLES = ['admin', 'worker', 'miller', 'customer'];
const EMAIL_RE = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;

function genPassword(): string {
  const abc = 'abcdefghjkmnpqrstuvwxyzABCDEFGHJKMNPQRSTUVWXYZ23456789';
  while (true) {
    const bytes = crypto.getRandomValues(new Uint8Array(10));
    const pw = Array.from(bytes, (b) => abc[b % abc.length]).join('');
    if (/\d/.test(pw) && /[a-zA-Z]/.test(pw)) return pw;
  }
}
function passwordProblem(pw: string): string | null {
  if (pw.length < 8) return 'Пароль должен быть не короче 8 символов';
  if (!/\d/.test(pw) || !/[^\d]/.test(pw)) return 'В пароле должны быть и буквы, и цифры';
  return null;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  try {
    const url = Deno.env.get('SUPABASE_URL')!;
    const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
    const token = (req.headers.get('Authorization') ?? '').replace(/^Bearer\s+/i, '');
    const db = createClient(url, serviceKey, { auth: { persistSession: false } });

    // Кто вызывает? Токен должен быть настоящим, пользователь — активным админом,
    // а эта сессия — подтверждённой кодом из письма.
    const { data: meData, error: meErr } = await db.auth.getUser(token);
    if (meErr || !meData?.user) return json({ error: 'Нужно войти заново' }, 401);
    const me = meData.user;
    let sessionId = '';
    try {
      const part = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
      sessionId = JSON.parse(atob(part + '='.repeat((4 - part.length % 4) % 4))).session_id ?? '';
    } catch (_) { /* пусто — ниже будет отказ */ }
    const { data: meProfile } = await db.from('profiles').select('role, active').eq('id', me.id).maybeSingle();
    const { data: verified } = await db.from('verified_sessions').select('session_id')
      .eq('session_id', sessionId || '00000000-0000-0000-0000-000000000000').eq('user_id', me.id)
      .gt('expires', new Date().toISOString()).maybeSingle();
    if (!meProfile || meProfile.role !== 'admin' || !meProfile.active || !verified) {
      return json({ error: 'Только администратор может управлять пользователями' }, 403);
    }

    const audit = (action: string, detail: string) =>
      db.from('audit').insert({ user_id: me.id, email: me.email, action, detail });

    const b = await req.json();
    const email = String(b.email ?? '').trim().toLowerCase();
    const name = String(b.name ?? '').trim();
    const userRole = String(b.role ?? '');
    const customer = userRole === 'customer' ? String(b.customer ?? '').trim() : '';
    const active = b.active !== false;

    const validate = (): string | null => {
      if (!EMAIL_RE.test(email)) return 'Укажите почту — на неё будет приходить код входа';
      if (!ROLES.includes(userRole)) return 'Выберите роль';
      if (userRole === 'customer' && !customer) return 'Для заказчика укажите, чьи заказы он видит';
      return null;
    };

    if (b.action === 'create') {
      const problem = validate();
      if (problem) return json({ error: problem }, 400);
      const password = String(b.password || '') || genPassword();
      const pwProblem = passwordProblem(password);
      if (pwProblem) return json({ error: pwProblem }, 400);
      const { data, error } = await db.auth.admin.createUser({ email, password, email_confirm: true });
      if (error) {
        const msg = /already|registered|exists/i.test(error.message) ? 'Пользователь с такой почтой уже есть' : error.message;
        return json({ error: msg }, 400);
      }
      const { error: pErr } = await db.from('profiles').insert({
        id: data.user.id, email, name, role: userRole, customer, active, must_change: true,
      });
      if (pErr) {
        await db.auth.admin.deleteUser(data.user.id);
        return json({ error: pErr.message }, 400);
      }
      await audit('user_created', `${email} (${userRole})`);
      return json({ ok: true, password });
    }

    const id = String(b.id ?? '');
    const { data: old } = await db.from('profiles').select('*').eq('id', id).maybeSingle();
    if (!old) return json({ error: 'Пользователь не найден' }, 404);

    if (b.action === 'update') {
      const problem = validate();
      if (problem) return json({ error: problem }, 400);
      if (id === me.id && (userRole !== 'admin' || !active)) {
        return json({ error: 'Нельзя снять права администратора или отключить самого себя' }, 400);
      }
      if (email !== old.email) {
        const { error } = await db.auth.admin.updateUserById(id, { email, email_confirm: true });
        if (error) return json({ error: /already|registered|exists/i.test(error.message) ? 'Такая почта уже занята' : error.message }, 400);
      }
      const { error } = await db.from('profiles').update({ email, name, role: userRole, customer, active }).eq('id', id);
      if (error) return json({ error: error.message }, 400);
      await audit('user_updated', email);
      return json({ ok: true });
    }

    if (b.action === 'reset') {
      const password = genPassword();
      const { error } = await db.auth.admin.updateUserById(id, { password });
      if (error) return json({ error: error.message }, 400);
      await db.from('profiles').update({ must_change: true }).eq('id', id);
      await db.from('verified_sessions').delete().eq('user_id', id);
      await audit('password_reset', old.email);
      return json({ ok: true, password });
    }

    if (b.action === 'delete') {
      if (id === me.id) return json({ error: 'Нельзя удалить самого себя' }, 400);
      if (old.role === 'admin') {
        const { count } = await db.from('profiles').select('id', { count: 'exact', head: true })
          .eq('role', 'admin').eq('active', true).neq('id', id);
        if (!count) return json({ error: 'Должен остаться хотя бы один администратор' }, 400);
      }
      const { error } = await db.auth.admin.deleteUser(id);
      if (error) return json({ error: error.message }, 400);
      await audit('user_deleted', old.email);
      return json({ ok: true });
    }

    return json({ error: 'Неизвестное действие' }, 400);
  } catch (e) {
    return json({ error: String((e as Error)?.message ?? e) }, 500);
  }
});
