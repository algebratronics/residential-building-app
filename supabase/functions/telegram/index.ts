// The building app's Telegram bot: sends residents their updates and answers /start, /balance and /stop.
// Called by Telegram (webhook) and by the database (supabase/telegram.sql). Both prove themselves with the
// same secret header, so deploy it with verify_jwt off.
// Secret to set: TELEGRAM_BOT_TOKEN.

const API = Deno.env.get('TELEGRAM_API') ?? 'https://api.telegram.org';
const TOKEN = Deno.env.get('TELEGRAM_BOT_TOKEN') ?? '';
const URL_BASE = Deno.env.get('SUPABASE_URL')!;
const KEY: string = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}').default ?? Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;

type Lang = 'ar' | 'en';
type Unit = { building: string; currency: string; label: string; owed: number; lang?: Lang };
type Entry = { kind: string; amount: number; date: string; month: string | null; category: string | null; note: string | null };
type Job = { id: number; chat_id: number; lang: Lang; event: 'added' | 'removed'; entry: Entry; unit: Unit };

async function rpc(name: string, args: Record<string, unknown> = {}) {
  const headers: Record<string, string> = { apikey: KEY, 'Content-Type': 'application/json' };
  // Only the older service_role key is a JWT; the newer secret keys go in "apikey" alone.
  if (KEY.startsWith('eyJ')) headers.Authorization = 'Bearer ' + KEY;
  const res = await fetch(`${URL_BASE}/rest/v1/rpc/${name}`, { method: 'POST', headers, body: JSON.stringify(args) });
  const text = await res.text();
  if (!res.ok) throw new Error(`${name}: ${res.status} ${text}`);
  return text ? JSON.parse(text) : null;
}

async function telegram(method: string, body: Record<string, unknown> = {}) {
  const res = await fetch(`${API}/bot${TOKEN}/${method}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  });
  return await res.json();
}

// ---------------------------------------------------------------- texts

const TEXT = {
  ar: {
    apt: 'شقة', now: 'الرصيد الآن', owes: 'مستحق', ahead: 'مدفوع مقدماً', settled: 'لا شيء مستحق',
    date: 'التاريخ', note: 'ملاحظة', removed: 'حذف المدير هذه الحركة',
    due: 'الاشتراك الشهري', extra: 'رسوم إضافية', payment: 'تم تسجيل سداد اشتراك', bill: 'فاتورة دفعها المدير عنك',
    bill_payment: 'تم تسجيل سداد فاتورة',
    water: 'مياه', gas: 'غاز', electricity: 'كهرباء', other: 'أخرى',
    connected: 'تم ربط تيليجرام بشقتك. ستصلك هنا رسالة عند كل اشتراك أو سداد أو فاتورة.\n/balance الرصيد\n/stop إيقاف الرسائل',
    bad_code: 'هذا الرابط مستخدم أو انتهت مدته. افتح تطبيق العمارة واضغط «ربط تيليجرام» مرة أخرى.',
    hello: 'هذا البوت يرسل لك تحديثات شقتك. افتح تطبيق العمارة وسجّل الدخول ثم اضغط «ربط تيليجرام».',
    help: '/balance الرصيد\n/stop إيقاف الرسائل',
    stopped: 'تم إيقاف الرسائل. يمكنك الربط مرة أخرى من تطبيق العمارة.',
  },
  en: {
    apt: 'Apt', now: 'Balance now', owes: 'due', ahead: 'paid ahead', settled: 'nothing owed',
    date: 'Date', note: 'Note', removed: 'The manager deleted this entry',
    due: 'Monthly fee', extra: 'Extra fee', payment: 'Fee payment recorded', bill: 'Bill the manager paid for you',
    bill_payment: 'Bill repayment recorded',
    water: 'Water', gas: 'Gas', electricity: 'Electricity', other: 'Other',
    connected: 'Telegram is connected to your apartment. You will get a message here for every fee, payment and bill.\n/balance your balance\n/stop stop the messages',
    bad_code: 'This link was already used or is too old. Open the building app and press "Connect Telegram" again.',
    hello: 'This bot sends you the updates of your apartment. Open the building app, sign in and press "Connect Telegram".',
    help: '/balance your balance\n/stop stop the messages',
    stopped: 'The messages are stopped. You can connect again from the building app.',
  },
};
const ICON: Record<string, string> = { due: '🗓', extra: '🧾', payment: '✅', bill: '🧾', bill_payment: '✅' };

// Left-to-right marks keep "240 EGP" in order inside Arabic text.
const money = (n: number, cur: string) =>
  `\u2066${Number(n).toLocaleString('en-US', { maximumFractionDigits: 2 })} ${cur}\u2069`;
const day = (iso: string, lang: Lang, opts: Intl.DateTimeFormatOptions) =>
  new Date(iso.slice(0, 10) + 'T12:00:00Z').toLocaleDateString(lang === 'ar' ? 'ar-EG-u-nu-latn' : 'en-GB', { timeZone: 'UTC', ...opts });

const head = (u: Unit, lang: Lang) => `🏢 ${u.building} · ${TEXT[lang].apt} \u2066${u.label}\u2069`;
function balance(u: Unit, lang: Lang) {
  const x = TEXT[lang];
  const owed = Number(u.owed);
  const what = owed > 0.004 ? `${x.owes} ${money(owed, u.currency)}` : owed < -0.004 ? `${x.ahead} ${money(-owed, u.currency)}` : x.settled;
  return `${x.now}: ${what}`;
}

export function message({ lang, event, entry: e, unit }: Job) {
  const x = TEXT[lang] as Record<string, string>;
  const about = e.kind === 'due' ? day(e.month ?? e.date, lang, { month: 'long', year: 'numeric' }) : e.category ? x[e.category] ?? e.category : '';
  const line = `${x[e.kind]}${about ? ` (${about})` : ''}: ${money(e.amount, unit.currency)}`;
  return [
    head(unit, lang),
    event === 'removed' ? `🗑 ${x.removed}:\n${line}` : `${ICON[e.kind]} ${line}`,
    e.kind !== 'due' && `${x.date}: ${day(e.date, lang, { day: 'numeric', month: 'short', year: 'numeric' })}`,
    e.note && `${x.note}: ${e.note}`,
    balance(unit, lang),
  ].filter(Boolean).join('\n');
}

// ---------------------------------------------------------------- sending

async function sendWaiting() {
  for (let round = 0; round < 40; round++) {
    const jobs: Job[] = await rpc('telegram_bot_take');
    if (!jobs.length) return;
    for (const job of jobs) {
      let res;
      try {
        res = await telegram('sendMessage', { chat_id: job.chat_id, text: message(job) });
      } catch (err) {
        console.error('sendMessage', String(err).replaceAll(TOKEN, '***'));
        continue; // Stays in the list and is tried again later.
      }
      // Marked one by one, so a stop half-way never sends a message twice.
      if (res.ok) await rpc('telegram_bot_sent', { p_ids: [job.id] });
      else if (res.error_code === 403 || /chat not found/i.test(res.description ?? '')) {
        await rpc('telegram_bot_forget', { p_chat: job.chat_id });
      } else {
        console.error('sendMessage', res.error_code, res.description);
        if (res.error_code === 429) return; // Too fast for Telegram: the scheduled retry continues.
      }
    }
  }
}

// ---------------------------------------------------------------- what people type to the bot

async function onMessage(m: { chat: { id: number; type: string }; from?: { language_code?: string }; text?: string }) {
  // Balances are private, so the bot never talks in groups.
  if (m.chat?.type !== 'private' || typeof m.text !== 'string') return;
  const chat = m.chat.id;
  const say = (text: string) => telegram('sendMessage', { chat_id: chat, text });
  const [command, code] = m.text.trim().split(/\s+/);

  if (command === '/start' && code) {
    const unit: Unit | null = await rpc('telegram_bot_connect', { p_code: code, p_chat: chat });
    if (unit) {
      const lang = unit.lang ?? 'ar';
      await say([head(unit, lang), TEXT[lang].connected, balance(unit, lang)].join('\n\n'));
      return;
    }
  }
  const units: Unit[] = await rpc('telegram_bot_units', { p_chat: chat });
  const lang: Lang = units[0]?.lang ?? (m.from?.language_code?.startsWith('en') ? 'en' : 'ar');
  const x = TEXT[lang];
  if (command === '/start' && code) await say(x.bad_code);
  else if (!units.length) await say(x.hello);
  else if (command === '/stop') {
    await rpc('telegram_bot_forget', { p_chat: chat });
    await say(x.stopped);
  } else if (command === '/balance') await say(units.map((u) => `${head(u, lang)}\n${balance(u, lang)}`).join('\n\n'));
  else await say(x.help);
}

// Run once, and again whenever the bot's token changes.
async function setup(url: string, secret: string) {
  const me = await telegram('getMe');
  if (!me.ok) return { ok: false, step: 'getMe', error: me.description };
  const hook = await telegram('setWebhook', { url, secret_token: secret, allowed_updates: ['message'] });
  if (!hook.ok) return { ok: false, step: 'setWebhook', error: hook.description };
  await telegram('setMyCommands', {
    commands: [{ command: 'balance', description: 'الرصيد / Balance' }, { command: 'stop', description: 'إيقاف الرسائل / Stop' }],
  });
  await rpc('telegram_bot_ready', { p_username: me.result.username });
  return { ok: true, bot: me.result.username };
}

let config: { url: string; secret: string } | null = null;

Deno.serve(async (req) => {
  if (req.method !== 'POST') return new Response('Not found', { status: 404 });
  try {
    config ??= await rpc('telegram_bot_config');
    if (!config || req.headers.get('X-Telegram-Bot-Api-Secret-Token') !== config.secret) {
      return new Response('Forbidden', { status: 403 });
    }
    if (!TOKEN) return Response.json({ ok: false, error: 'TELEGRAM_BOT_TOKEN is not set' }, { status: 503 });
    const body = await req.json();
    if (body.action === 'setup') return Response.json(await setup(config.url, config.secret));
    if (body.action === 'send') await sendWaiting();
    else if (body.message) await onMessage(body.message);
    return Response.json({ ok: true });
  } catch (err) {
    console.error(String(err).replaceAll(TOKEN || '\0', '***'));
    return Response.json({ ok: false }, { status: 500 });
  }
});
