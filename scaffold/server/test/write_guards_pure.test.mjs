/**
 * Write-path guards, pure (no database): a scripted pg pool answers each query, so what is checked is which
 * statements a function sends, in which order, and what it answers. The locks themselves only mean something in a
 * real Postgres; these cases prove that they are asked for, and before what.
 */
import { DateTime } from 'luxon';
import { registerRoutes } from '../routes.mjs';
import { MissBudget } from '../rate_limit.mjs';
import { createShutdown } from '../shutdown.mjs';
import { persistCapturedMessage, sweepOrphanedUpload, proposeExpense, recordDose, setMedicalRecord,
         setHouseRules, setLearnSettings, recoverAccount, certifiedExportBundleFor }
  from '../../packages/db/src/pool.mjs';
import { runDeliverSweep, runExpiryDigestJob, runOrphanMediaSweep } from '../../tools/scheduler.mjs';

let pass = 0, fail = 0; const rows = [];
const check = (g, n, a, e) => { const ok = String(a) === String(e); ok ? pass++ : fail++;
  rows.push({ g, n, ok, a: String(a), e: String(e) }); };
const keepAlive = setInterval(() => {}, 1000);

const id = (n) => `${String(n).repeat(8)}-${String(n).repeat(4)}-4${String(n).repeat(3)}-8${String(n).repeat(3)}-${String(n).repeat(12)}`;
const DAD = id(1), MOM = id(2), KID = id(3), DEVICE = id(4), STRANGER = id(5);

/** `answer(sql, params)` returns rows (or nothing). `log` holds every statement, whitespace collapsed. */
function fakePool(answer) {
  const log = [];
  const query = async (s, p) => {
    const sql = (typeof s === 'string' ? s : s.text).replace(/\s+/g, ' ').trim();
    log.push({ sql, p });
    const r = answer(sql, p) ?? [];
    return { rows: r, rowCount: r.length };
  };
  return { log, query, connect: async () => ({ query, release() {}, on() {}, off() {}, removeListener() {} }) };
}
const at = (pool, re) => pool.log.findIndex((x) => re.test(x.sql));
const settle = async (p) => { try { return await p; } catch (e) { return { threw: String(e?.message ?? e) }; } };

// ---- A · an observer-only guardian reads and never writes (MASTERFILE 17.3) -------
{
  const g = 'A observer';
  // The devices of KID's family. The lookup is answered the way Postgres would, from the conditions it really sends.
  const devices = { [id(6)]: { role: 'guardian', target: DAD }, [id(7)]: { role: 'guardian', target: MOM },
    [DEVICE]: { role: 'child', target: KID } };
  const lockedDevice = (sql, p) => {
    const d = devices[p[0]];
    if (!d) return [];
    const own = /role = 'guardian' AND target_id = \$3/.test(sql) && p[2];
    return own && !(d.role === 'guardian' && d.target === p[2]) ? [] : [{ id: p[0], revoked_at: null }];
  };
  for (const observer of [false, true]) {
    const pool = fakePool((sql, p) => (/FROM paired_device .*FOR UPDATE/.test(sql) ? lockedDevice(sql, p)
      : /lower\(g\.valid\)/.test(sql)
      ? [{ child_id: KID, user_id: DAD, role: 'guardian', scope: {}, observer_only: observer, restricted: false,
           valid_from: null, valid_to: null, expires_at: null, closed_at: null }] : []));
    const routes = [];
    registerRoutes({ register: (r) => routes.push(r) }, pool, {}, {});
    const call = async (method, path, params = {}) => {
      const r = routes.find((x) => x.method === method && x.path === path);
      const out = await settle(r.handler({ principal: { roleName: 'guardian', userId: DAD }, childId: KID,
        params, body: {}, headers: {}, query: {} }));
      return out.body?.error ?? out.status ?? out.threw;
    };
    const pair = await call('POST', '/v1/children/:childId/device-pairing-codes');
    const revoke = async (deviceId) => {
      const before = pool.log.length;
      const out = await call('POST', '/v1/children/:childId/paired-devices/:deviceId/revoke', { deviceId });
      const writes = pool.log.slice(before).filter((x) => /^UPDATE paired_device SET revoked_at/.test(x.sql) && x.p[0] === deviceId);
      return `${out}/${writes.length}`;
    };
    const own = await revoke(id(6)), others = await revoke(id(7)), childs = await revoke(DEVICE), none = await revoke(id(8));
    const list = await call('GET', '/v1/children/:childId/paired-devices');
    const who = observer ? 'an observer' : 'a full guardian';
    check(g, `${who}: creating a pairing code is ${observer ? 'refused' : 'past the guardian check'}`,
      pair === 'not_a_guardian_of_child', observer);
    const refused = 'not_a_guardian_of_child/0';
    check(g, `${who}: their own lost phone is revoked`, own, '200/1');
    check(g, `${who}: another guardian's device is ${observer ? 'refused' : 'revoked'}`, others, observer ? refused : '200/1');
    check(g, `${who}: the child's device is ${observer ? 'refused' : 'revoked'}`, childs, observer ? refused : '200/1');
    check(g, `${who}: a device that is not in the family is ${observer ? 'refused the same way' : 'not found'}`,
      none, observer ? refused : 'not_found/0');
    check(g, `${who}: the list of devices is a read and stays open`, list, 200);
  }
}

// ---- B · attaching an upload to a message -----------------------------------------
{
  const g = 'B upload claim';
  const capture = {
    artifact: { childId: KID, authorId: DAD, authorChildId: null, kind: 'video_msg', storageKey: `children/${KID}/a`,
      durationMs: 1000, captionKey: null, preserved: false, capturedAt: '2026-11-15T12:00:00.000Z',
      capturedTz: 'UTC', expiresAt: '2027-02-15T12:00:00.000Z' },
    intent: { childId: KID, senderId: DAD, senderChildId: null, payloadKind: 'video_msg', policy: 'at_daypart',
      targetInstant: null, targetLocalDate: null, targetDaypart: 'bedtime', batchId: null, batchSeq: null,
      scheduledAt: '2026-11-16T01:30:00.000Z', materializedTz: 'UTC', state: 'pending',
      expiresAt: '2027-02-15T12:00:00.000Z' },
  };
  const world = ({ upload = true, used = null, tz = 'UTC' } = {}) => fakePool((sql) => {
    if (/FROM media_upload/.test(sql)) return upload ? [{ '?column?': 1 }] : [];
    if (/FROM media_artifact m LEFT JOIN/.test(sql)) return used ? [used] : [];
    if (/SELECT home_tz FROM child/.test(sql)) return [{ home_tz: tz }];
    if (/INSERT INTO media_artifact/.test(sql)) return [{ id: 'new-artifact' }];
    if (/INSERT INTO delivery_intent/.test(sql)) return [{ id: 'new-intent', state: 'ready' }];
    return [];
  });
  const inserts = (p) => p.log.filter((x) => /^INSERT/.test(x.sql)).length;

  const swept = world({ upload: false });
  check(g, 'an upload the sweep already deleted is refused', (await persistCapturedMessage(swept, capture, { claimUpload: true })).error, 'storage_key_unknown');
  check(g, '...and nothing is inserted', inserts(swept), 0);

  const other = world({ used: { artifact_id: 'a1', intent_id: 'i1', batch_id: null, state: 'ready', same: false } });
  check(g, 'a key behind a DIFFERENT message is refused', (await persistCapturedMessage(other, capture, { claimUpload: true })).error, 'storage_key_in_use');
  check(g, '...and nothing is inserted', inserts(other), 0);

  const again = world({ used: { artifact_id: 'a1', intent_id: 'i1', batch_id: null, state: 'delivered', same: true } });
  const r = await persistCapturedMessage(again, capture, { claimUpload: true });
  check(g, 'the same send repeated answers with the message it already made', `${r.artifactId}/${r.intentId}/${r.state}`, 'a1/i1/delivered');
  check(g, '...and does not make a second one', inserts(again), 0);

  const fresh = world();
  await persistCapturedMessage(fresh, capture, { claimUpload: true });
  check(g, 'a first send locks the upload row before it inserts',
    at(fresh, /FROM media_upload .* FOR UPDATE/) >= 0 && at(fresh, /FROM media_upload .* FOR UPDATE/) < at(fresh, /^INSERT INTO media_artifact/), true);

  // the schedule moved between resolving the instant and storing it
  const base = world();
  await persistCapturedMessage(base, capture, { ctx: { stale: true } });
  const row = base.log.find((x) => /^INSERT INTO delivery_intent/.test(x.sql));
  check(g, 'an instant from an outdated schedule is not stored', row.p.includes('2026-11-16T01:30:00.000Z'), false);
  check(g, '...the row waits as pending', row.p.includes('pending') || /'pending'/.test(row.sql), true);
  check(g, 'and the schedule is re-read under the schedule lock',
    at(base, /day_part:/) >= 0 && at(base, /day_part:/) < at(base, /SELECT home_tz FROM child/), true);
}

// ---- C · the orphan sweep re-checks under the lock --------------------------------
{
  const g = 'C orphan sweep';
  const run = async (upload, used) => {
    const pool = fakePool((sql) => (/FROM media_upload .*FOR UPDATE/.test(sql) ? (upload ? [{}] : [])
      : /FROM media_artifact WHERE storage_key/.test(sql) ? (used ? [{}] : []) : []));
    let deleted = 0;
    const out = await sweepOrphanedUpload(pool, 'k', async () => { deleted++; return true; });
    return `${out}/${deleted}`;
  };
  check(g, 'an upload nobody used is deleted', await run(true, false), 'deleted/1');
  check(g, 'one a message took meanwhile keeps its blob', await run(true, true), 'claimed/0');
  check(g, 'one another sweep removed is left alone', await run(false, false), 'claimed/0');
  const pool = fakePool((sql) => (/FOR UPDATE/.test(sql) ? [{}] : []));
  check(g, 'a blob that cannot be deleted keeps its row for the next sweep',
    (await settle(sweepOrphanedUpload(pool, 'k', async () => { throw new Error('disk'); }))).threw === 'disk'
      && at(pool, /^DELETE/) === -1, true);
  void runOrphanMediaSweep; // its loop is covered by scheduler.test.mjs against a real database
}

// ---- D · one writer at a time -----------------------------------------------------
{
  const g = 'D locks';
  const first = (pool, lock, then) => { const a = at(pool, lock), b = at(pool, then); return a >= 0 && b >= 0 && a < b; };
  const med = fakePool(() => []);
  await settle(setMedicalRecord(med, 'guardian', DAD, KID, {}, 0));
  check(g, 'the medical card is locked before its version is read, even when there is no card yet',
    first(med, /pg_advisory_xact_lock\(hashtext\('medical_record:/, /FROM medical_record/), true);
  const rules = fakePool(() => []);
  await settle(setHouseRules(rules, DAD, KID, []));
  check(g, 'saving house rules locks the settings before reading them', first(rules, /learn_settings:/, /FROM guardian_learn_settings/), true);
  const sets = fakePool(() => []);
  await settle(setLearnSettings(sets, DAD, { rulesList: false }));
  check(g, 'and so does changing the settings', first(sets, /learn_settings:/, /FROM guardian_learn_settings/), true);
  const rec = fakePool((sql) => (/SELECT user_id FROM account_recovery_code/.test(sql) ? [{ user_id: DAD }]
    : /FROM app_user/.test(sql) ? [{ id: DAD }] : []));
  const out = await recoverAccount(rec, { token: 'x', pin: '0000', deviceLabel: 'p', now: new Date() });
  check(g, 'recovery locks the account, then the code (the order issuing a code uses)',
    first(rec, /FROM app_user .*FOR UPDATE/, /FROM account_recovery_code .*FOR UPDATE/), true);
  check(g, 'and an unusable code is still the one plain refusal', out.reason, 'invalid_recovery');
}

// ---- E · doses, expenses, the export's roster ---------------------------------------
{
  const g = 'E records';
  for (const [gap, want] of [[36, 36], [6, 24], [null, 24]]) {
    const pool = fakePool((sql) => (/FROM medication WHERE/.test(sql)
      ? [{ slots: ['08:00'], is_prn: true, min_gap_hours: gap, max_doses_per_24h: null }] : []));
    await settle(recordDose(pool, 'guardian', DAD, KID, id(6), '2026-11-15', '08:00', 'given', new Date('2026-11-15T14:00:00Z')));
    check(g, `a minimum gap of ${gap} h looks back ${want} h`, pool.log.find((x) => /FROM medication_dose d/.test(x.sql))?.p[3], want);
  }
  const money = fakePool((sql) => (/FROM effective_guardianship/.test(sql) ? [{ id: DAD }, { id: MOM }] : []));
  await settle(proposeExpense(money, 'guardian', DAD, KID, { description: 'shoes', amountCents: 5000, category: 'clothing',
    incurredOn: '2026-11-15', payerSharePercent: 50, participants: [{ userId: DAD, bp: 7000 }, { userId: MOM, bp: 3000 }] }));
  check(g, 'an explicit 70/30 split is stored as 70 in the older field too',
    money.log.find((x) => /^INSERT INTO expense/.test(x.sql)).p.includes('{"payerSharePercent":70}'), true);

  const edge = { child_id: KID, user_id: DAD, role: 'guardian', scope: {}, observer_only: false, restricted: false,
    valid_from: '2020-01-01T00:00:00Z', valid_to: null, expires_at: null, closed_at: null, ladder_step: null };
  const exp = fakePool((sql) => (/FROM guardianship g/.test(sql) && /lower\(g\.valid\)/.test(sql) ? [edge]
    : /court_tier/.test(sql) ? [{ court_tier: true }] : /INSERT INTO export_record/.test(sql) ? [{ id: 'x' }]
    : /FROM expense /.test(sql) || /FROM expense$/.test(sql) ? [{ j: { description: `see ${STRANGER}`, paid_by: DAD, split_bp: { [MOM]: 5000 } },
        description: `see ${STRANGER}`, paid_by: DAD, split_bp: { [MOM]: 5000 } }] : []));
  const b = await settle(certifiedExportBundleFor(exp, DAD, KID, new Date('2026-06-02T00:00:00Z')));
  const asked = JSON.stringify(exp.log.filter((x) => /FROM app_user/.test(x.sql)).map((x) => x.p));
  check(g, 'the export was built', b.ok, true);
  check(g, 'an id typed into an expense description does not pull that person into the roster', asked.includes(STRANGER), false);
  check(g, 'the payer and the person the split names are in it', asked.includes(DAD) && asked.includes(MOM), true);
}

// ---- F · miss budget: counted before the lookup --------------------------------------
{
  const g = 'F miss budget';
  let clock = 0;
  const b = new MissBudget({ limit: 3, windowMs: 1000, now: () => clock });
  const burst = Array.from({ length: 10 }, () => b.take());
  check(g, 'ten attempts at once: only the limit gets through', burst.filter((x) => !x.blocked).length, 3);
  burst.forEach((x) => x.refund());
  check(g, 'attempts that were not misses are given back (a blocked one gives nothing back)', b.misses, 0);
  const old = b.take(); clock = 1500; b.take(); old.refund();
  check(g, 'a refund from an earlier window does not touch this one', b.misses, 1);
}

// ---- G · shutdown: one deadline for all of it ----------------------------------------
{
  const never = () => new Promise(() => {});
  const sd = createShutdown({ server: { close() {}, closeIdleConnections() {}, closeAllConnections() {} },
    pool: { end: async () => {} }, stopTimers: [never, never], deadlineMs: 1000, log: () => {} });
  const t0 = Date.now(); await sd('test');
  check('G shutdown', 'a hanging connection and two hanging stoppers share one deadline', Date.now() - t0 < 1900, true);
}

// ---- H · scheduler ----------------------------------------------------------------
{
  const g = 'H scheduler';
  const now = DateTime.fromISO('2026-11-15T12:00:00.000Z', { zone: 'utc' });
  const pool = fakePool(() => []);
  await runDeliverSweep(pool, { now });
  const reset = at(pool, /SET state = 'pending'.*WHERE state = 'ready' AND scheduled_at </);
  check(g, 'messages overdue past the grace are sent back to the engine, before anything is claimed',
    reset >= 0 && reset < at(pool, /claim_due_intents/), true);
  check(g, 'the grace is the engine\'s own two hours', pool.log[reset]?.p[0], '2026-11-15T10:00:00.000Z');
  check(g, 'a child who has died is left out', /deceased_at IS NOT NULL/.test(pool.log[reset]?.sql), true);

  const all = Array.from({ length: 5 }, (_, i) => ({ id: `a${i}`, child_id: KID, kind: 'photo', captured_at: '2026-11-01T00:00:00.000Z',
    preserved: false, expires_at: `2026-11-2${i}T00:00:00.000Z` }));
  const digest = fakePool((sql, p) => {
    if (!/FROM media_artifact WHERE NOT preserved/.test(sql)) return [];
    const from = p[4] ? all.findIndex((x) => x.id === p[4]) + 1 : 0;
    return all.slice(from, from + p[2]);
  });
  await settle(runExpiryDigestJob(digest, { now: new Date('2026-11-15T12:00:00Z'), batchLimit: 2 }));
  check(g, 'the expiry digest reads every page, not only the first',
    digest.log.filter((x) => /FROM media_artifact WHERE NOT preserved/.test(x.sql)).length, 3);
}

let g = '';
for (const r of rows) { if (r.g !== g) { g = r.g; console.log(`\n${g}`); }
  console.log(`  ${r.ok ? 'PASS' : 'FAIL'}  ${r.n}` + (r.ok ? '' : `\n         expected ${r.e}, got ${r.a}`)); }
console.log(`\n${'-'.repeat(56)}\n${pass} passed, ${fail} failed\n`);
clearInterval(keepAlive);
process.exit(fail === 0 ? 0 : 1);
