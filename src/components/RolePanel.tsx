import { useState } from 'react';
import { Link } from 'react-router-dom';
import { api } from '../api';
import { toast } from './Toast';
import { money, money0, SWIFT, wireCost } from '../format';
import { useSession } from '../session';
import { useWallet } from '../wallet';
import { useT } from '../i18n';

/** Key figures for the logged-in role, next to the to-do list on the overview. */
export default function RolePanel() {
  const { account } = useWallet();
  switch (account.role) {
    case 'patron': return <Patron />;
    case 'pro':
    case 'breeder':
    case 'groom': return <Receiver />;
    case 'vet': return <Vet />;
    case 'organizer': return <Organizer />;
    case 'bank': return <Bank />;
    case 'admin': return <Treasury />;
    default: return null;
  }
}

function Figures({ items }: { items: [string, string, string?][] }) {
  return (
    <dl className="figures">
      {items.map(([k, v, note]) => (
        <div key={k}><dt>{k}</dt><dd>{v}</dd>{note && <span className="fig-note">{note}</span>}</div>
      ))}
    </dl>
  );
}

function Patron() {
  const { account, txs } = useWallet();
  const { t } = useT();
  const sent = txs.filter((t) => (t.kind === 'transfer' || t.kind === 'lock') && t.from_id === account.id);
  const vol = sent.reduce((s, t) => s + t.amount, 0);
  const fees = txs.filter((t) => t.kind === 'mint' && t.to_id === account.id).reduce((s, t) => s + t.fee, 0);
  const saved = sent.reduce((s, t) => s + t.amount * wireCost(t.amount), 0) - fees;
  return (
    <section className="panel role">
      <h2>{t('Your season so far')}</h2>
      <Figures items={[
        [t('Payments sent'), String(sent.length)],
        [t('Volume paid'), `PC ${money0(vol)}`],
        [t('Fees paid (1.5% on purchases)'), `USD ${money(fees)}`],
        [t('Saved vs. bank wire'), `USD ${money0(Math.max(0, saved))}`, t('Bank wire from a franc, euro or pound account, midpoint of the range in the seminar paper (3.4–6.6%)')],
      ]} />
    </section>
  );
}

function Receiver() {
  const { account, txs } = useWallet();
  const { t } = useT();
  const got = txs.filter((t) => (t.kind === 'transfer' || t.kind === 'release') && t.to_id === account.id);
  const title = account.role === 'pro' ? 'Your earnings' : account.role === 'groom' ? 'Your wages' : 'Your sales';
  const vol = got.reduce((s, t) => s + t.amount, 0);
  const out = txs.filter((t) => t.kind === 'redeem' && t.from_id === account.id).reduce((s, t) => s + t.amount, 0);
  return (
    <section className="panel role">
      <h2>{t(title)}</h2>
      <Figures items={[
        [t('Payments received'), String(got.length)],
        [t('Received in total'), `PC ${money0(vol)}`, t('Receiving is always free')],
        [t('Cashed out in USD'), `USD ${money0(out)}`],
        [t('Wire days avoided'), got.length ? `${got.length * SWIFT.daysLow}–${got.length * SWIFT.daysHigh}` : '0', t('Compared with receiving each payment by bank wire')],
      ]} />
    </section>
  );
}

function Vet() {
  const { account, escrows } = useWallet();
  const { t } = useT();
  const mine = escrows.filter((e) => e.vet_id === account.id);
  return (
    <section className="panel role">
      <h2>{t('Examinations')}</h2>
      <Figures items={[
        [t('Waiting for you'), String(mine.filter((e) => e.status === 'locked' && e.accepted_at).length)],
        [t('Reported'), String(mine.filter((e) => e.vet_passed !== null).length),
          t('{p} passed, {f} failed', { p: mine.filter((e) => e.vet_passed === true).length, f: mine.filter((e) => e.vet_passed === false).length })],
        [t('Missed deadlines'), String(mine.filter((e) => e.refund_reason === 'expired' && e.accepted_at).length), t('No report within 14 days')],
      ]} />
      <p className="hint">{t('Your report is the trigger of the smart contract: “passed” pays the seller, “failed” refunds the buyer. These figures are your public track record: buyers and sellers see them when they choose or accept a vet.')} <Link to="/app/escrow">{t('Open escrows')}</Link></p>
    </section>
  );
}

function Organizer() {
  const { account, bonuses } = useWallet();
  const mine = bonuses.filter((b) => b.organizer_id === account.id);
  return (
    <section className="panel role">
      <h2>Match results</h2>
      <Figures items={[
        ['Waiting for a result', String(mine.filter((b) => b.status === 'locked').length)],
        ['Results recorded', String(mine.filter((b) => b.status !== 'locked').length)],
        ['Bonuses secured', `PC ${money0(mine.reduce((s, b) => s + b.amount, 0))}`, 'Win bonuses tied to your matches'],
      ]} />
      <p className="hint">Your result is the trigger of the smart contract: “won” pays the player, “lost” refunds the patron. <Link to="/app/escrow?type=bonus">Open win bonuses</Link></p>
    </section>
  );
}

function Bank() {
  const { account, txs, stats } = useWallet();
  const { t } = useT();
  const red = txs.filter((t) => t.kind === 'redeem');
  const vol = red.reduce((s, t) => s + t.amount, 0);
  const share = stats?.bank_share ?? 1 / 3;
  const rate = stats?.fee_rate ?? 0.015;
  return (
    <section className="panel role">
      <h2>{t('Payout partner desk')}</h2>
      <Figures items={[
        [t('Cash-outs processed'), String(red.length)],
        [t('USD paid out'), `USD ${money0(vol)}`],
        [t('Fee income'), `USD ${money(account.usd)}`, t('{s}% of every purchase, from the {f}% purchase fee', { s: +(share * rate * 100).toFixed(2), f: +(rate * 100).toFixed(2) })],
        [t('Transactions on the network'), String(txs.length)],
      ]} />
      <p className="hint">{t('As the payout partner you see every transaction for AML monitoring and review KYC applications from Argentina.')}</p>
    </section>
  );
}

function Treasury() {
  const { token, account, stats } = useWallet();
  const { logout } = useSession();
  const [busy, setBusy] = useState(false);
  const [confirm, setConfirm] = useState(false);
  if (!stats) return <section className="panel role"><h2>Reserve</h2><p className="muted">Loading…</p></section>;
  const backing = stats.supply_pc ? stats.reserve_usd / stats.supply_pc : 1;
  const tbills = stats.reserve_usd * (1 - stats.cash_share);
  const interest = tbills * stats.reserve_yield;

  async function reset() {
    setBusy(true);
    try {
      await api.reset(token);
      toast.ok('Demo reset', 'All balances and transactions are back to the start. Log in again to continue.');
      logout('/login');
    } catch (e) {
      toast.error('Reset failed', (e as Error).message);
    } finally { setBusy(false); }
  }

  return (
    <section className="panel role">
      <h2>Reserve and revenue</h2>
      <Figures items={[
        ['Backing', `${Math.round(backing * 100)}%`, `USD ${money0(stats.reserve_usd)} reserve for PC ${money0(stats.supply_pc)}`],
        ['Fee revenue (treasury share)', `USD ${money(account.usd)}`],
        ['Interest on reserve', `USD ${money0(interest)} p.a.`, `${Math.round((1 - stats.cash_share) * 100)}% in T-bills at ${(stats.reserve_yield * 100).toFixed(1)}%`],
        ['Ledger integrity', stats.chain_valid ? 'Hash chain intact' : 'Chain broken'],
      ]} />
      <p className="hint"><Link to="/transparency">Public proof of reserves</Link></p>
      <div className="reset">
        {!confirm ? (
          <button className="btn btn-ghost btn-small" onClick={() => setConfirm(true)}>Reset demo</button>
        ) : (
          <div className="reset-confirm">
            <span>Delete all transactions and restore starting balances?</span>
            <button className="btn btn-danger btn-small" onClick={reset} disabled={busy}>{busy ? 'Resetting…' : 'Reset demo'}</button>
            <button className="btn btn-ghost btn-small" onClick={() => setConfirm(false)}>Cancel</button>
          </div>
        )}
      </div>
    </section>
  );
}
