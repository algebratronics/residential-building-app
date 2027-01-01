// Resident screen: one page with their own apartment, balance and statement.
// Nothing about the building's money or other apartments.
import { html, useState, useEffect } from './lib.js';
import { db } from './data.js';
import { t, lang, LangButton } from './i18n.js';
import { money, owedText, useLoad, EntryRow, Tile, Loading, changed, toast, ask, errText } from './ui.js';

// Messages about this apartment on the resident's own Telegram. Hidden until the bot is set up.
function Telegram() {
  const st = useLoad(() => db.telegramStatus(), []);
  const [busy, setBusy] = useState(false);
  // Coming back from Telegram: show whether it is connected now.
  useEffect(() => {
    const back = () => document.visibilityState === 'visible' && st.reload();
    document.addEventListener('visibilitychange', back);
    return () => document.removeEventListener('visibilitychange', back);
  }, []);
  if (!st.data?.ready) return null;

  async function run(fn) {
    setBusy(true);
    try {
      await fn();
    } catch (err) {
      toast(errText(err), true);
    }
    setBusy(false);
  }
  const connect = () =>
    run(async () => {
      const url = await db.telegramLink(lang);
      if (!url) return changed();
      const tab = window.open(url, '_blank');
      if (tab) tab.opener = null;
      else location.href = url;
    });
  async function stop() {
    if (!(await ask(t('tg_confirm_stop'), { ok: t('tg_stop'), danger: true }))) return;
    await run(async () => {
      await db.telegramUnlink();
      changed();
    });
  }

  const on = st.data.chats > 0;
  return html`
    <div class="card pad form section">
      <h2>${t('tg_title')}</h2>
      <p class="muted small">${on ? t('tg_on') : t('tg_hint')}</p>
      <div class="actions">
        <button class="btn ${on ? '' : 'primary'}" disabled=${busy} onClick=${connect}>${on ? t('tg_connect_more') : t('tg_connect')}</button>
        ${on && html`<button class="btn danger" disabled=${busy} onClick=${stop}>${t('tg_stop')}</button>`}
      </div>
    </div>
  `;
}

function Mine({ d }) {
  const cur = d.building.currency;
  const u = d.unit;
  const total = u.dues + u.bills;
  return html`
    <div class="page-head">
      <div>
        <h1>${t('apt', { n: u.label })}${u.resident_name ? ' · ' + u.resident_name : ''}</h1>
        <p class="muted small">
          ${[d.building.name, u.floor != null ? t('floor_n', { n: u.floor }) : '', t('fee_per_month', { n: money(u.monthly_fee, cur) })]
            .filter(Boolean)
            .join(' · ')}
        </p>
      </div>
    </div>

    <div class="card pad balance ${total > 0.004 ? 'owes' : total < -0.004 ? 'ahead' : ''}">
      <div class="label">${t('your_balance')}</div>
      <div class="big"><bdi>${owedText(total, cur)}</bdi></div>
    </div>
    <div class="tiles two" style="margin-top:12px">
      <${Tile} label=${t('fees')} value=${owedText(u.dues, cur)} alert=${u.dues > 0.004} good=${u.dues < -0.004} />
      <${Tile} label=${t('bills_paid_for_you')} value=${owedText(u.bills, cur)} alert=${u.bills > 0.004} />
    </div>

    <${Telegram} />

    <div class="section">
      <h2>${t('statement')}</h2>
      <div class="card list">
        ${d.statement.length === 0 && !u.opening_balance && html`<p class="empty">${t('nothing_yet')}</p>`}
        ${d.statement.map((e) => html`<${EntryRow} e=${e} cur=${cur} mode="unit" />`)}
        ${u.opening_balance !== 0 &&
        html`<div class="row">
          <div class="main"><div class="title">${t('opening_balance')}</div><div class="sub">${t('opening_balance_sub')}</div></div>
          <div class="delta"><bdi>${money(u.opening_balance, cur)}</bdi></div>
        </div>`}
      </div>
    </div>
  `;
}

export function ResidentApp() {
  const data = useLoad(() => db.residentOverview(), []);
  const d = data.data;
  return html`
    <header class="topbar">
      <a class="brand" href="#/">
        <span class="brand-mark"></span>
        <span class="brand-name">${d ? d.building.name : ''}</span>
      </a>
      <div class="user" style="margin-inline-start:auto">
        <${LangButton} />
        <button class="btn small" onClick=${() => db.signOut()}>${t('sign_out')}</button>
      </div>
    </header>
    <main>${d ? html`<${Mine} d=${d} />` : html`<${Loading} state=${data} />`}</main>
  `;
}
