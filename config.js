// =====================================================================
//  Настройки подключения к Supabase.
//  Возьмите их в Supabase → Project Settings → API Keys (и Data API для адреса).
//  Этот ключ — публичный (publishable / anon), его можно хранить на сайте:
//  данные защищают правила доступа в базе, а не секретность ключа.
//  НИКОГДА не вписывайте сюда secret / service_role ключ!
// =====================================================================
const SUPABASE_URL = 'https://qzvzegitydohabhhywmm.supabase.co';
const SUPABASE_KEY = 'sb_publishable_CIYz0H9_40ioIrOsn3h_jw_U5riyPr6';

const sb = window.supabase.createClient(SUPABASE_URL, SUPABASE_KEY);
const SUPABASE_READY = !SUPABASE_URL.includes('ВАШ-ПРОЕКТ') && !SUPABASE_KEY.includes('ВСТАВЬТЕ');
