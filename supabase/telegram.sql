-- Residential Building App: updates on Telegram (optional add-on).
-- Run after schema.sql. It is safe to run again. Setup steps are in README.md, "Updates on Telegram".
--
-- How it works:
--   1. A signed-in resident presses "Connect Telegram". telegram_link() makes a one-time code and the app
--      opens the bot with it. The bot passes the code back and the chat is tied to that apartment only.
--   2. A new or deleted entry of an apartment puts one message per connected chat in private.telegram_outbox
--      and wakes the "telegram" Edge Function, which sends it.
--   3. Two scheduled jobs retry what could not be sent, and charge the monthly fee on time.
-- The bot's token is a secret of the Edge Function. It is never stored in the database or in this project.

create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron;

-- ---------------------------------------------------------------- tables
-- In "private", which the API does not expose: only the functions below reach them.

create table if not exists private.telegram_config (
  id boolean primary key default true check (id),
  function_url text not null,
  -- Shared by this database, Telegram and the Edge Function, so nobody else can call the function.
  hook_secret text not null default encode(extensions.gen_random_bytes(32), 'hex'),
  -- Filled in by the "setup" call. While it is empty the app does not offer Telegram.
  bot_username text,
  -- Test mode: only these apartments are offered Telegram and can connect. Null: every apartment.
  only_units uuid[]
);
alter table private.telegram_config add column if not exists only_units uuid[];

create table if not exists private.telegram_links (
  code_hash text primary key,
  unit_id uuid not null references public.units (id) on delete cascade,
  lang text not null default 'ar' check (lang in ('ar', 'en')),
  expires_at timestamptz not null
);
create index if not exists telegram_links_unit_idx on private.telegram_links (unit_id);

create table if not exists private.telegram_chats (
  unit_id uuid not null references public.units (id) on delete cascade,
  chat_id bigint not null,
  lang text not null default 'ar' check (lang in ('ar', 'en')),
  created_at timestamptz not null default now(),
  primary key (unit_id, chat_id)
);
create index if not exists telegram_chats_chat_idx on private.telegram_chats (chat_id);

-- Messages waiting to be sent. Disconnecting a chat also drops what was still waiting for it.
create table if not exists private.telegram_outbox (
  id bigint generated always as identity primary key,
  unit_id uuid not null,
  chat_id bigint not null,
  event text not null check (event in ('added', 'removed')),
  entry jsonb not null,
  created_at timestamptz not null default now(),
  attempts int not null default 0,
  next_try timestamptz not null default now(),
  sent_at timestamptz,
  foreign key (unit_id, chat_id) references private.telegram_chats (unit_id, chat_id) on delete cascade
);
create index if not exists telegram_outbox_chat_idx on private.telegram_outbox (unit_id, chat_id);
create index if not exists telegram_outbox_waiting_idx on private.telegram_outbox (next_try) where sent_at is null;

alter table private.telegram_config enable row level security;
alter table private.telegram_links enable row level security;
alter table private.telegram_chats enable row level security;
alter table private.telegram_outbox enable row level security;

-- Is the bot set up, and open to this apartment?
create or replace function private.telegram_open(p_unit uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.telegram_config
    where bot_username is not null and (only_units is null or p_unit = any (only_units)));
$$;

-- ---------------------------------------------------------------- sending

-- Calls the Edge Function. The request leaves only after the transaction is saved.
create or replace function private.telegram_call(p_action text) returns void
language plpgsql volatile security definer set search_path = '' as $$
begin
  perform net.http_post(
    url := c.function_url,
    body := jsonb_build_object('action', p_action),
    headers := jsonb_build_object('Content-Type', 'application/json', 'X-Telegram-Bot-Api-Secret-Token', c.hook_secret),
    timeout_milliseconds := 10000
  ) from private.telegram_config c;
end;
$$;

-- New entries. A restored backup also inserts entries, but with their old created_at, so it sends nothing.
-- Fees of earlier months, charged late, send nothing either: only this month's fee is news.
create or replace function private.telegram_on_insert() returns trigger
language plpgsql volatile security definer set search_path = '' as $$
begin
  insert into private.telegram_outbox (unit_id, chat_id, event, entry)
  select e.unit_id, c.chat_id, 'added',
    jsonb_build_object('kind', e.kind, 'amount', e.amount, 'date', e.entry_date, 'month', e.month,
      'category', e.category, 'note', e.note)
  from new_rows e
  join private.telegram_chats c on c.unit_id = e.unit_id
  join public.buildings b on b.id = e.building_id
  where e.created_at = now()
    and (e.kind <> 'due' or e.month = date_trunc('month', now() at time zone b.timezone)::date)
  order by e.entry_date;
  if found then
    perform private.telegram_call('send');
  end if;
  return null;
exception when others then
  -- A Telegram problem must never stop the manager from recording money.
  raise warning 'telegram_on_insert: %', sqlerrm;
  return null;
end;
$$;

-- A deleted entry changes a balance the resident was told. Only one at a time is the manager's Delete button;
-- many at once is a restore or a deleted building.
create or replace function private.telegram_on_delete() returns trigger
language plpgsql volatile security definer set search_path = '' as $$
begin
  if (select count(*) from old_rows) <> 1 then
    return null;
  end if;
  insert into private.telegram_outbox (unit_id, chat_id, event, entry)
  select e.unit_id, c.chat_id, 'removed',
    jsonb_build_object('kind', e.kind, 'amount', e.amount, 'date', e.entry_date, 'month', e.month,
      'category', e.category, 'note', e.note)
  from old_rows e
  join private.telegram_chats c on c.unit_id = e.unit_id
  join public.units u on u.id = e.unit_id
  where e.kind <> 'due';
  if found then
    perform private.telegram_call('send');
  end if;
  return null;
exception when others then
  raise warning 'telegram_on_delete: %', sqlerrm;
  return null;
end;
$$;

drop trigger if exists entries_telegram_insert on public.entries;
create trigger entries_telegram_insert after insert on public.entries
  referencing new table as new_rows for each statement execute function private.telegram_on_insert();
drop trigger if exists entries_telegram_delete on public.entries;
create trigger entries_telegram_delete after delete on public.entries
  referencing old table as old_rows for each statement execute function private.telegram_on_delete();

-- Every few minutes: wake the function again if something is still waiting.
create or replace function private.telegram_retry() returns void
language plpgsql volatile security definer set search_path = '' as $$
begin
  if exists (select 1 from private.telegram_outbox where sent_at is null and attempts < 6 and next_try <= now()) then
    perform private.telegram_call('send');
  end if;
end;
$$;

-- Once a day: charge a new month's fee without waiting for someone to open the app, and clean up.
create or replace function private.telegram_daily() returns void
language plpgsql volatile security definer set search_path = '' as $$
begin
  -- Not in test mode: a test on one apartment must not charge the whole building.
  perform private.charge_dues(x.building_id) from (
    select distinct u.building_id from private.telegram_chats c join public.units u on u.id = c.unit_id
    where exists (select 1 from private.telegram_config where only_units is null)
  ) x;
  delete from private.telegram_outbox where created_at < now() - interval '30 days';
  delete from private.telegram_links where expires_at < now();
end;
$$;

select cron.schedule('telegram-retry', '*/5 * * * *', 'select private.telegram_retry()');
-- 07:00 UTC is 9 or 10 in the morning in Cairo.
select cron.schedule('telegram-daily', '0 7 * * *', 'select private.telegram_daily()');

-- ---------------------------------------------------------------- resident

create or replace function private.telegram_session_unit(p_token text) returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare
  v_unit uuid := private.session_unit(p_token);
begin
  if v_unit is null then
    raise exception 'session_expired';
  end if;
  return v_unit;
end;
$$;

create or replace function public.telegram_status(p_token text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_unit uuid := private.telegram_session_unit(p_token);
begin
  return jsonb_build_object(
    'ready', private.telegram_open(v_unit),
    'chats', (select count(*) from private.telegram_chats where unit_id = v_unit)
  );
end;
$$;

-- A one-time code, good for an hour, that ties the chat that brings it to this apartment.
create or replace function public.telegram_link(p_token text, p_lang text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_unit uuid := private.telegram_session_unit(p_token);
  v_bot text := (select bot_username from private.telegram_config);
  v_code text := encode(extensions.gen_random_bytes(16), 'hex');
begin
  if v_bot is null or not private.telegram_open(v_unit) then
    raise exception 'telegram_off';
  end if;
  delete from private.telegram_links where unit_id = v_unit and (
    expires_at < now() or code_hash not in (
      select code_hash from private.telegram_links where unit_id = v_unit order by expires_at desc limit 9));
  insert into private.telegram_links (code_hash, unit_id, lang, expires_at)
  values (private.token_hash(v_code), v_unit, case when p_lang = 'en' then 'en' else 'ar' end, now() + interval '1 hour');
  return jsonb_build_object('bot', v_bot, 'code', v_code);
end;
$$;

create or replace function public.telegram_unlink(p_token text) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_unit uuid := private.telegram_session_unit(p_token);
begin
  delete from private.telegram_links where unit_id = v_unit;
  delete from private.telegram_chats where unit_id = v_unit;
end;
$$;

-- ---------------------------------------------------------------- manager

-- How many chats each connected apartment has: { ready, only: null or the test apartments, units: { unit id: count } }.
create or replace function public.telegram_units(p_building uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_manager(p_building) then
    raise exception 'not_allowed';
  end if;
  return jsonb_build_object(
    'ready', exists (select 1 from private.telegram_config where bot_username is not null),
    'only', (select to_jsonb(only_units) from private.telegram_config),
    'units', coalesce((
      select jsonb_object_agg(x.unit_id, x.n) from (
        select c.unit_id, count(*) as n
        from private.telegram_chats c join public.units u on u.id = c.unit_id
        where u.building_id = p_building group by c.unit_id
      ) x), '{}'::jsonb)
  );
end;
$$;

-- For when a resident moves out.
create or replace function public.telegram_disconnect(p_unit uuid) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_building uuid := (select building_id from public.units where id = p_unit);
begin
  if v_building is null or not public.is_manager(v_building) then
    raise exception 'not_allowed';
  end if;
  delete from private.telegram_links where unit_id = p_unit;
  delete from private.telegram_chats where unit_id = p_unit;
end;
$$;

-- ---------------------------------------------------------------- Edge Function only

create or replace function public.telegram_bot_config() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('url', function_url, 'secret', hook_secret) from private.telegram_config;
$$;

create or replace function public.telegram_bot_ready(p_username text) returns void
language sql volatile security definer set search_path = '' as $$
  update private.telegram_config set bot_username = p_username where id;
$$;

create or replace function private.telegram_unit_info(p_unit uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('building', b.name, 'currency', b.currency, 'label', u.label, 'dues', x.dues, 'bills', x.bills)
  from public.units u
  join public.buildings b on b.id = u.building_id
  join private.unit_balances(u.building_id) x on x.unit_id = u.id
  where u.id = p_unit;
$$;

-- Takes the next messages. Each one comes back by itself, later and later, until it is marked as sent.
create or replace function public.telegram_bot_take() returns jsonb
language sql volatile security definer set search_path = '' as $$
  with picked as (
    select id from private.telegram_outbox
    where sent_at is null and attempts < 6 and next_try <= now()
    order by id limit 25 for update skip locked
  ), taken as (
    update private.telegram_outbox o
    set attempts = o.attempts + 1, next_try = now() + interval '2 minutes' * power(3, o.attempts)
    from picked where o.id = picked.id
    returning o.id, o.unit_id, o.chat_id, o.event, o.entry
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', t.id, 'chat_id', t.chat_id, 'lang', c.lang, 'event', t.event, 'entry', t.entry,
    'unit', private.telegram_unit_info(t.unit_id)) order by t.id), '[]'::jsonb)
  from taken t join private.telegram_chats c on c.unit_id = t.unit_id and c.chat_id = t.chat_id;
$$;

create or replace function public.telegram_bot_sent(p_ids bigint[]) returns void
language sql volatile security definer set search_path = '' as $$
  update private.telegram_outbox set sent_at = now() where id = any (p_ids);
$$;

-- /start with a code. Returns the apartment, or null if the code is wrong, used or too old.
create or replace function public.telegram_bot_connect(p_code text, p_chat bigint) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_link private.telegram_links;
begin
  delete from private.telegram_links
  where code_hash = private.token_hash(p_code) and expires_at > now()
  returning * into v_link;
  if v_link.unit_id is null or not private.telegram_open(v_link.unit_id) then
    return null;
  end if;
  insert into private.telegram_chats (unit_id, chat_id, lang) values (v_link.unit_id, p_chat, v_link.lang)
  on conflict (unit_id, chat_id) do update set lang = excluded.lang;
  return private.telegram_unit_info(v_link.unit_id) || jsonb_build_object('lang', v_link.lang);
end;
$$;

-- The apartments a chat is connected to, for /balance.
create or replace function public.telegram_bot_units(p_chat bigint) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(private.telegram_unit_info(unit_id) || jsonb_build_object('lang', lang) order by created_at), '[]'::jsonb)
  from private.telegram_chats where chat_id = p_chat;
$$;

-- /stop, or the person blocked the bot.
create or replace function public.telegram_bot_forget(p_chat bigint) returns void
language sql volatile security definer set search_path = '' as $$
  delete from private.telegram_chats where chat_id = p_chat;
$$;

-- ---------------------------------------------------------------- who may call what

revoke all on all tables in schema private from public, anon, authenticated;
revoke execute on function
  private.telegram_call(text), private.telegram_on_insert(), private.telegram_on_delete(), private.telegram_retry(),
  private.telegram_daily(), private.telegram_open(uuid), private.telegram_session_unit(text), private.telegram_unit_info(uuid),
  public.telegram_status(text), public.telegram_link(text, text), public.telegram_unlink(text),
  public.telegram_units(uuid), public.telegram_disconnect(uuid),
  public.telegram_bot_config(), public.telegram_bot_ready(text), public.telegram_bot_take(),
  public.telegram_bot_sent(bigint[]), public.telegram_bot_connect(text, bigint), public.telegram_bot_units(bigint),
  public.telegram_bot_forget(bigint)
from public, anon, authenticated;
grant execute on function
  public.telegram_status(text), public.telegram_link(text, text), public.telegram_unlink(text)
to anon, authenticated;
grant execute on function public.telegram_units(uuid), public.telegram_disconnect(uuid) to authenticated;
grant execute on function
  public.telegram_bot_config(), public.telegram_bot_ready(text), public.telegram_bot_take(),
  public.telegram_bot_sent(bigint[]), public.telegram_bot_connect(text, bigint), public.telegram_bot_units(bigint),
  public.telegram_bot_forget(bigint)
to service_role;
