-- =====================================================================
-- Polo Coin prototype – database setup for Supabase
-- Paste this whole file into Supabase → SQL Editor → "Run".
-- It is safe to run again: it drops and recreates everything.
-- =====================================================================
--
-- Architecture
--   * All tables live in the private schema "polo", which the Supabase
--     API does NOT expose. The browser can never read or write tables
--     directly.
--   * The website only calls the api_* functions below (Postgres RPC).
--     They run as SECURITY DEFINER, check the session token and apply
--     all business rules inside one database transaction (atomic).
--   * Every movement is appended to a hash-chained ledger
--     (tx_hash = sha256(prev_hash || payload)), mimicking a blockchain.
--
-- Business rules (from the seminar paper)
--   * 1 PC = 1 USD, 100 % backed by the USD reserve.
--   * Buying PC (mint) costs a one-time fee of 1 % on top, paid in USD and
--     split 50/50 between the Polo Coin treasury and the payout partner (PSAV).
--     The fee covers currency conversion and the later redemption.
--   * Transfers between wallets and redeeming PC through the payout partner (burn)
--     are free.
--   * Escrow (smart contract): a buyer locks PC for a horse; the named vet
--     confirms the pre-purchase examination; the contract then releases the
--     PC to the seller automatically, or refunds the buyer if the horse fails.
--   * Win bonus: once locked, it can only be stopped if patron AND player
--     agree (one asks, the other confirms). Otherwise the organiser's result
--     decides: won = paid to the player, lost = refunded to the patron.
--     The buyer proposes a verified vet, the seller must accept the escrow
--     (including the vet) before the vet can report. Declined = refunded.
--     After acceptance the buyer can no longer cancel.
--     Deadlines (config.escrow_days = 14): the seller must accept within 14
--     days of locking, the vet must report within 14 days of acceptance,
--     otherwise the contract refunds the buyer. Like on a real blockchain, a contract does
--     not wake up by itself: the refund runs at the next call that touches
--     escrows after the deadline (polo.op_escrow_expire_due).
--     Locked PC sit in the wallet of the escrow contract and stay in supply.
--   * Payment requests: a professional asks a patron for a fee; the patron
--     pays it with one click (a normal transfer).
--   * Win bonus (smart contract): a patron locks a bonus for a player; the
--     named tournament organiser records the result; won = paid to the
--     player, lost = back to the patron.
--   * Standing orders: weekly or monthly payments (e.g. a groom's wages),
--     executed when due (whenever the payer's wallet is open) or on demand.
--   * Reserve: at least 30 % held as USD deposits (MiCA Art. 54), the rest in
--     US Treasury bills (up to 93 days); assumed yield 4.2 % p.a.
--   * Vets sign up with licence number, licensing authority, liability
--     insurer and a declaration of independence. Only the treasury verifies
--     vets, because a vet's report decides where escrow money goes.
--   * Transaction monitoring (anti-money laundering), risk-based so normal
--     payments still settle in seconds. A transfer is held for review only if
--       1. it is above USD 50,000 and more than 3x the sender's largest
--          earlier payment ("unusually large"),
--       2. the sender forwards >= 80% of what it received from others in the
--          last 24 hours, from USD 10,000 ("pass-through", money mule), or
--       3. several payments to the same recipient within 24 hours add up to
--          more than USD 50,000 ("split payments", structuring).
--     Held PC sit in the compliance hold wallet (visible on the ledger). The
--     payout partner or the treasury releases them or returns them. The
--     treasury can freeze a wallet: no sending, receiving or cash-out.
--   * Vet track record (polo.vet_stats): examinations reported (passed /
--     failed), missed deadlines, value examined and verified-since date,
--     shown to buyers and sellers when they choose or accept a vet.
--   * KYC: new users sign up with status 'pending'. They can log in but
--     cannot buy, send, receive or cash out until the treasury (any
--     applicant) or the payout partner (applicants from Argentina) verifies
--     them. No anonymous wallets.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

drop schema if exists polo cascade;
create schema polo;
revoke all on schema polo from public;

-- ---------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------
create table polo.accounts (
  id            serial primary key,
  username      text unique not null,
  password_hash text not null,
  display_name  text not null,
  role          text not null check (role in ('patron','pro','breeder','groom','vet','organizer','bank','admin','contract')),
  org           text not null,
  country       text not null,
  wallet        text unique not null,
  kyc           text not null default 'pending' check (kyc in ('pending','verified','rejected')),
  kyc_by        int references polo.accounts(id),      -- who verified or rejected the applicant
  kyc_at        timestamptz,
  -- Vets only: checked by the treasury before the vet can be chosen for an escrow.
  licence_no        text,
  licence_authority text,
  insurer           text,
  independence_declared_at timestamptz,
  -- Frozen by the treasury after suspicious activity: no sending, receiving or cash-out.
  frozen_at     timestamptz,
  frozen_by     int references polo.accounts(id),
  frozen_reason text,
  created_at    timestamptz not null default now(),
  usd           numeric(14,2) not null default 0 check (usd >= 0),
  pc            numeric(14,2) not null default 0 check (pc >= 0)
);

create table polo.sessions (
  token      uuid primary key default gen_random_uuid(),
  account_id int not null references polo.accounts(id) on delete cascade,
  expires_at timestamptz not null default now() + interval '12 hours'
);

create table polo.reserve (
  id  boolean primary key default true check (id),
  usd numeric(14,2) not null default 0 check (usd >= 0)
);

create table polo.ledger (
  block      bigserial primary key,
  tx_hash    text not null unique,
  prev_hash  text not null,
  kind       text not null check (kind in ('genesis','mint','transfer','redeem','lock','release','refund')),
  from_id    int references polo.accounts(id),
  to_id      int references polo.accounts(id),
  amount     numeric(14,2) not null default 0,
  fee        numeric(14,2) not null default 0,
  memo       text,
  memo_hash  text not null,          -- sha256 of the reference; the reference itself stays private
  ts_us      bigint not null,        -- timestamp in microseconds since 1970 (part of the hash)
  created_at timestamptz not null default now()
);

create table polo.config (
  id            boolean primary key default true check (id),
  fee_rate      numeric not null default 0.015,  -- 1.5 % on every purchase of PC
  bank_share    numeric not null default 0.333333333333, -- share of the fee for the payout partner (0.5 % of 1.5 %)
  reserve_yield numeric not null default 0.042,  -- yield on 3-month US Treasury bills
  cash_share    numeric not null default 0.30,   -- part of the reserve held as USD deposits (MiCA Art. 54)
  escrow_days   int     not null default 14,     -- vet report deadline, then the escrow refunds the buyer
  aml_large     numeric not null default 50000,  -- monitoring: "large" payment threshold (USD/PC)
  aml_multiple  numeric not null default 3,      -- ... and this many times the sender's largest earlier payment
  aml_passthrough_min   numeric not null default 10000, -- pass-through rule applies from this amount
  aml_passthrough_share numeric not null default 0.8    -- share of the last 24 h's incoming PC forwarded
);

create table polo.escrows (
  id           serial primary key,
  buyer_id     int not null references polo.accounts(id),
  seller_id    int not null references polo.accounts(id),
  vet_id       int not null references polo.accounts(id),
  amount       numeric(14,2) not null check (amount > 0),
  item         text not null,                       -- e.g. the horse being bought
  status       text not null default 'locked' check (status in ('locked','released','refunded')),
  vet_passed   boolean,
  refund_reason text check (refund_reason in ('vet_failed','cancelled','declined','expired')),
  created_at   timestamptz not null default now(),
  accepted_at  timestamptz,                         -- seller accepted the escrow and the vet
  expires_at   timestamptz not null,                -- seller acceptance, then vet report due by then
  settled_at   timestamptz,
  lock_block   bigint references polo.ledger(block),
  settle_block bigint references polo.ledger(block)
);

-- Transfers held by transaction monitoring until the payout partner or treasury reviews them.
create table polo.holds (
  id           serial primary key,
  from_id      int not null references polo.accounts(id),
  to_id        int not null references polo.accounts(id),
  amount       numeric(14,2) not null check (amount > 0),
  memo         text,
  rule         text not null check (rule in ('large','passthrough','split')),
  reason       text not null,                       -- shown to reviewers only (no tipping-off)
  status       text not null default 'held' check (status in ('held','released','returned')),
  created_at   timestamptz not null default now(),
  decided_at   timestamptz,
  decided_by   int references polo.accounts(id),
  sender_frozen boolean not null default false,
  lock_block   bigint references polo.ledger(block),
  settle_block bigint references polo.ledger(block)
);

create table polo.requests (
  id           serial primary key,
  requester_id int not null references polo.accounts(id),
  payer_id     int not null references polo.accounts(id),
  amount       numeric(14,2) not null check (amount > 0),
  memo         text,
  status       text not null default 'open' check (status in ('open','paid','declined')),
  created_at   timestamptz not null default now(),
  settled_at   timestamptz,
  block        bigint references polo.ledger(block)
);

-- Row Level Security as a second safety net. The schema is not exposed to the
-- API anyway; the api_* functions run as table owner and are not affected.
create table polo.bonuses (
  id           serial primary key,
  patron_id    int not null references polo.accounts(id),
  player_id    int not null references polo.accounts(id),
  organizer_id int not null references polo.accounts(id),
  amount       numeric(14,2) not null check (amount > 0),
  match        text not null,                       -- e.g. the final the bonus is tied to
  status       text not null default 'locked' check (status in ('locked','paid','refunded')),
  won          boolean,
  -- Once locked, neither side can stop the bonus alone: one asks to cancel, the other must confirm.
  cancel_requested_by int references polo.accounts(id),
  cancel_requested_at timestamptz,
  created_at   timestamptz not null default now(),
  settled_at   timestamptz,
  lock_block   bigint references polo.ledger(block),
  settle_block bigint references polo.ledger(block)
);

create table polo.standing (
  id         serial primary key,
  payer_id   int not null references polo.accounts(id),
  payee_id   int not null references polo.accounts(id),
  amount     numeric(14,2) not null check (amount > 0),
  memo       text,
  every      text not null check (every in ('week','month')),
  next_due   timestamptz not null,
  active     boolean not null default true,
  runs       int not null default 0,
  created_at timestamptz not null default now(),
  last_block bigint references polo.ledger(block)
);

alter table polo.accounts enable row level security;
alter table polo.sessions enable row level security;
alter table polo.reserve  enable row level security;
alter table polo.ledger   enable row level security;
alter table polo.config   enable row level security;
alter table polo.escrows  enable row level security;
alter table polo.requests enable row level security;
alter table polo.holds    enable row level security;
alter table polo.bonuses  enable row level security;
alter table polo.standing enable row level security;

-- ---------------------------------------------------------------------
-- Internal helpers (not callable from the website)
-- ---------------------------------------------------------------------
create function polo.wallet_of(p_seed text) returns text
language sql immutable set search_path = '' as $$
  select '0x' || substr(encode(extensions.digest(p_seed, 'sha256'), 'hex'), 1, 40)
$$;

-- Resolve a session token to an account id, or fail.
create function polo.auth(p_token uuid) returns int
language plpgsql set search_path = '' as $$
declare v_id int;
begin
  select account_id into v_id from polo.sessions
   where token = p_token and expires_at > now();
  if v_id is null then
    raise exception 'Session expired – please log in again.';
  end if;
  return v_id;
end $$;

-- Like polo.auth, but the account must also have passed KYC.
create function polo.auth_verified(p_token uuid) returns int
language plpgsql set search_path = '' as $$
declare v_id int := polo.auth(p_token); v_kyc text;
begin
  select kyc into v_kyc from polo.accounts where id = v_id;
  if exists (select 1 from polo.accounts where id = v_id and frozen_at is not null) then
    raise exception 'This wallet is frozen by the Polo Coin Treasury pending a compliance review. You cannot send, receive or cash out PC until it is lifted.';
  end if;
  if v_kyc = 'pending' then
    raise exception 'Your identity check (KYC) is still pending. You can use Polo Coin once it is verified.';
  elsif v_kyc <> 'verified' then
    raise exception 'Your KYC application was rejected. This account cannot use Polo Coin.';
  end if;
  return v_id;
end $$;

-- Append a block to the hash-chained ledger.
-- tx_hash = '0x' || sha256( prev_hash | kind | from_wallet | to_wallet | amount | fee | memo_hash | ts_us )
-- Every field in that formula is public (api_explorer), so anyone can recompute and verify the chain.
create function polo.append(p_kind text, p_from int, p_to int,
                            p_amount numeric, p_fee numeric, p_memo text)
returns polo.ledger
language plpgsql set search_path = '' as $$
declare v_prev text; v_row polo.ledger; v_now timestamptz := clock_timestamp();
        v_us bigint; v_memo_hash text; v_fw text; v_tw text;
begin
  perform pg_advisory_xact_lock(424242);          -- serialise the chain
  select tx_hash into v_prev from polo.ledger order by block desc limit 1;
  v_prev := coalesce(v_prev, repeat('0', 64));
  v_us := floor(extract(epoch from v_now) * 1000000)::bigint;
  v_memo_hash := encode(extensions.digest(coalesce(p_memo, ''), 'sha256'), 'hex');
  select wallet into v_fw from polo.accounts where id = p_from;
  select wallet into v_tw from polo.accounts where id = p_to;
  insert into polo.ledger (tx_hash, prev_hash, kind, from_id, to_id, amount, fee, memo, memo_hash, ts_us, created_at)
  values ('0x' || encode(extensions.digest(concat_ws('|',
            v_prev, p_kind, coalesce(v_fw, ''), coalesce(v_tw, ''),
            round(p_amount, 2)::numeric(14,2)::text, round(p_fee, 2)::numeric(14,2)::text,
            v_memo_hash, v_us::text), 'sha256'), 'hex'),
          v_prev, p_kind, p_from, p_to, p_amount, p_fee, p_memo, v_memo_hash, v_us, v_now)
  returning * into v_row;
  return v_row;
end $$;

create function polo.check_amount(p_amount numeric) returns numeric
language plpgsql immutable set search_path = '' as $$
begin
  if p_amount is null or p_amount <= 0 then
    raise exception 'Amount must be greater than zero.';
  end if;
  if p_amount > 1000000 then
    raise exception 'Demo limit: max. 1,000,000 per transaction.';
  end if;
  return round(p_amount, 2);
end $$;

create function polo.account_json(a polo.accounts) returns json
language sql stable set search_path = '' as $$
  select json_build_object('id', a.id, 'username', a.username, 'display_name', a.display_name,
    'role', a.role, 'org', a.org, 'country', a.country, 'wallet', a.wallet,
    'kyc', a.kyc, 'kyc_at', a.kyc_at,
    'kyc_by_name', (select display_name from polo.accounts where id = a.kyc_by),
    'licence_no', a.licence_no, 'licence_authority', a.licence_authority, 'insurer', a.insurer,
    'frozen_at', a.frozen_at,
    'usd', a.usd, 'pc', a.pc)
$$;

create function polo.tx_json(l polo.ledger) returns json
language sql stable set search_path = '' as $$
  select json_build_object(
    'block', l.block, 'tx_hash', l.tx_hash, 'prev_hash', l.prev_hash, 'kind', l.kind,
    'from_id', l.from_id, 'to_id', l.to_id,
    'from_name', (select display_name from polo.accounts where id = l.from_id),
    'to_name',   (select display_name from polo.accounts where id = l.to_id),
    'from_wallet', (select wallet from polo.accounts where id = l.from_id),
    'to_wallet',   (select wallet from polo.accounts where id = l.to_id),
    'amount', l.amount, 'fee', l.fee, 'memo', l.memo, 'created_at', l.created_at)
$$;

-- A vet's public track record, computed from the escrows the vet was named in.
create function polo.vet_stats(p_vet int) returns json
language sql stable set search_path = '' as $$
  select json_build_object(
    'reports',  count(*) filter (where e.vet_passed is not null),
    'passed',   count(*) filter (where e.vet_passed is true),
    'failed',   count(*) filter (where e.vet_passed is false),
    'missed',   count(*) filter (where e.refund_reason = 'expired' and e.accepted_at is not null),
    'open',     count(*) filter (where e.status = 'locked' and e.accepted_at is not null),
    'volume',   coalesce(sum(e.amount) filter (where e.vet_passed is not null), 0),
    'verified_at', (select kyc_at from polo.accounts where id = p_vet))
  from polo.escrows e where e.vet_id = p_vet
$$;

create function polo.escrow_json(e polo.escrows) returns json
language sql stable set search_path = '' as $$
  select json_build_object(
    'id', e.id, 'amount', e.amount, 'item', e.item, 'status', e.status, 'vet_passed', e.vet_passed,
    'buyer_id', e.buyer_id, 'seller_id', e.seller_id, 'vet_id', e.vet_id,
    'buyer_name',  (select display_name from polo.accounts where id = e.buyer_id),
    'seller_name', (select display_name from polo.accounts where id = e.seller_id),
    'vet_name',    (select display_name from polo.accounts where id = e.vet_id),
    'refund_reason', e.refund_reason, 'accepted_at', e.accepted_at,
    'vet_licence', (select licence_no from polo.accounts where id = e.vet_id),
    'vet_stats',   polo.vet_stats(e.vet_id),
    'created_at', e.created_at, 'expires_at', e.expires_at, 'settled_at', e.settled_at,
    'lock_hash',   (select tx_hash from polo.ledger where block = e.lock_block),
    'settle_hash', (select tx_hash from polo.ledger where block = e.settle_block),
    'contract_wallet', (select wallet from polo.accounts where role = 'contract' order by id limit 1))
$$;

create function polo.request_json(r polo.requests) returns json
language sql stable set search_path = '' as $$
  select json_build_object(
    'id', r.id, 'amount', r.amount, 'memo', r.memo, 'status', r.status,
    'requester_id', r.requester_id, 'payer_id', r.payer_id,
    'requester_name', (select display_name from polo.accounts where id = r.requester_id),
    'payer_name',     (select display_name from polo.accounts where id = r.payer_id),
    'created_at', r.created_at, 'settled_at', r.settled_at,
    'tx_hash', (select tx_hash from polo.ledger where block = r.block),
    'held', coalesce((select kind = 'lock' from polo.ledger where block = r.block), false))
$$;

create function polo.bonus_json(b polo.bonuses) returns json
language sql stable set search_path = '' as $$
  select json_build_object(
    'id', b.id, 'amount', b.amount, 'match', b.match, 'status', b.status, 'won', b.won,
    'patron_id', b.patron_id, 'player_id', b.player_id, 'organizer_id', b.organizer_id,
    'patron_name',    (select display_name from polo.accounts where id = b.patron_id),
    'player_name',    (select display_name from polo.accounts where id = b.player_id),
    'organizer_name', (select display_name from polo.accounts where id = b.organizer_id),
    'cancel_requested_by', b.cancel_requested_by,
    'cancel_requested_by_name', (select display_name from polo.accounts where id = b.cancel_requested_by),
    'cancel_requested_at', b.cancel_requested_at,
    'created_at', b.created_at, 'settled_at', b.settled_at,
    'lock_hash',   (select tx_hash from polo.ledger where block = b.lock_block),
    'settle_hash', (select tx_hash from polo.ledger where block = b.settle_block))
$$;

create function polo.standing_json(o polo.standing) returns json
language sql stable set search_path = '' as $$
  select json_build_object(
    'id', o.id, 'amount', o.amount, 'memo', o.memo, 'every', o.every, 'next_due', o.next_due,
    'active', o.active, 'runs', o.runs, 'created_at', o.created_at,
    'payer_id', o.payer_id, 'payee_id', o.payee_id,
    'payer_name', (select display_name from polo.accounts where id = o.payer_id),
    'payee_name', (select display_name from polo.accounts where id = o.payee_id),
    'last_hash',  (select tx_hash from polo.ledger where block = o.last_block))
$$;

create function polo.role_of(p_id int) returns text
language sql stable set search_path = '' as $$
  select role from polo.accounts where id = p_id
$$;

create function polo.contract_id() returns int
language sql stable set search_path = '' as $$
  select id from polo.accounts where username = 'escrow'
$$;

-- The compliance hold wallet: PC of transfers under review sit here, visible on the ledger.
create function polo.hold_id() returns int
language sql stable set search_path = '' as $$
  select id from polo.accounts where username = 'compliance'
$$;

-- Transaction monitoring: returns the rule and a reason if a transfer looks suspicious, else nulls.
create function polo.aml_check(p_from int, p_to int, p_amount numeric, out o_rule text, out o_reason text)
language plpgsql stable set search_path = '' as $$
declare c polo.config; v_max numeric; v_in numeric; v_out numeric; v_n int; v_sum numeric;
begin
  select * into c from polo.config;
  -- 1. Unusually large compared with the sender's own history.
  select greatest((select max(amount) from polo.ledger where kind = 'transfer' and from_id = p_from),
                  (select max(amount) from polo.holds where from_id = p_from and status = 'released')) into v_max;
  if p_amount > c.aml_large and (v_max is null or p_amount > c.aml_multiple * v_max) then
    o_rule := 'large';
    o_reason := case when v_max is null
      then format('Unusually large: first payment of this wallet, PC %s, above the PC %s threshold.',
                  to_char(p_amount, 'FM999G999G990'), to_char(c.aml_large, 'FM999G999G990'))
      else format('Unusually large: PC %s is more than %s times this wallet''s largest earlier payment (PC %s).',
                  to_char(p_amount, 'FM999G999G990'), c.aml_multiple, to_char(v_max, 'FM999G999G990')) end;
    return;
  end if;
  -- 2. Pass-through: most of what came in from others in the last 24 hours goes straight out again.
  select coalesce(sum(amount), 0) into v_in from polo.ledger
   where to_id = p_from and kind in ('transfer','release') and from_id is distinct from p_to
     and created_at > now() - interval '24 hours';
  select coalesce(sum(amount), 0) into v_out from polo.ledger
   where from_id = p_from and kind in ('transfer','lock') and created_at > now() - interval '24 hours';
  if p_amount >= c.aml_passthrough_min and v_in >= c.aml_passthrough_min
     and v_out + p_amount >= c.aml_passthrough_share * v_in then
    o_rule := 'passthrough';
    o_reason := format('Pass-through: this wallet received PC %s from others in the last 24 hours and would forward %s%% of it.',
                       to_char(v_in, 'FM999G999G990'), round(100 * (v_out + p_amount) / v_in));
    return;
  end if;
  -- 3. Split payments: several smaller payments to the same recipient that together pass the threshold.
  select count(*), coalesce(sum(amount), 0) into v_n, v_sum from polo.ledger
   where kind = 'transfer' and from_id = p_from and to_id = p_to and created_at > now() - interval '24 hours';
  if v_n >= 2 and p_amount <= c.aml_large and v_sum + p_amount > c.aml_large then
    o_rule := 'split';
    o_reason := format('Split payments: %s payments to the same recipient within 24 hours add up to PC %s.',
                       v_n + 1, to_char(v_sum + p_amount, 'FM999G999G990'));
  end if;
end $$;

-- ---------------------------------------------------------------------
-- Business operations. Used by the api_* functions and by the demo seed,
-- so the starting data follows exactly the same rules.
-- ---------------------------------------------------------------------

-- Mint: USD from the buyer's bank account into the reserve, the same amount of PC is issued.
-- The buyer pays a one-time fee of fee_rate on top (in USD), shared between treasury and payout partner.
create function polo.op_buy(p_id int, p_amount numeric) returns polo.ledger
language plpgsql set search_path = '' as $$
declare v_amt numeric := polo.check_amount(p_amount); c polo.config; v_fee numeric; v_bank_fee numeric;
        v_bank int; v_admin int; a polo.accounts;
begin
  select * into c from polo.config;
  v_fee := round(v_amt * c.fee_rate, 2);
  v_bank_fee := round(v_fee * c.bank_share, 2);
  select id into v_bank  from polo.accounts where role = 'bank'  order by id limit 1;
  select id into v_admin from polo.accounts where role = 'admin' order by id limit 1;
  perform 1 from polo.accounts where id in (p_id, v_bank, v_admin) order by id for update;
  select * into a from polo.accounts where id = p_id;
  if a.usd < v_amt + v_fee then
    raise exception 'Insufficient USD balance: % needed incl. 1.5%% fee, % available.', v_amt + v_fee, a.usd;
  end if;
  update polo.accounts set usd = usd - (v_amt + v_fee), pc = pc + v_amt where id = p_id;
  update polo.accounts set usd = usd + v_bank_fee where id = v_bank;
  update polo.accounts set usd = usd + (v_fee - v_bank_fee) where id = v_admin;
  update polo.reserve set usd = usd + v_amt where id;
  return polo.append('mint', null, p_id, v_amt, v_fee, 'USD deposited into reserve, PC minted');
end $$;

-- Transfer between wallets: free and final.
create function polo.op_transfer(p_from int, p_to int, p_amount numeric, p_memo text) returns polo.ledger
language plpgsql set search_path = '' as $$
declare v_amt numeric := polo.check_amount(p_amount); a polo.accounts; r record; v_hold int; t polo.ledger;
begin
  if p_to = p_from then raise exception 'You cannot send PC to yourself.'; end if;
  if not exists (select 1 from polo.accounts where id = p_to and role <> 'contract') then
    raise exception 'Recipient not found.';
  end if;
  if not exists (select 1 from polo.accounts where id = p_to and kyc = 'verified') then
    raise exception 'The recipient has not passed KYC yet and cannot receive PC.';
  end if;
  if exists (select 1 from polo.accounts where id = p_to and frozen_at is not null) then
    raise exception 'The recipient''s wallet is frozen and cannot receive PC right now.';
  end if;
  perform 1 from polo.accounts where id in (p_from, p_to, polo.hold_id()) order by id for update;
  select * into a from polo.accounts where id = p_from;
  if a.pc < v_amt then
    raise exception 'Insufficient PC balance (available: %).', a.pc;
  end if;
  -- Transaction monitoring: suspicious transfers go to the compliance hold wallet instead.
  select * into r from polo.aml_check(p_from, p_to, v_amt);
  if r.o_rule is not null then
    insert into polo.holds (from_id, to_id, amount, memo, rule, reason)
    values (p_from, p_to, v_amt, nullif(trim(left(p_memo, 120)), ''), r.o_rule, r.o_reason) returning id into v_hold;
    update polo.accounts set pc = pc - v_amt where id = p_from;
    update polo.accounts set pc = pc + v_amt where id = polo.hold_id();
    t := polo.append('lock', p_from, polo.hold_id(), v_amt, 0, 'Payment #' || v_hold || ' held for compliance review');
    update polo.holds set lock_block = t.block where id = v_hold;
    return t;
  end if;
  update polo.accounts set pc = pc - v_amt where id = p_from;
  update polo.accounts set pc = pc + v_amt where id = p_to;
  return polo.append('transfer', p_from, p_to, v_amt, 0, nullif(trim(left(p_memo, 120)), ''));
end $$;

-- Burn: PC destroyed, USD paid from the reserve to the holder's bank account through the payout partner. Free.
create function polo.op_redeem(p_id int, p_amount numeric) returns polo.ledger
language plpgsql set search_path = '' as $$
declare v_amt numeric := polo.check_amount(p_amount); v_bank int; a polo.accounts;
begin
  select id into v_bank from polo.accounts where role = 'bank' order by id limit 1;
  select * into a from polo.accounts where id = p_id for update;
  if a.pc < v_amt then
    raise exception 'Insufficient PC balance (available: %).', a.pc;
  end if;
  update polo.accounts set pc = pc - v_amt, usd = usd + v_amt where id = p_id;
  update polo.reserve set usd = usd - v_amt where id;
  return polo.append('redeem', p_id, v_bank, v_amt, 0, 'PC burned, USD paid out by payout partner');
end $$;

-- Escrow: lock the buyer's PC in the contract wallet.
create function polo.op_escrow_lock(p_buyer int, p_seller int, p_vet int, p_amount numeric, p_item text) returns polo.escrows
language plpgsql set search_path = '' as $$
declare v_amt numeric := polo.check_amount(p_amount); v_item text := trim(left(coalesce(p_item, ''), 80));
        v_contract int := polo.contract_id(); a polo.accounts; e polo.escrows; t polo.ledger;
begin
  if length(v_item) < 2 then raise exception 'Describe what you are buying, e.g. the horse''s name.'; end if;
  if p_seller = p_buyer then raise exception 'You cannot buy from yourself.'; end if;
  if not exists (select 1 from polo.accounts where id = p_seller and kyc = 'verified' and frozen_at is null and role in ('patron','pro','breeder')) then
    raise exception 'The seller must be a verified patron, player or breeder.';
  end if;
  if not exists (select 1 from polo.accounts where id = p_vet and kyc = 'verified' and role = 'vet') then
    raise exception 'Choose a verified veterinarian for the pre-purchase examination.';
  end if;
  perform 1 from polo.accounts where id in (p_buyer, v_contract) order by id for update;
  select * into a from polo.accounts where id = p_buyer;
  if a.pc < v_amt then
    raise exception 'Insufficient PC balance (available: %).', a.pc;
  end if;
  insert into polo.escrows (buyer_id, seller_id, vet_id, amount, item, expires_at)
  values (p_buyer, p_seller, p_vet, v_amt, v_item,
          now() + make_interval(days => (select escrow_days from polo.config))) returning * into e;
  update polo.accounts set pc = pc - v_amt where id = p_buyer;
  update polo.accounts set pc = pc + v_amt where id = v_contract;
  t := polo.append('lock', p_buyer, v_contract, v_amt, 0, 'Escrow #' || e.id || ': ' || v_item);
  update polo.escrows set lock_block = t.block where id = e.id returning * into e;
  return e;
end $$;

-- Escrow: the contract pays out to the seller (vet passed) or back to the buyer
-- (p_reason: 'vet_failed', 'cancelled' by the buyer, or 'expired' without a vet report).
create function polo.op_escrow_settle(p_escrow int, p_release boolean, p_vet_passed boolean, p_reason text) returns polo.escrows
language plpgsql set search_path = '' as $$
declare e polo.escrows; v_contract int := polo.contract_id(); v_to int; t polo.ledger;
begin
  select * into e from polo.escrows where id = p_escrow for update;
  if e.id is null then raise exception 'Escrow not found.'; end if;
  if e.status <> 'locked' then raise exception 'Escrow #% is already %.', e.id, e.status; end if;
  v_to := case when p_release then e.seller_id else e.buyer_id end;
  perform 1 from polo.accounts where id in (v_to, v_contract) order by id for update;
  update polo.accounts set pc = pc - e.amount where id = v_contract;
  update polo.accounts set pc = pc + e.amount where id = v_to;
  t := polo.append(case when p_release then 'release' else 'refund' end, v_contract, v_to, e.amount, 0,
                   'Escrow #' || e.id || case when p_release then ': vet check passed, paid to seller'
                                          when p_reason = 'vet_failed' then ': vet check failed, refunded'
                                          when p_reason = 'declined' then ': declined by seller, refunded'
                                          when p_reason = 'expired' and e.accepted_at is null then ': not accepted by seller within '
                                               || (select escrow_days from polo.config) || ' days, refunded'
                                          when p_reason = 'expired' then ': no vet report within '
                                               || (select escrow_days from polo.config) || ' days, refunded'
                                          else ': cancelled by buyer, refunded' end);
  update polo.escrows set status = case when p_release then 'released' else 'refunded' end,
         vet_passed = p_vet_passed, refund_reason = case when p_release then null else p_reason end,
         settled_at = now(), settle_block = t.block
   where id = e.id returning * into e;
  return e;
end $$;

-- Escrow deadline: refund every open escrow whose vet report is overdue. Returns how many were refunded.
create function polo.op_escrow_expire_due() returns int
language plpgsql set search_path = '' as $$
declare r record; n int := 0;
begin
  for r in select id from polo.escrows where status = 'locked' and expires_at <= now() order by id loop
    perform polo.op_escrow_settle(r.id, false, null, 'expired');
    n := n + 1;
  end loop;
  return n;
end $$;

-- Escrow: the seller accepts the terms and the proposed vet. From now on the vet has 14 days to report,
-- and the buyer can no longer cancel.
create function polo.op_escrow_accept(p_escrow int, p_seller int) returns polo.escrows
language plpgsql set search_path = '' as $$
declare e polo.escrows;
begin
  select * into e from polo.escrows where id = p_escrow for update;
  if e.id is null then raise exception 'Escrow not found.'; end if;
  if e.seller_id <> p_seller then raise exception 'Only the seller named in escrow #% can accept it.', e.id; end if;
  if e.status <> 'locked' then raise exception 'Escrow #% is already %.', e.id, e.status; end if;
  if e.accepted_at is not null then raise exception 'You have already accepted escrow #%.', e.id; end if;
  update polo.escrows set accepted_at = now(),
         expires_at = now() + make_interval(days => (select escrow_days from polo.config))
   where id = e.id returning * into e;
  return e;
end $$;

-- Compliance review of a held transfer: release it to the recipient or return it to the sender.
create function polo.op_hold_decide(p_hold int, p_reviewer int, p_release boolean) returns polo.holds
language plpgsql set search_path = '' as $$
declare h polo.holds; v_to int; t polo.ledger;
begin
  select * into h from polo.holds where id = p_hold for update;
  if h.id is null then raise exception 'Held payment not found.'; end if;
  if h.status <> 'held' then raise exception 'Payment #% has already been %.', h.id, h.status; end if;
  if p_release and exists (select 1 from polo.accounts where id = h.to_id and frozen_at is not null) then
    raise exception 'The recipient''s wallet is frozen. Return the payment to the sender instead.';
  end if;
  v_to := case when p_release then h.to_id else h.from_id end;
  perform 1 from polo.accounts where id in (v_to, polo.hold_id()) order by id for update;
  update polo.accounts set pc = pc - h.amount where id = polo.hold_id();
  update polo.accounts set pc = pc + h.amount where id = v_to;
  t := polo.append(case when p_release then 'release' else 'refund' end, polo.hold_id(), v_to, h.amount, 0,
                   'Payment #' || h.id || case when p_release then ' released after compliance review'
                                          else ' returned to sender after compliance review' end);
  update polo.holds set status = case when p_release then 'released' else 'returned' end,
         decided_at = now(), decided_by = p_reviewer, settle_block = t.block
   where id = h.id returning * into h;
  return h;
end $$;

-- Freeze or unfreeze a customer wallet (treasury only).
create function polo.op_freeze(p_account int, p_by int, p_reason text) returns polo.accounts
language plpgsql set search_path = '' as $$
declare a polo.accounts; v_reason text := trim(left(coalesce(p_reason, ''), 200));
begin
  select * into a from polo.accounts where id = p_account for update;
  if a.id is null then raise exception 'Account not found.'; end if;
  if a.role in ('bank','admin','contract') then raise exception 'This account cannot be frozen.'; end if;
  if a.frozen_at is not null then raise exception '% is already frozen.', a.display_name; end if;
  if length(v_reason) < 5 then raise exception 'Give a short reason for the freeze (it stays internal).'; end if;
  update polo.accounts set frozen_at = now(), frozen_by = p_by, frozen_reason = v_reason where id = a.id returning * into a;
  return a;
end $$;

-- Win bonus: the patron locks the bonus in the contract wallet.
create function polo.op_bonus_lock(p_patron int, p_player int, p_organizer int, p_amount numeric, p_match text) returns polo.bonuses
language plpgsql set search_path = '' as $$
declare v_amt numeric := polo.check_amount(p_amount); v_match text := trim(left(coalesce(p_match, ''), 80));
        v_contract int := polo.contract_id(); a polo.accounts; b polo.bonuses; t polo.ledger;
begin
  if length(v_match) < 2 then raise exception 'Name the match the bonus is tied to, e.g. the final.'; end if;
  if p_player = p_patron then raise exception 'You cannot promise a bonus to yourself.'; end if;
  if not exists (select 1 from polo.accounts where id = p_player and kyc = 'verified' and frozen_at is null and role in ('pro','groom')) then
    raise exception 'The bonus must go to a verified player or groom.';
  end if;
  if not exists (select 1 from polo.accounts where id = p_organizer and kyc = 'verified' and role = 'organizer') then
    raise exception 'Choose the tournament organiser who records the result.';
  end if;
  perform 1 from polo.accounts where id in (p_patron, v_contract) order by id for update;
  select * into a from polo.accounts where id = p_patron;
  if a.pc < v_amt then
    raise exception 'Insufficient PC balance (available: %).', a.pc;
  end if;
  insert into polo.bonuses (patron_id, player_id, organizer_id, amount, match)
  values (p_patron, p_player, p_organizer, v_amt, v_match) returning * into b;
  update polo.accounts set pc = pc - v_amt where id = p_patron;
  update polo.accounts set pc = pc + v_amt where id = v_contract;
  t := polo.append('lock', p_patron, v_contract, v_amt, 0, 'Win bonus #' || b.id || ': ' || v_match);
  update polo.bonuses set lock_block = t.block where id = b.id returning * into b;
  return b;
end $$;

-- Win bonus: the contract pays the player (won) or refunds the patron (lost or cancelled).
create function polo.op_bonus_settle(p_bonus int, p_pay boolean, p_won boolean) returns polo.bonuses
language plpgsql set search_path = '' as $$
declare b polo.bonuses; v_contract int := polo.contract_id(); v_to int; t polo.ledger;
begin
  select * into b from polo.bonuses where id = p_bonus for update;
  if b.id is null then raise exception 'Win bonus not found.'; end if;
  if b.status <> 'locked' then raise exception 'Win bonus #% is already %.', b.id, b.status; end if;
  v_to := case when p_pay then b.player_id else b.patron_id end;
  perform 1 from polo.accounts where id in (v_to, v_contract) order by id for update;
  update polo.accounts set pc = pc - b.amount where id = v_contract;
  update polo.accounts set pc = pc + b.amount where id = v_to;
  t := polo.append(case when p_pay then 'release' else 'refund' end, v_contract, v_to, b.amount, 0,
                   'Win bonus #' || b.id || case when p_pay then ': match won, paid to player'
                                             when p_won is false then ': match lost, refunded'
                                             else ': cancelled by patron and player, refunded' end);
  update polo.bonuses set status = case when p_pay then 'paid' else 'refunded' end,
         won = p_won, settled_at = now(), settle_block = t.block
   where id = b.id returning * into b;
  return b;
end $$;

-- Standing order: pay the next instalment now and move the due date on by one period.
create function polo.op_standing_run(p_order int) returns polo.ledger
language plpgsql set search_path = '' as $$
declare o polo.standing; t polo.ledger;
begin
  select * into o from polo.standing where id = p_order for update;
  if o.id is null then raise exception 'Standing order not found.'; end if;
  if not o.active then raise exception 'Standing order #% has been cancelled.', o.id; end if;
  t := polo.op_transfer(o.payer_id, o.payee_id, o.amount, coalesce(o.memo, 'Standing order') || ' (standing order #' || o.id || ')');
  update polo.standing set runs = runs + 1, last_block = t.block,
         next_due = next_due + case when every = 'week' then interval '7 days' else interval '1 month' end
   where id = o.id;
  return t;
end $$;

-- Demo seed: fictional people and organisations, plus a short history so every page has data.
create function polo.seed() returns void
language plpgsql set search_path = '' as $$
declare v_pw text := extensions.crypt('polo2026', extensions.gen_salt('bf'));
        v_patron int; v_pro int; v_breeder int; v_vet int; v_groom int; v_org int; v_t polo.ledger; v_e polo.escrows;
        v_b polo.bonuses; v_o int;
begin
  truncate polo.sessions, polo.holds, polo.standing, polo.bonuses, polo.requests, polo.escrows, polo.ledger, polo.accounts, polo.reserve, polo.config restart identity cascade;
  insert into polo.config default values;
  insert into polo.reserve (usd) values (0);
  insert into polo.accounts (username, password_hash, display_name, role, org, country, wallet, usd, pc, kyc) values
    ('patron',  v_pw, 'James Whitfield',   'patron',  'Team Blue Oak',           'Switzerland'   , polo.wallet_of('patron'),  250000, 0, 'verified'),
    ('pro',     v_pw, 'Facundo Ríos',      'pro',     '7-goal professional',     'Argentina',      polo.wallet_of('pro'),          0, 0, 'verified'),
    ('breeder', v_pw, 'Estancia La Aurora','breeder', 'Polo pony breeder',       'Argentina',      polo.wallet_of('breeder'),      0, 0, 'verified'),
    ('bank',    v_pw, 'Pampa Sur Pagos',   'bank',    'Payout partner (fictional)','Argentina',      polo.wallet_of('bank'),         0, 0, 'verified'),
    ('admin',   v_pw, 'Polo Coin Treasury','admin',   'Issuer & reserve manager','Switzerland',    polo.wallet_of('admin'),        0, 0, 'verified'),
    ('vet',     v_pw, 'Dr. Lucía Ferrer',  'vet',     'Equine vet, Pilar (fictional)', 'Argentina', polo.wallet_of('vet'),         0, 0, 'verified'),
    ('groom',   v_pw, 'Martín Gómez',      'groom',   'Groom, Team Blue Oak',    'Argentina',      polo.wallet_of('groom'),        0, 0, 'verified'),
    ('organizer', v_pw, 'Alpine Polo Events','organizer','Tournament organiser (fictional)','Switzerland', polo.wallet_of('organizer'), 0, 0, 'verified'),
    -- The escrow smart contract holds locked PC. It has a wallet but nobody can log in to it.
    ('escrow', extensions.crypt(gen_random_uuid()::text, extensions.gen_salt('bf')), 'Polo Coin Escrow Contract', 'contract',
               'Smart contract', 'Switzerland', polo.wallet_of('escrow-contract'), 0, 0, 'verified'),
    -- Transfers under compliance review sit here until the payout partner or treasury decides.
    ('compliance', extensions.crypt(gen_random_uuid()::text, extensions.gen_salt('bf')), 'Polo Coin Compliance Hold', 'contract',
               'Held for AML review', 'Switzerland', polo.wallet_of('compliance-hold'), 0, 0, 'verified');
  update polo.accounts set licence_no = 'MP 3307 (fictional)', licence_authority = 'Provincial veterinary register, Buenos Aires',
         insurer = 'Seguros del Plata (fictional)', independence_declared_at = now() - interval '200 days',
         kyc_by = (select id from polo.accounts where username = 'admin'), kyc_at = now() - interval '199 days'
   where username = 'vet';
  -- Open sign-up applications, so the KYC review can be shown right away (one of them a vet).
  insert into polo.accounts (username, password_hash, display_name, role, org, country, wallet, usd, pc, kyc, created_at) values
    ('charlotte', v_pw, 'Charlotte Hayes',   'patron', 'Team Hollow Creek',   'Germany'      , polo.wallet_of('charlotte'), 100000, 0, 'pending', now() - interval '2 hours'),
    ('valentina', v_pw, 'Valentina Arrieta', 'pro',    '4-goal professional', 'Argentina',     polo.wallet_of('valentina'),      0, 0, 'pending', now() - interval '25 minutes');
  insert into polo.accounts (username, password_hash, display_name, role, org, country, wallet, kyc, created_at,
                             licence_no, licence_authority, insurer, independence_declared_at) values
    ('tomas', v_pw, 'Dr. Tomás Iriarte', 'vet', 'Equine clinic, Cañuelas (fictional)', 'Argentina', polo.wallet_of('tomas'),
     'pending', now() - interval '50 minutes', 'MP 5172 (fictional)', 'Provincial veterinary register, Buenos Aires',
     'Seguros del Plata (fictional)', now() - interval '50 minutes');
  perform polo.append('genesis', null, null, 0, 0, 'Polo Coin genesis block');

  -- Starting history: the patron has used Polo Coin before the demo begins.
  select id into v_patron  from polo.accounts where username = 'patron';
  select id into v_pro     from polo.accounts where username = 'pro';
  select id into v_breeder from polo.accounts where username = 'breeder';
  select id into v_vet     from polo.accounts where username = 'vet';
  select id into v_groom   from polo.accounts where username = 'groom';
  select id into v_org     from polo.accounts where username = 'organizer';
  perform polo.op_buy(v_patron, 60000);
  perform polo.op_transfer(v_patron, v_pro, 12000, 'Tournament fee, Snow Polo St. Moritz');
  perform polo.op_redeem(v_pro, 4000);
  -- Two earlier horse purchases examined by Dr. Ferrer, so her track record is not empty.
  v_e := polo.op_escrow_lock(v_patron, v_breeder, v_vet, 9000, 'Gelding "Pampero", 9 years');
  perform polo.op_escrow_accept(v_e.id, v_breeder);
  perform polo.op_escrow_settle(v_e.id, true, true, null);
  v_e := polo.op_escrow_lock(v_patron, v_breeder, v_vet, 7500, 'Mare "Brisa", 6 years');
  perform polo.op_escrow_accept(v_e.id, v_breeder);
  perform polo.op_escrow_settle(v_e.id, false, false, 'vet_failed');
  v_e := polo.op_escrow_lock(v_patron, v_breeder, v_vet, 18000, 'Mare "La Bonita", 7 years');
  perform polo.op_escrow_accept(v_e.id, v_breeder);   -- accepted, waiting for the vet
  v_b := polo.op_bonus_lock(v_patron, v_pro, v_org, 3000, 'Final, Alpine Polo Cup');
  -- The groom's monthly wages: paid once already, next instalment due in a month.
  insert into polo.standing (payer_id, payee_id, amount, memo, every, next_due)
  values (v_patron, v_groom, 2500, 'Monthly wages', 'month', now()) returning id into v_o;
  perform polo.op_standing_run(v_o);
  -- A payment caught by transaction monitoring: far larger than anything the patron paid before.
  perform polo.op_buy(v_patron, 80000);
  perform polo.op_transfer(v_patron, v_breeder, 80000, 'Six polo ponies for the season');
  -- One open payment request: the player asks for the next tournament fee.
  insert into polo.requests (requester_id, payer_id, amount, memo)
  values (v_pro, v_patron, 9500, 'Tournament fee, Polo Gold Cup Gstaad');
end $$;

-- ---------------------------------------------------------------------
-- Public API (called by the website via supabase.rpc)
-- ---------------------------------------------------------------------
create or replace function public.api_login(p_username text, p_password text) returns json
language plpgsql security definer set search_path = '' as $$
declare a polo.accounts; v_token uuid;
begin
  select * into a from polo.accounts where username = lower(trim(p_username)) and role <> 'contract';
  if a.id is null or a.password_hash <> extensions.crypt(p_password, a.password_hash) then
    raise exception 'Wrong username or password.';
  end if;
  delete from polo.sessions where expires_at < now();
  insert into polo.sessions (account_id) values (a.id) returning token into v_token;
  return json_build_object('token', v_token, 'account', polo.account_json(a));
end $$;

create or replace function public.api_logout(p_token uuid) returns void
language sql security definer set search_path = '' as $$
  delete from polo.sessions where token = p_token
$$;

create or replace function public.api_me(p_token uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare a polo.accounts;
begin
  select * into a from polo.accounts where id = polo.auth(p_token);
  return polo.account_json(a);
end $$;

-- Directory of counterparties (no balances). The escrow contract is not a counterparty.
create or replace function public.api_directory(p_token uuid) returns json
language plpgsql security definer set search_path = '' as $$
begin
  perform polo.auth(p_token);
  return (select coalesce(json_agg(json_build_object('id', id, 'display_name', display_name,
            'role', role, 'org', org, 'country', country, 'wallet', wallet, 'licence_no', licence_no,
            'licence_authority', licence_authority,
            'vet_stats', case when role = 'vet' then polo.vet_stats(id) end) order by id), '[]')
          from polo.accounts where kyc = 'verified' and role <> 'contract' and frozen_at is null);
end $$;

create or replace function public.api_buy(p_token uuid, p_amount numeric) returns json
language plpgsql security definer set search_path = '' as $$
begin
  return polo.tx_json(polo.op_buy(polo.auth_verified(p_token), p_amount));
end $$;

create or replace function public.api_transfer(p_token uuid, p_to int, p_amount numeric, p_memo text) returns json
language plpgsql security definer set search_path = '' as $$
begin
  return polo.tx_json(polo.op_transfer(polo.auth_verified(p_token), p_to, p_amount, p_memo));
end $$;

create or replace function public.api_redeem(p_token uuid, p_amount numeric) returns json
language plpgsql security definer set search_path = '' as $$
begin
  return polo.tx_json(polo.op_redeem(polo.auth_verified(p_token), p_amount));
end $$;

-- ---------------------------------------------------------------------
-- Escrow (smart contract for horse purchases)
-- ---------------------------------------------------------------------
create or replace function public.api_escrow_create(p_token uuid, p_seller int, p_vet int, p_amount numeric, p_item text) returns json
language plpgsql security definer set search_path = '' as $$
begin
  return polo.escrow_json(polo.op_escrow_lock(polo.auth_verified(p_token), p_seller, p_vet, p_amount, p_item));
end $$;

-- The named vet reports the pre-purchase examination; the contract settles immediately.
create or replace function public.api_escrow_vet(p_token uuid, p_escrow int, p_passed boolean) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); e polo.escrows;
begin
  select * into e from polo.escrows where id = p_escrow;
  if e.id is null then raise exception 'Escrow not found.'; end if;
  if e.vet_id <> v_id then raise exception 'Only the veterinarian named in escrow #% can report the examination.', e.id; end if;
  -- Deadline passed: the refund wins over a late report (an error here would roll the refund back).
  perform polo.op_escrow_expire_due();
  select * into e from polo.escrows where id = p_escrow;
  if e.refund_reason = 'expired' then return polo.escrow_json(e); end if;
  if e.status = 'locked' and e.accepted_at is null then
    raise exception 'The seller has not accepted escrow #% yet. You can report once the seller has accepted you as vet.', e.id;
  end if;
  return polo.escrow_json(polo.op_escrow_settle(e.id, p_passed, p_passed, case when p_passed then null else 'vet_failed' end));
end $$;

-- The buyer can cancel while the examination is still open; the PC go back to the buyer.
create or replace function public.api_escrow_cancel(p_token uuid, p_escrow int) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); e polo.escrows;
begin
  select * into e from polo.escrows where id = p_escrow;
  if e.id is null then raise exception 'Escrow not found.'; end if;
  if e.buyer_id <> v_id then raise exception 'Only the buyer can cancel escrow #%.', e.id; end if;
  perform polo.op_escrow_expire_due();
  select * into e from polo.escrows where id = p_escrow;
  if e.refund_reason = 'expired' then return polo.escrow_json(e); end if;
  if e.status = 'locked' and e.accepted_at is not null then
    raise exception 'The seller has accepted escrow #%, so it can no longer be cancelled. It settles with the vet''s report, or refunds you if there is none within % days.',
      e.id, (select escrow_days from polo.config);
  end if;
  return polo.escrow_json(polo.op_escrow_settle(e.id, false, null, 'cancelled'));
end $$;

-- The seller accepts the escrow and the proposed vet, or declines it (the PC go back to the buyer).
create or replace function public.api_escrow_accept(p_token uuid, p_escrow int) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); e polo.escrows;
begin
  perform polo.op_escrow_expire_due();
  select * into e from polo.escrows where id = p_escrow;
  if e.refund_reason = 'expired' then return polo.escrow_json(e); end if;
  return polo.escrow_json(polo.op_escrow_accept(p_escrow, v_id));
end $$;

create or replace function public.api_escrow_decline(p_token uuid, p_escrow int) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); e polo.escrows;
begin
  perform polo.op_escrow_expire_due();
  select * into e from polo.escrows where id = p_escrow;
  if e.id is null then raise exception 'Escrow not found.'; end if;
  if e.seller_id <> v_id then raise exception 'Only the seller named in escrow #% can decline it.', e.id; end if;
  if e.refund_reason = 'expired' then return polo.escrow_json(e); end if;
  if e.status = 'locked' and e.accepted_at is not null then
    raise exception 'You have already accepted escrow #%. It now settles with the vet''s report.', e.id;
  end if;
  return polo.escrow_json(polo.op_escrow_settle(e.id, false, null, 'declined'));
end $$;

-- Escrows the caller is part of; treasury and payout partner see all.
create or replace function public.api_escrows(p_token uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token); v_role text := polo.role_of(v_id);
begin
  perform polo.op_escrow_expire_due();   -- every wallet refresh enforces the deadline
  return (select coalesce(json_agg(polo.escrow_json(e) order by (e.status = 'locked') desc, e.id desc), '[]')
            from polo.escrows e
           where v_role in ('admin','bank') or v_id in (e.buyer_id, e.seller_id, e.vet_id));
end $$;

-- ---------------------------------------------------------------------
-- Payment requests
-- ---------------------------------------------------------------------
create or replace function public.api_request_create(p_token uuid, p_payer int, p_amount numeric, p_memo text) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); v_amt numeric := polo.check_amount(p_amount); r polo.requests;
begin
  if p_payer = v_id then raise exception 'You cannot request money from yourself.'; end if;
  if not exists (select 1 from polo.accounts where id = p_payer and kyc = 'verified' and role not in ('contract')) then
    raise exception 'Payer not found or not verified.';
  end if;
  if (select count(*) from polo.requests where requester_id = v_id and status = 'open') >= 20 then
    raise exception 'Demo limit: max. 20 open requests.';
  end if;
  insert into polo.requests (requester_id, payer_id, amount, memo)
  values (v_id, p_payer, v_amt, nullif(trim(left(p_memo, 120)), '')) returning * into r;
  return polo.request_json(r);
end $$;

create or replace function public.api_request_pay(p_token uuid, p_request int) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); r polo.requests; t polo.ledger;
begin
  select * into r from polo.requests where id = p_request for update;
  if r.id is null then raise exception 'Request not found.'; end if;
  if r.payer_id <> v_id then raise exception 'This request is addressed to someone else.'; end if;
  if r.status <> 'open' then raise exception 'This request is already %.', r.status; end if;
  t := polo.op_transfer(v_id, r.requester_id, r.amount, coalesce(r.memo, 'Payment request #' || r.id));
  update polo.requests set status = 'paid', settled_at = now(), block = t.block where id = r.id returning * into r;
  return polo.request_json(r);
end $$;

-- The payer declines, or the requester withdraws the request.
create or replace function public.api_request_decline(p_token uuid, p_request int) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token); r polo.requests;
begin
  select * into r from polo.requests where id = p_request for update;
  if r.id is null then raise exception 'Request not found.'; end if;
  if v_id not in (r.payer_id, r.requester_id) then raise exception 'This request is not yours.'; end if;
  if r.status <> 'open' then raise exception 'This request is already %.', r.status; end if;
  update polo.requests set status = 'declined', settled_at = now() where id = r.id returning * into r;
  return polo.request_json(r);
end $$;

create or replace function public.api_requests(p_token uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token);
begin
  return (select coalesce(json_agg(polo.request_json(r) order by (r.status = 'open') desc, r.id desc), '[]')
            from (select * from polo.requests where v_id in (requester_id, payer_id) order by id desc limit 50) r);
end $$;

-- Own transactions; bank and admin see the whole ledger.
-- ---------------------------------------------------------------------
-- Win bonus (smart contract tied to a match result)
-- ---------------------------------------------------------------------
create or replace function public.api_bonus_create(p_token uuid, p_player int, p_organizer int, p_amount numeric, p_match text) returns json
language plpgsql security definer set search_path = '' as $$
begin
  return polo.bonus_json(polo.op_bonus_lock(polo.auth_verified(p_token), p_player, p_organizer, p_amount, p_match));
end $$;

-- The named organiser records the result; the contract settles immediately.
create or replace function public.api_bonus_result(p_token uuid, p_bonus int, p_won boolean) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); b polo.bonuses;
begin
  select * into b from polo.bonuses where id = p_bonus;
  if b.id is null then raise exception 'Win bonus not found.'; end if;
  if b.organizer_id <> v_id then raise exception 'Only the organiser named in win bonus #% can record the result.', b.id; end if;
  return polo.bonus_json(polo.op_bonus_settle(b.id, p_won, p_won));
end $$;

create or replace function public.api_bonus_cancel(p_token uuid, p_bonus int) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); b polo.bonuses;
begin
  -- A locked bonus is a promise: it can only be stopped if patron and player both agree.
  -- The first call asks to cancel, the other party's call confirms it and refunds the patron.
  select * into b from polo.bonuses where id = p_bonus for update;
  if b.id is null then raise exception 'Win bonus not found.'; end if;
  if v_id not in (b.patron_id, b.player_id) then raise exception 'Only the patron and the player of win bonus #% can cancel it.', b.id; end if;
  if b.status <> 'locked' then raise exception 'Win bonus #% is already %.', b.id, b.status; end if;
  if b.cancel_requested_by is null then
    update polo.bonuses set cancel_requested_by = v_id, cancel_requested_at = now() where id = b.id returning * into b;
    return polo.bonus_json(b);
  end if;
  if b.cancel_requested_by = v_id then
    raise exception 'You have already asked to cancel win bonus #%. The other side has to confirm.', b.id;
  end if;
  return polo.bonus_json(polo.op_bonus_settle(b.id, false, null));
end $$;

-- The other party declines a cancellation request, or the requester withdraws it: the bonus stays locked.
create or replace function public.api_bonus_keep(p_token uuid, p_bonus int) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); b polo.bonuses;
begin
  select * into b from polo.bonuses where id = p_bonus for update;
  if b.id is null then raise exception 'Win bonus not found.'; end if;
  if v_id not in (b.patron_id, b.player_id) then raise exception 'Only the patron and the player of win bonus #% can do this.', b.id; end if;
  if b.status <> 'locked' or b.cancel_requested_by is null then raise exception 'There is no open cancellation request for win bonus #%.', b.id; end if;
  update polo.bonuses set cancel_requested_by = null, cancel_requested_at = null where id = b.id returning * into b;
  return polo.bonus_json(b);
end $$;

create or replace function public.api_bonuses(p_token uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token); v_role text := polo.role_of(v_id);
begin
  return (select coalesce(json_agg(polo.bonus_json(b) order by (b.status = 'locked') desc, b.id desc), '[]')
            from polo.bonuses b
           where v_role in ('admin','bank') or v_id in (b.patron_id, b.player_id, b.organizer_id));
end $$;

-- ---------------------------------------------------------------------
-- Standing orders (recurring payments)
-- ---------------------------------------------------------------------
create or replace function public.api_standing_create(p_token uuid, p_payee int, p_amount numeric, p_memo text, p_every text) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); v_amt numeric := polo.check_amount(p_amount); o polo.standing;
begin
  if p_every not in ('week','month') then raise exception 'Choose weekly or monthly.'; end if;
  if p_payee = v_id then raise exception 'You cannot pay yourself.'; end if;
  if not exists (select 1 from polo.accounts where id = p_payee and kyc = 'verified' and role <> 'contract') then
    raise exception 'Recipient not found or not verified.';
  end if;
  if (select count(*) from polo.standing where payer_id = v_id and active) >= 10 then
    raise exception 'Demo limit: max. 10 active standing orders.';
  end if;
  insert into polo.standing (payer_id, payee_id, amount, memo, every, next_due)
  values (v_id, p_payee, v_amt, nullif(trim(left(p_memo, 120)), ''), p_every, now()) returning * into o;
  perform polo.op_standing_run(o.id);    -- the first instalment is paid right away
  select * into o from polo.standing where id = o.id;
  return polo.standing_json(o);
end $$;

-- Pay the next instalment now (the demo cannot wait a month).
create or replace function public.api_standing_pay(p_token uuid, p_order int) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth_verified(p_token); o polo.standing;
begin
  select * into o from polo.standing where id = p_order;
  if o.id is null or o.payer_id <> v_id then raise exception 'Standing order not found.'; end if;
  perform polo.op_standing_run(o.id);
  select * into o from polo.standing where id = o.id;
  return polo.standing_json(o);
end $$;

create or replace function public.api_standing_cancel(p_token uuid, p_order int) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token); o polo.standing;
begin
  select * into o from polo.standing where id = p_order for update;
  if o.id is null or v_id not in (o.payer_id) then raise exception 'Standing order not found.'; end if;
  update polo.standing set active = false where id = o.id returning * into o;
  return polo.standing_json(o);
end $$;

-- Execute all instalments of the caller that are due. Called whenever the payer's wallet refreshes.
create or replace function public.api_standing_run_due(p_token uuid) returns int
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token); v_n int := 0; r record;
begin
  for r in select id from polo.standing
            where payer_id = v_id and active and next_due <= now()
            order by next_due limit 12 loop
    begin
      perform polo.op_standing_run(r.id);
      v_n := v_n + 1;
    exception when others then
      null;   -- e.g. not enough PC: the instalment stays due
    end;
  end loop;
  return v_n;
end $$;

create or replace function public.api_standings(p_token uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token);
begin
  return (select coalesce(json_agg(polo.standing_json(o) order by o.active desc, o.id desc), '[]')
            from polo.standing o where v_id in (o.payer_id, o.payee_id));
end $$;

create or replace function public.api_transactions(p_token uuid, p_limit int default 50) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token); v_role text;
begin
  select role into v_role from polo.accounts where id = v_id;
  return (select coalesce(json_agg(polo.tx_json(l) order by l.block desc), '[]') from (
            select * from polo.ledger
             where kind <> 'genesis'
               and (v_role in ('bank','admin') or from_id = v_id or to_id = v_id)
             order by block desc limit least(greatest(p_limit, 1), 500)) l);
end $$;

-- Public block explorer: pseudonymous (wallet addresses only, no names).
create or replace function public.api_explorer(p_limit int default 25) returns json
language sql security definer set search_path = '' as $$
  select coalesce(json_agg(json_build_object(
           'block', l.block, 'tx_hash', l.tx_hash, 'prev_hash', l.prev_hash, 'kind', l.kind,
           'from_wallet', (select wallet from polo.accounts where id = l.from_id),
           'to_wallet',   (select wallet from polo.accounts where id = l.to_id),
           'amount', l.amount, 'fee', l.fee, 'memo_hash', l.memo_hash, 'ts_us', l.ts_us,
           'created_at', l.created_at) order by l.block desc), '[]')
    from (select * from polo.ledger order by block desc limit least(greatest(p_limit, 1), 2000)) l
$$;

-- Public proof of reserves.
create or replace function public.api_stats() returns json
language sql security definer set search_path = '' as $$
  select json_build_object(
    'reserve_usd',  (select usd from polo.reserve),
    'supply_pc',    (select coalesce(sum(pc), 0) from polo.accounts),
    'tx_count',     (select count(*) from polo.ledger where kind <> 'genesis'),
    'volume_pc',    (select coalesce(sum(amount), 0) from polo.ledger where kind in ('transfer','release')),
    'fees_pc',      (select coalesce(sum(fee), 0) from polo.ledger),
    'fees_usd',     (select coalesce(sum(fee), 0) from polo.ledger where kind = 'mint'),
    'minted_pc',    (select coalesce(sum(amount), 0) from polo.ledger where kind = 'mint'),
    'redeemed_pc',  (select coalesce(sum(amount), 0) from polo.ledger where kind = 'redeem'),
    'escrow_pc',    (select pc from polo.accounts where id = polo.contract_id()),
    'held_pc',      (select coalesce(pc, 0) from polo.accounts where id = polo.hold_id()),
    'holds_open',   (select count(*) from polo.holds where status = 'held'),
    'escrows_open', (select count(*) from polo.escrows where status = 'locked'),
    'escrows_done', (select count(*) from polo.escrows where status <> 'locked'),
    'bonuses_open', (select count(*) from polo.bonuses where status = 'locked'),
    'wallets',      (select count(*) from polo.accounts where kyc = 'verified' and role <> 'contract'),
    'fee_rate',     (select fee_rate from polo.config),
    'bank_share',   (select bank_share from polo.config),
    'reserve_yield',(select reserve_yield from polo.config),
    'cash_share',   (select cash_share from polo.config),
    'chain_valid',  (select bool_and(prev_hash = coalesce(lag_hash, repeat('0', 64)))
                       from (select prev_hash, lag(tx_hash) over (order by block) lag_hash
                               from polo.ledger) x)
  )
$$;

-- ---------------------------------------------------------------------
-- Sign-up and KYC review
-- ---------------------------------------------------------------------

-- Open a new account. It starts with KYC 'pending' and is logged in right away.
-- New patrons get a simulated bank account with USD 100,000 to buy PC with.
-- Vets also give licence number, licensing authority, liability insurer and declare their independence.
create or replace function public.api_register(p_username text, p_password text, p_display_name text,
                                               p_role text, p_org text, p_country text,
                                               p_licence_no text default null, p_licence_authority text default null,
                                               p_insurer text default null, p_independent boolean default false) returns json
language plpgsql security definer set search_path = '' as $$
declare v_user text := lower(trim(p_username)); v_name text := trim(p_display_name);
        v_org text := coalesce(nullif(trim(p_org), ''), '—'); v_country text := trim(p_country);
        a polo.accounts; v_token uuid;
begin
  if v_user !~ '^[a-z0-9_]{3,20}$' then
    raise exception 'Username: 3 to 20 characters, only letters, digits and _.';
  end if;
  if length(coalesce(p_password, '')) < 6 then
    raise exception 'Password: at least 6 characters.';
  end if;
  if length(coalesce(v_name, '')) < 2 or length(v_name) > 60 then
    raise exception 'Please enter your full name (max. 60 characters).';
  end if;
  if p_role not in ('patron','pro','breeder','groom','vet') then
    raise exception 'Choose patron, professional player, breeder, groom or veterinarian.';
  end if;
  if p_role = 'vet' then
    if length(coalesce(trim(p_licence_no), '')) < 3 or length(p_licence_no) > 30 then
      raise exception 'Vets: please enter your licence number (3 to 30 characters).';
    end if;
    if length(coalesce(trim(p_licence_authority), '')) < 3 or length(p_licence_authority) > 80 then
      raise exception 'Vets: please name the register or authority that issued your licence.';
    end if;
    if length(coalesce(trim(p_insurer), '')) < 2 or length(p_insurer) > 60 then
      raise exception 'Vets: please name your professional liability insurer.';
    end if;
    if p_independent is not true then
      raise exception 'Vets: please confirm the declaration of independence.';
    end if;
  end if;
  if length(coalesce(v_country, '')) < 2 or length(v_country) > 40 or length(v_org) > 60 then
    raise exception 'Please enter a country (and an organisation of max. 60 characters).';
  end if;
  if exists (select 1 from polo.accounts where username = v_user) then
    raise exception 'This username is taken. Please choose another one.';
  end if;
  if (select count(*) from polo.accounts) >= 200 then
    raise exception 'Demo limit reached. Ask the treasury to reset the demo.';
  end if;
  insert into polo.accounts (username, password_hash, display_name, role, org, country, wallet, usd, pc, kyc,
                             licence_no, licence_authority, insurer, independence_declared_at)
  values (v_user, extensions.crypt(p_password, extensions.gen_salt('bf')), v_name, p_role, v_org, v_country,
          polo.wallet_of(v_user || ':' || gen_random_uuid()::text),
          case when p_role = 'patron' then 100000 else 0 end, 0, 'pending',
          case when p_role = 'vet' then trim(p_licence_no) end, case when p_role = 'vet' then trim(p_licence_authority) end,
          case when p_role = 'vet' then trim(p_insurer) end, case when p_role = 'vet' then now() end)
  returning * into a;
  insert into polo.sessions (account_id) values (a.id) returning token into v_token;
  return json_build_object('token', v_token, 'account', polo.account_json(a));
end $$;

-- Who may review whom: the treasury reviews everyone, the payout partner reviews applicants from Argentina.
-- Vets are reviewed by the treasury only: their licence check is the issuer's responsibility.
create function polo.can_review(p_reviewer polo.accounts, p_applicant polo.accounts) returns boolean
language sql stable set search_path = '' as $$
  select p_applicant.role not in ('bank','admin','organizer','contract')
     and (p_reviewer.role = 'admin'
          or (p_reviewer.role = 'bank' and p_applicant.country = 'Argentina' and p_applicant.role <> 'vet'))
$$;

-- Open applications plus the latest decisions, for treasury and payout partner.
create or replace function public.api_kyc_queue(p_token uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare r polo.accounts;
begin
  select * into r from polo.accounts where id = polo.auth(p_token);
  if r.role not in ('admin','bank') then
    raise exception 'Only the treasury and the payout partner review KYC applications.';
  end if;
  return (select coalesce(json_agg(json_build_object(
            'id', a.id, 'username', a.username, 'display_name', a.display_name, 'role', a.role,
            'org', a.org, 'country', a.country, 'wallet', a.wallet, 'kyc', a.kyc,
            'created_at', a.created_at, 'kyc_at', a.kyc_at,
            'licence_no', a.licence_no, 'licence_authority', a.licence_authority, 'insurer', a.insurer,
            'independence_declared_at', a.independence_declared_at,
            'kyc_by_name', (select display_name from polo.accounts where id = a.kyc_by))
          order by (a.kyc = 'pending') desc, coalesce(a.kyc_at, a.created_at) desc), '[]')
          from (select * from polo.accounts a
                 where polo.can_review(r, a)
                   and (a.kyc = 'pending' or a.kyc_by is not null)
                 order by (a.kyc = 'pending') desc, coalesce(a.kyc_at, a.created_at) desc
                 limit 50) a);
end $$;

-- Verify or reject a pending applicant.
create or replace function public.api_kyc_decide(p_token uuid, p_account int, p_approve boolean) returns json
language plpgsql security definer set search_path = '' as $$
declare r polo.accounts; a polo.accounts;
begin
  select * into r from polo.accounts where id = polo.auth(p_token);
  select * into a from polo.accounts where id = p_account for update;
  if a.id is null then raise exception 'Applicant not found.'; end if;
  if not polo.can_review(r, a) then
    raise exception 'You may not review this applicant. The payout partner reviews applicants from Argentina, the treasury reviews everyone and alone checks vets.';
  end if;
  if a.kyc <> 'pending' then
    raise exception '% has already been %.', a.display_name, a.kyc;
  end if;
  update polo.accounts
     set kyc = case when p_approve then 'verified' else 'rejected' end, kyc_by = r.id, kyc_at = now()
   where id = a.id returning * into a;
  return polo.account_json(a);
end $$;

-- ---------------------------------------------------------------------
-- Transaction monitoring (held payments) and frozen wallets
-- ---------------------------------------------------------------------
create function polo.hold_json(h polo.holds, p_staff boolean) returns json
language sql stable set search_path = '' as $$
  select json_build_object(
    'id', h.id, 'amount', h.amount, 'memo', h.memo, 'status', h.status,
    'from_id', h.from_id, 'to_id', h.to_id,
    'from_name', (select display_name from polo.accounts where id = h.from_id),
    'to_name',   (select display_name from polo.accounts where id = h.to_id),
    'rule',   case when p_staff then h.rule end,          -- reasons only for reviewers (no tipping-off)
    'reason', case when p_staff then h.reason end,
    'sender_frozen', h.sender_frozen,
    'from_frozen', (select frozen_at is not null from polo.accounts where id = h.from_id),
    'from_since',  (select coalesce(kyc_at, created_at) from polo.accounts where id = h.from_id),
    'from_payments', (select count(*) from polo.ledger where kind = 'transfer' and from_id = h.from_id),
    'created_at', h.created_at, 'decided_at', h.decided_at,
    'decided_by_name', (select display_name from polo.accounts where id = h.decided_by),
    'lock_hash',   (select tx_hash from polo.ledger where block = h.lock_block),
    'settle_hash', (select tx_hash from polo.ledger where block = h.settle_block))
$$;

-- Reviewers (payout partner, treasury) see all held payments, the sender sees their own (without the reason).
create or replace function public.api_holds(p_token uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token); v_staff boolean := polo.role_of(v_id) in ('admin','bank');
begin
  return (select coalesce(json_agg(polo.hold_json(h, v_staff) order by (h.status = 'held') desc, h.id desc), '[]')
            from (select * from polo.holds h where v_staff or h.from_id = v_id
                   order by (h.status = 'held') desc, h.id desc limit 50) h);
end $$;

-- Release or return a held payment. The treasury can also freeze the sender in the same step.
create or replace function public.api_hold_decide(p_token uuid, p_hold int, p_release boolean, p_freeze boolean default false) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token); v_role text := polo.role_of(v_id); h polo.holds;
begin
  if v_role not in ('admin','bank') then raise exception 'Only the payout partner and the treasury review held payments.'; end if;
  if p_freeze and v_role <> 'admin' then raise exception 'Only the treasury can freeze a wallet.'; end if;
  if p_freeze and p_release then raise exception 'A payment cannot be released while freezing its sender.'; end if;
  h := polo.op_hold_decide(p_hold, v_id, p_release);
  if p_freeze then
    perform polo.op_freeze(h.from_id, v_id, 'Held payment #' || h.id || ': ' || h.reason);
    update polo.holds set sender_frozen = true where id = h.id returning * into h;
  end if;
  return polo.hold_json(h, true);
end $$;

create or replace function public.api_freeze(p_token uuid, p_account int, p_reason text) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token);
begin
  if polo.role_of(v_id) <> 'admin' then raise exception 'Only the treasury can freeze a wallet.'; end if;
  return polo.account_json(polo.op_freeze(p_account, v_id, p_reason));
end $$;

create or replace function public.api_unfreeze(p_token uuid, p_account int) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token); a polo.accounts;
begin
  if polo.role_of(v_id) <> 'admin' then raise exception 'Only the treasury can lift a freeze.'; end if;
  update polo.accounts set frozen_at = null, frozen_by = null, frozen_reason = null
   where id = p_account and frozen_at is not null returning * into a;
  if a.id is null then raise exception 'This wallet is not frozen.'; end if;
  return polo.account_json(a);
end $$;

-- Frozen wallets with the internal reason, for the payout partner and the treasury.
create or replace function public.api_frozen(p_token uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare v_id int := polo.auth(p_token);
begin
  if polo.role_of(v_id) not in ('admin','bank') then raise exception 'Only the payout partner and the treasury see frozen wallets.'; end if;
  return (select coalesce(json_agg(json_build_object('id', a.id, 'display_name', a.display_name, 'role', a.role,
            'country', a.country, 'pc', a.pc, 'frozen_at', a.frozen_at, 'frozen_reason', a.frozen_reason,
            'frozen_by_name', (select display_name from polo.accounts where id = a.frozen_by)) order by a.frozen_at desc), '[]')
            from polo.accounts a where a.frozen_at is not null);
end $$;

-- Admin only: reset the demo to its initial state.
create or replace function public.api_reset(p_token uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare v_role text;
begin
  select role into v_role from polo.accounts where id = polo.auth(p_token);
  if v_role <> 'admin' then raise exception 'Only the treasury admin can reset the demo.'; end if;
  perform polo.seed();
end $$;

-- Keep-alive endpoint (used by the GitHub Action so the free project never pauses).
create or replace function public.api_ping() returns text
language sql security definer set search_path = '' as $$
  select 'ok ' || (select count(*) from polo.ledger)::text
$$;

-- ---------------------------------------------------------------------
-- Permissions: website (anon) may only execute the api_* functions.
-- ---------------------------------------------------------------------
revoke all on all functions in schema polo from public;
do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p
           join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'api\_%' loop
    execute format('revoke all on function %s from public', f);
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('grant execute on function %s to anon, authenticated', f);
    end if;
  end loop;
end $$;

select polo.seed();
notify pgrst, 'reload schema';
