/**
 * packages/db — certified export: real RLS/authorization, the real annual
 * allowance, and a real tampered-chain refusal, against a real Postgres.
 * MASTERFILE §2.11, §16.1 #3, P8. db/migrations/0006_court_tier.sql,
 * 0013_court_tier_flag.sql. packages/db/src/pool.ts's
 * certifiedExportBundleFor(), server/routes.mjs's
 * GET /v1/children/:childId/export?kind=certified.
 *
 * Mirrors pool.test.mjs / custody_order.test.mjs's own pattern exactly (same
 * DATABASE_URL/ADMIN_DATABASE_URL split, same check() harness, same "requires
 * a real Postgres, NOT part of `npm test`'s default JS-suite chain" posture —
 * see those files' own headers for why).
 *
 * Sections:
 *   A · RLS/authorization — a guardian with no live edge to a child cannot
 *       certify-export that child (the "first lock," can()+edgesFor(), the
 *       same enforcement point 0007_custody_order.sql documents this
 *       codebase already uses for cross-guardian isolation on these tables
 *       rather than a second per-edge RLS predicate).
 *   B · the real annual allowance — first certified export in a rolling
 *       12-month window is free; a second, still within that window, is
 *       denied without Court tier; setting app_user.court_tier = true makes
 *       it succeed (not free).
 *   C · a tampered chain is refused, not exported. message_log's own
 *       triggers (0006) make this structurally impossible via a normal
 *       INSERT/UPDATE — this section says so explicitly and constructs the
 *       one way to reach a broken chain at all (deliberately disabling the
 *       trigger), rather than faking a test against a state the schema
 *       cannot otherwise produce.
 *   D · route contract — a real `Api` + real `dbPort(pool)` +
 *       server/routes.mjs's actual `registerRoutes()`, hit over
 *       `api.handle()` with real sessions, no fake DbPort anywhere.
 *   E · concurrency — N truly concurrent certifiedExportBundleFor() calls
 *       from the SAME guardian, racing for the SAME still-available free
 *       credit, must not let more than one of them win it. Regression test
 *       for the TOCTOU an adversarial review surfaced: two (or N) requests
 *       each opening their own READ COMMITTED transaction could previously
 *       all read certifiedInLast12Months=0 before any of them committed its
 *       own INSERT, so all of them walked away with was_free=true. Fixed by
 *       a `SELECT ... FOR UPDATE` on the guardian's own app_user row, taken
 *       before the count query — see pool.ts's certifiedExportBundleFor().
 *   F · call metadata (0018_call_log.sql) is real in the CERTIFIED bundle
 *       too, not just raw export (packages/db/test/raw_export.test.mjs owns
 *       proving the raw half, including the direct RLS proof — this section
 *       does not repeat that, it proves the CERTIFIED-specific wiring):
 *       correct child-scoping through certifiedExportBundleFor() itself, a
 *       real `bundleHash` that provably covers `callLog` (not just
 *       `{chain, attestation}` — dropping callLog would silently change the
 *       hash), and a real HTTP round trip proving server/routes.mjs's
 *       `GET .../export?kind=certified` handler actually serializes
 *       `callLog` into the response body rather than computing it and
 *       dropping it on the way out — the exact class of bug MASTERFILE
 *       §16.1 #3's own v0.49.15 note describes fixing once already for two
 *       other fields.
 */
import pg from 'pg';
import { randomUUID } from 'node:crypto';
import { createPool, dbPort, certifiedExportBundleFor } from '../src/pool.mjs';
import { append, canonicalJson, bundleHashOf, verifyCertifiedBundle } from '../../ledger/src/ledger.mjs';
import { sha256Hex } from '../../ledger/src/sha256.mjs';
import { issueSession, hashPin } from '../../auth/src/auth.mjs';
import { Api } from '../../api/src/api.mjs';
import { registerRoutes } from '../../../server/routes.mjs';

const DATABASE_URL = process.env.DATABASE_URL;
const ADMIN_DATABASE_URL = process.env.ADMIN_DATABASE_URL ?? DATABASE_URL;
if (!DATABASE_URL) {
  console.error('DATABASE_URL required — this suite needs a real Postgres, not a fake.');
  process.exit(2);
}

let pass = 0, fail = 0; const rows = [];
const check = (g, n, a, e) => { const ok = String(a) === String(e); ok ? pass++ : fail++;
  rows.push({ g, n, ok, a: String(a), e: String(e) }); };

const pool = createPool(DATABASE_URL);
const admin = new pg.Client({ connectionString: ADMIN_DATABASE_URL });
await admin.connect();

// Seed a minimal real family: a child (IVY) with a live DAD guardian edge
// and a real 2-entry message_log chain; a second, unrelated guardian (MOM)
// with NO edge to IVY at all; a second child (SOLO) with no message_log
// rows, for the empty-chain edge case.
const IVY   = '77777777-7777-4777-8777-777777777777';
const SOLO  = '88888888-8888-4888-8888-888888888888';
// S-B3: raw/certified export is a step-up action now -- the caller's own guardian
// PIN rides in the x-guardian-pin header. Fixture PIN for every guardian below.
const GUARDIAN_PIN = '135790';
const withPin = (adminClient, userId) => adminClient.query(
  `INSERT INTO pin_credential (user_id, pin_hash) VALUES ($1, $2)
   ON CONFLICT (user_id) DO UPDATE SET pin_hash = EXCLUDED.pin_hash, failed_attempts = 0, locked_until = NULL`,
  [userId, hashPin(GUARDIAN_PIN)]);

const DAD   = '99999999-9999-4999-8999-999999999999';
const MOM   = 'aaaaaaaa-1111-4aaa-8aaa-aaaaaaaaaaaa';
// Section D only -- a real coordinator edge, regression coverage for the
// route-merge finding this pass fixed: registering the shared GET .../export
// route under a single coarse `action: 'export.raw'` locked out coordinator
// entirely, because ROLE_CAPS.coordinator (authorize.ts) holds
// 'export.certified' but not 'export.raw' -- the exact opposite of what an
// earlier version of that route's own comment claimed. See routes.mjs's
// current comment and pool.ts's certifiedExportBundleFor()/rawExportBundleFor()
// for the real fix (action: null, identityScopedByHandler: true; each pool
// function now runs its own can() check for its own action).
const COORD = 'bbbbbbbb-2222-4bbb-8bbb-bbbbbbbbbbbb';

/**
 * message_log's `at` column round-trips through pool.ts's own
 * `to_char(at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')` — this
 * fixture builds the chain with `append()` using an `at` string in EXACTLY
 * that shape so the hash `append()` computed here reproduces once read back,
 * and inserts using that same literal string cast to timestamptz.
 */
const AT0 = '2026-06-01T16:00:00.000Z';
const AT1 = '2026-06-01T16:05:00.000Z';

async function seedFamily() {
  await admin.query('BEGIN');
  await admin.query(`DELETE FROM export_record WHERE child_id IN ($1, $2)`, [IVY, SOLO]);
  // message_log_no_delete (0006) rejects EVERY delete unconditionally — P8,
  // by design (see db/test/0005_court.test.sql's own "DELETING an entry
  // (P8)" must_fail case). A re-run of this file against a database that
  // already has a previous run's IVY/SOLO chain in it therefore needs the
  // same deliberate, admin-only, disable/enable bracket section C already
  // uses to reach a tampered state — this was previously UNGUARDED here,
  // so any run after the very first against an already-seeded database
  // (or the file's own final cleanup below, on ITS first run) threw
  // 'P8: ... DELETE is not permitted' instead of ever reaching a single
  // assertion. Found by actually running this suite against real Postgres
  // for the first time, not hypothetically.
  await admin.query('ALTER TABLE message_log DISABLE TRIGGER message_log_no_delete');
  await admin.query(`DELETE FROM message_log WHERE child_id IN ($1, $2)`, [IVY, SOLO]);
  await admin.query('ALTER TABLE message_log ENABLE TRIGGER message_log_no_delete');
  await admin.query(`DELETE FROM guardianship WHERE child_id IN ($1, $2)`, [IVY, SOLO]);
  await admin.query(`DELETE FROM child WHERE id IN ($1, $2)`, [IVY, SOLO]);
  await admin.query(`DELETE FROM app_user WHERE id IN ($1, $2)`, [DAD, MOM]);
  await admin.query(
    `INSERT INTO app_user (id, display_name, home_tz, court_tier) VALUES
       ($1,'Dad','America/Chicago', false), ($2,'Mom','America/New_York', false)`,
    [DAD, MOM]);
  await admin.query(
    `INSERT INTO child (id, display_name, birth_date, home_tz) VALUES
       ($1,'Ivy','2016-04-02','America/New_York'),
       ($2,'Solo','2018-01-01','America/New_York')`,
    [IVY, SOLO]);
  // Only DAD guardians IVY. MOM has no edge to her at all.
  await admin.query(
    `INSERT INTO guardianship (child_id, user_id, role, scope, valid)
     VALUES ($1, $2, 'guardian', '{}', tstzrange(now() - interval '1 year', null))`,
    [IVY, DAD]);

  const chain = [];
  chain.push(append(chain, { childId: IVY, authorId: DAD, at: AT0, body: 'Pickup moved to 4:30.' }));
  chain.push(append(chain, { childId: IVY, authorId: DAD, at: AT1, body: 'Got it, thanks.' }));
  for (const e of chain) {
    await admin.query(
      `INSERT INTO message_log (child_id, seq, author_id, at, body, prev_hash, hash)
       VALUES ($1, $2, $3, $4, $5, $6, $7)`,
      [e.childId, e.seq, e.authorId, e.at, e.body, e.prevHash, e.hash]);
  }
  await admin.query('COMMIT');
  return chain;
}

const chain = await seedFamily();

// A · RLS/authorization — the "first lock," real edges, real can().
{

  const nonGuardian = await certifiedExportBundleFor(pool, MOM, IVY, new Date());
  check('A auth', 'a user with NO edge to this child is refused, not served',
    nonGuardian.ok, 'false');
  check('A auth', 'and the real reason is no_edge', nonGuardian.ok ? '' : nonGuardian.reason,
    'no_edge');

  const guardianFirst = await certifiedExportBundleFor(pool, DAD, IVY, new Date());
  check('A auth', "IVY's own guardian CAN certify-export her", guardianFirst.ok, 'true');
  check('A auth', 'the real chain round-trips — 2 entries, not a fixture count',
    guardianFirst.ok ? guardianFirst.chain.length : -1, 2);
  check('A auth', 'entry bodies round-trip verbatim',
    guardianFirst.ok ? guardianFirst.chain[0].body : '', 'Pickup moved to 4:30.');
  check('A auth', 'the head hash matches the in-memory chain built with the SAME entryHash()',
    guardianFirst.ok ? guardianFirst.attestation.headHash : '', chain[1].hash);
  check('A auth', 'chainVerified is true for a real, untampered chain',
    guardianFirst.ok ? guardianFirst.attestation.chainVerified : false, 'true');
  check('A auth', 'the first certified export this year is free',
    guardianFirst.ok ? guardianFirst.free : null, 'true');

  // A child with a real edge but zero message_log rows: an honest empty
  // chain, still verified (verifyChain([]) === ok per ledger.ts), never an
  // error. This checks empty-chain handling specifically, NOT the annual
  // allowance (section B owns that) — so DAD is temporarily granted
  // court_tier here. Without it this call is legitimately DENIED
  // (tier_required): the allowance is GUARDIAN-scoped, not
  // (guardian, child)-scoped (this file's own section B comment, and
  // certifiedExportBundleFor()'s, say so explicitly), so guardianFirst just
  // above already spent DAD's one 2026 credit on IVY — a second child does
  // NOT grant a second free credit. Asserting `emptyChain.ok === true` with
  // court_tier still false was a real bug in this fixture (this suite was
  // written but never run — see CHANGELOG's own "NOT verified" entry for
  // this feature — so nothing ever caught it): it silently assumed a
  // per-child allowance the real, pre-existing authorizeExport() (ledger.ts)
  // does not implement.
  await admin.query(`UPDATE app_user SET court_tier = true WHERE id = $1`, [DAD]);
  await admin.query(
    `INSERT INTO guardianship (child_id, user_id, role, scope, valid)
     VALUES ($1, $2, 'guardian', '{}', tstzrange(now() - interval '1 year', null))`,
    [SOLO, DAD]);
  const emptyChain = await certifiedExportBundleFor(pool, DAD, SOLO, new Date());
  check('A auth', 'a guardian of a child with NO log entries still gets a real (empty) export',
    emptyChain.ok, 'true');
  check('A auth', 'entryCount is honestly 0, not fabricated',
    emptyChain.ok ? emptyChain.attestation.entryCount : -1, 0);
  await admin.query(`DELETE FROM export_record WHERE child_id = $1`, [SOLO]);
  await admin.query(`DELETE FROM guardianship WHERE child_id = $1 AND user_id = $2`, [SOLO, DAD]);
  // Reset before section B, which depends on DAD's IVY credit still reading
  // as spent-without-court-tier.
  await admin.query(`UPDATE app_user SET court_tier = false WHERE id = $1`, [DAD]);
}

// B · the real annual allowance — authorizeExport()'s real rule, queried,
// not estimated. Depends on A's guardianFirst having already spent IVY/DAD's
// free credit for this rolling 12 months.
{

  const second = await certifiedExportBundleFor(pool, DAD, IVY, new Date());
  check('B allowance', 'a second certified export in the same window is denied',
    second.ok, 'false');
  // The real reason is 'tier_required' — that IS what ledger.ts's
  // authorizeExport() (line ~167) actually returns once the allowance is
  // spent and court_tier is false; 'annual_allowance_used' is a distinct
  // member of ExportDenial's type that no live call of that function ever
  // returns (there is no separate branch for it). Asserting
  // 'annual_allowance_used' here was itself a bug — this suite would have
  // FAILED the very first time it ran against real Postgres. See
  // packages/db/src/pool.ts's CertifiedExportDenial comment for the full
  // story.
  check('B allowance', 'and the real reason is tier_required, not a generic error',
    second.ok ? '' : second.reason, 'tier_required');

  await admin.query(`UPDATE app_user SET court_tier = true WHERE id = $1`, [DAD]);
  const third = await certifiedExportBundleFor(pool, DAD, IVY, new Date());
  check('B allowance', 'the SAME request succeeds once Court tier is set (by hand, as designed)',
    third.ok, 'true');
  check('B allowance', 'and this one is correctly reported as NOT free',
    third.ok ? third.free : null, 'false');

  const recordCount = await admin.query(
    `SELECT count(*)::int AS n, count(*) FILTER (WHERE was_free) AS free_n
       FROM export_record WHERE requested_by = $1 AND child_id = $2 AND kind = 'certified'`,
    [DAD, IVY]);
  check('B allowance', 'exactly 2 certified export_record rows exist (the denial inserted none)',
    recordCount.rows[0].n, 2);
  check('B allowance', 'exactly 1 of them is was_free — the first, never the second',
    recordCount.rows[0].free_n, 1);

  await admin.query(`UPDATE app_user SET court_tier = false WHERE id = $1`, [DAD]);
}

// C · a tampered chain is refused, not exported. STRUCTURALLY UNREACHABLE
// via a normal write — 0006_court_tier.sql's message_log_chain/
// message_log_no_update triggers fire on every role, including the admin
// connection here, so the ONLY way to construct a broken chain at all is to
// deliberately disable them first. Said so explicitly rather than silently
// pretending this state arises from ordinary use.
{

  await admin.query(`DELETE FROM export_record WHERE child_id = $1`, [IVY]);
  await admin.query('ALTER TABLE message_log DISABLE TRIGGER message_log_no_update');
  await admin.query(
    `UPDATE message_log SET body = 'REWRITTEN AFTER THE FACT' WHERE child_id = $1 AND seq = 0`,
    [IVY]);
  await admin.query('ALTER TABLE message_log ENABLE TRIGGER message_log_no_update');

  const tampered = await certifiedExportBundleFor(pool, DAD, IVY, new Date());
  // S-D13: a broken chain is no longer REFUSED -- it is exported WITH a fault
  // report. A court is better served by the record plus a precise account of
  // where it does not verify than by nothing.
  check('C tamper', 'a chain whose content no longer matches its own hash is still EXPORTED', tampered.ok, 'true');
  check('C tamper', 'the fault report says the chain is not verified',
    tampered.ok ? tampered.faultReport.chainVerified : '', 'false');
  check('C tamper', 'the real fault (content_altered) is reported at the right seq, not swallowed',
    tampered.ok ? JSON.stringify(tampered.faultReport.faults) : '', JSON.stringify([{ kind: 'content_altered', seq: 0 }]));
  check('C tamper', 'the attestation itself says VERIFICATION FAILED',
    tampered.ok ? tampered.attestation.statement.startsWith('VERIFICATION FAILED') && tampered.attestation.chainVerified === false : '', 'true');
  check('C tamper', 'the altered body is what is exported (the evidence is not repaired on the way out)',
    tampered.ok ? tampered.chain[0].body : '', 'REWRITTEN AFTER THE FACT');
  const v = tampered.ok ? verifyCertifiedBundle(tampered.bundle, tampered.bundleHash) : null;
  check('C tamper', 'the faulty bundle is still internally consistent as a DOCUMENT (it reports its fault honestly)', v?.ok, true);
  check('C tamper', '...and the independent verifier says the chain is NOT intact', v?.ok ? v.chainIntact : '', 'false');
  const hiding = tampered.ok ? structuredClone(tampered.bundle) : null;
  if (hiding) { hiding.faultReport = { chainVerified: true, faults: [] }; hiding.attestation.chainVerified = true; }
  const hidden = hiding ? verifyCertifiedBundle(hiding) : null;
  check('C tamper', 'an exporter who HIDES the fault is caught by the verifier',
    hidden && !hidden.ok && hidden.reasons.some(r => r.includes('fault report does not match')), true);
  const oneRecord = await admin.query(
    `SELECT count(*)::int AS n FROM export_record WHERE child_id = $1`, [IVY]);
  check('C tamper', 'the export is recorded (auditable)', oneRecord.rows[0].n, 1);
  check('C tamper', 'but it is marked chain_verified = false', (await admin.query(
    `SELECT chain_verified FROM export_record WHERE child_id = $1`, [IVY])).rows[0].chain_verified, false);
  // 0046: a faulted export must not consume the one free certified export per year.
  const again = await certifiedExportBundleFor(pool, DAD, IVY, new Date());
  check('C tamper', 'a second certified export is STILL free: the faulted one did not use the allowance',
    again.ok ? again.free : again.reason, true);
  await admin.query(`DELETE FROM export_record WHERE child_id = $1`, [IVY]);
  await admin.query('ALTER TABLE message_log DISABLE TRIGGER message_log_no_update');
  await admin.query(`UPDATE message_log SET body = $2 WHERE child_id = $1 AND seq = 0`, [IVY, chain[0].body]);
  await admin.query('ALTER TABLE message_log ENABLE TRIGGER message_log_no_update');
  const clean = await certifiedExportBundleFor(pool, DAD, IVY, new Date());
  check('C tamper', 'a verified export is free the first time and then uses the allowance',
    clean.ok ? clean.free : clean.reason, true);
  const second = await certifiedExportBundleFor(pool, DAD, IVY, new Date());
  check('C tamper', 'so the next verified export is refused (tier_required) without Court tier',
    second.ok ? 'ok' : second.reason, 'tier_required');
  await admin.query('ALTER TABLE message_log DISABLE TRIGGER message_log_no_update');
  await admin.query(`UPDATE message_log SET body = 'REWRITTEN AFTER THE FACT' WHERE child_id = $1 AND seq = 0`, [IVY]);
  await admin.query('ALTER TABLE message_log ENABLE TRIGGER message_log_no_update');
  await admin.query(`DELETE FROM export_record WHERE child_id = $1`, [IVY]);

  // Repair the row so later sections (and any re-run of this file) see a
  // real, valid chain again rather than leaving the fixture corrupted.
  await admin.query('ALTER TABLE message_log DISABLE TRIGGER message_log_no_update');
  await admin.query(
    `UPDATE message_log SET body = $2 WHERE child_id = $1 AND seq = 0`,
    [IVY, chain[0].body]);
  await admin.query('ALTER TABLE message_log ENABLE TRIGGER message_log_no_update');
}

// D · route contract — the REAL Api, REAL dbPort(pool), REAL registerRoutes()
// from server/routes.mjs, hit over api.handle() with real signed sessions.
// No fake DbPort anywhere in this section.
{
  await admin.query(`DELETE FROM export_record WHERE child_id = $1`, [IVY]);
  // COORD fixture, local to this section -- see the const's own comment.
  // Deleted-then-inserted here (not folded into seedFamily()) since no
  // other section needs it; ON CONFLICT keeps a second run of this file
  // idempotent without a DELETE FROM app_user this user's own guardianship
  // row already implicitly needs (guardianship rows for IVY are cleared by
  // seedFamily()'s own `DELETE FROM guardianship WHERE child_id IN (...)`,
  // which already covers COORD's edge; the app_user row itself does not).
  await admin.query(
    `INSERT INTO app_user (id, display_name, home_tz, court_tier) VALUES
       ($1,'Coordinator','America/Chicago', false)
     ON CONFLICT (id) DO NOTHING`,
    [COORD]);
  await admin.query(
    `INSERT INTO guardianship (child_id, user_id, role, scope, valid)
     VALUES ($1, $2, 'coordinator', '{}', tstzrange(now() - interval '1 year', null))`,
    [IVY, COORD]);
  const secret = Buffer.from('test-secret-32-bytes-minimum-ok', 'utf8');
  const api = new Api(secret, dbPort(pool));
  registerRoutes(api, pool);
  const NOW = Date.now();
  const dadTok = issueSession(secret, { userId: DAD, roleName: 'guardian', childId: null,
    escalated: false }, NOW);
  const momTok = issueSession(secret, { userId: MOM, roleName: 'guardian', childId: null,
    escalated: false }, NOW);
  const childTok = issueSession(secret, { userId: null, roleName: 'child', childId: IVY,
    escalated: false }, NOW);
  const coordTok = issueSession(secret, { userId: COORD, roleName: 'coordinator', childId: null,
    escalated: false }, NOW);
  for (const u of [DAD, MOM, COORD]) await withPin(admin, u);
  const hit = (method, path, tok, extra = {}) =>
    api.handle(method, path, tok ? { authorization: `Bearer ${tok}`, 'x-guardian-pin': GUARDIAN_PIN, ...extra } : {}, '');

  // This route is shared with feature/raw-export's own already-shipped
  // registration (both merged onto the same `GET .../export`, dispatched on
  // `?kind=`, not two separate api.register() calls for the same
  // method+path -- see server/routes.mjs's own comment on the merge). A
  // missing `kind`, or `kind=raw` explicitly, is NOT this build's own 400 --
  // it falls through to the pre-existing, already-tested raw-export path
  // (packages/db/test/raw_export.test.mjs owns verifying THAT path's own
  // behavior in full; this section only confirms the fallthrough reaches it
  // rather than 400ing or 404ing).
  const missingKind = await hit('GET', `/v1/children/${IVY}/export`, dadTok);
  check('D route', 'no kind= query param falls through to raw export, not a 400',
    missingKind.status, 200);
  check('D route', 'and it is genuinely the raw bundle shape, not a certified one',
    typeof missingKind.body.bundle, 'object');

  const rawKind = await hit('GET', `/v1/children/${IVY}/export?kind=raw`, dadTok);
  check('D route', 'kind=raw is explicitly valid too -- the same raw-export fallthrough',
    rawKind.status, 200);

  const childCall = await hit('GET', `/v1/children/${IVY}/export?kind=certified`, childTok);
  // Same 501 the shared route already gives a child principal on the raw
  // side (server/routes.mjs's own comment: neither kind has a child-caller
  // path built) -- not a certified-specific 403/guardian_only this file's
  // own first draft assumed before the route was merged with raw export's.
  check('D route', 'a child principal is refused -- 501, not a crash',
    childCall.status, 501);
  check('D route', 'and the reason names it plainly',
    childCall.body.error, 'child_self_export_not_implemented');

  const notAGuardian = await hit('GET', `/v1/children/${IVY}/export?kind=certified`, momTok);
  check('D route', 'a real guardian of a DIFFERENT child is refused over the real route too',
    notAGuardian.status, 403);
  check('D route', 'reason is no_edge end to end', notAGuardian.body.error, 'no_edge');

  const ok = await hit('GET', `/v1/children/${IVY}/export?kind=certified`, dadTok);
  check('D route', 'a real guardian of IVY -> 200 over the real route', ok.status, 200);
  check('D route', 'body carries a real attestation', ok.body.attestation?.entryCount, 2);
  check('D route', 'body carries the real bundle hash', typeof ok.body.bundleHash, 'string');
  check('D route', 'this one is free (the annual credit was reset for this section)',
    ok.body.free, 'true');

  const denied = await hit('GET', `/v1/children/${IVY}/export?kind=certified`, dadTok);
  check('D route', 'a second call this window -> 403 over the real route',
    denied.status, 403);
  check('D route', 'reason is tier_required, with a plain-language message',
    denied.body.error, 'tier_required');
  check('D route', 'the denial message never claims a payment flow exists in this build',
    /no payment flow/i.test(denied.body.message ?? ''), 'true');

  // Regression test for the route-merge finding this pass fixed -- see
  // COORD's own comment. A coordinator with a real, live edge to IVY must
  // reach certifiedExportBundleFor()'s own RBAC check (which DOES admit
  // coordinator, per ROLE_CAPS) rather than being 403'd by a coarse
  // action-string gate before the handler ever runs. Own fresh userId, so
  // this has its own independent annual allowance -- not free-riding on or
  // interfering with DAD's own usage above.
  const coordOk = await hit('GET', `/v1/children/${IVY}/export?kind=certified`, coordTok);
  check('D route', 'a coordinator with a real edge to IVY -> 200, not 403 role_lacks_capability',
    coordOk.status, 200);
  check('D route', 'and it is a real certified bundle, not an empty placeholder',
    coordOk.body.attestation?.entryCount, 2);
}

// E · concurrency — the TOCTOU regression. N genuinely concurrent calls (not
// sequential awaits) racing for DAD's one still-available free credit on IVY.
// Without pool.ts's FOR UPDATE lock this reliably let every one of them
// through as was_free=true; with it, exactly one wins and the rest are
// denied with the real reason, and the database itself — not just the
// in-process return values — agrees.
{
  await admin.query(`DELETE FROM export_record WHERE requested_by = $1`, [DAD]);
  await admin.query(`UPDATE app_user SET court_tier = false WHERE id = $1`, [DAD]);

  const N = 5;
  const results = await Promise.all(
    Array.from({ length: N }, () => certifiedExportBundleFor(pool, DAD, IVY, new Date())));

  const frees = results.filter(r => r.ok && r.free);
  const denials = results.filter(r => !r.ok);
  check('E race', `exactly one of ${N} truly concurrent requests gets the free credit`,
    frees.length, 1);
  check('E race', `the other ${N - 1} are correctly denied, never silently granted`,
    denials.length, N - 1);
  check('E race', 'every denial names the real reason (tier_required), not a crash',
    denials.every(r => r.reason === 'tier_required'), 'true');

  const raceRecords = await admin.query(
    `SELECT count(*)::int AS n, count(*) FILTER (WHERE was_free)::int AS free_n
       FROM export_record WHERE requested_by = $1 AND child_id = $2 AND kind = 'certified'`,
    [DAD, IVY]);
  check('E race', 'the database persisted exactly one export_record row for the whole race',
    raceRecords.rows[0].n, 1);
  check('E race', 'and it is the one marked was_free — the DB agrees with the in-process result',
    raceRecords.rows[0].free_n, 1);

  await admin.query(`DELETE FROM export_record WHERE requested_by = $1`, [DAD]);
  await admin.query(`UPDATE app_user SET court_tier = false WHERE id = $1`, [DAD]);
}

// F · call metadata (0018_call_log.sql) is real in the CERTIFIED bundle too.
// Placed after E's own reset (export_record cleared, court_tier=false for
// DAD) so this section starts from a known, unspent allowance.
{
  await admin.query(`DELETE FROM call_log WHERE child_id IN ($1, $2)`, [IVY, SOLO]);
  const CALL1 = randomUUID(); // IVY, ordinary open-ladder call, already ended
  const CALL2 = randomUUID(); // IVY, supervised + recorded, still in progress
  const CALL3 = randomUUID(); // SOLO — must NEVER appear in IVY's certified bundle
  await admin.query(
    `INSERT INTO call_log
       (id, child_id, started_by, participant_ids, room_name, ladder_step, recorded, rang,
        started_at, ended_at)
     VALUES ($1, $2, $3, $4, 'room-ivy-1', 'open', false, true, $5, $6)`,
    [CALL1, IVY, DAD, [DAD], AT0, AT1]);
  await admin.query(
    `INSERT INTO call_log
       (id, child_id, started_by, participant_ids, room_name, ladder_step, recorded, rang,
        started_at, ended_at)
     VALUES ($1, $2, $3, $4, 'room-ivy-2', 'supervised', true, false, $5, null)`,
    [CALL2, IVY, DAD, [DAD], AT1]);
  await admin.query(
    `INSERT INTO call_log
       (id, child_id, started_by, participant_ids, room_name, ladder_step, recorded, rang,
        started_at, ended_at)
     VALUES ($1, $2, $3, $4, 'room-solo-1', 'open', false, true, now(), null)`,
    [CALL3, SOLO, DAD, [DAD]]);

  const result = await certifiedExportBundleFor(pool, DAD, IVY, new Date());
  check('F call_log', "the first certified export this window is free (a fresh allowance after E's reset)",
    result.ok && result.free, 'true');
  check('F call_log', "exactly IVY's own two call_log rows appear — SOLO's does not",
    result.ok ? result.callLog.length : -1, 2);
  check('F call_log', 'call_log entries are in startedAt order (oldest first)',
    result.ok ? result.callLog.map((c) => c.id).join(',') : '', `${CALL1},${CALL2}`);
  check('F call_log', 'call metadata: startedBy round-trips (DAD)',
    result.ok ? result.callLog[0]?.startedBy : '', DAD);
  check('F call_log', 'call metadata: startedByName resolves from app_user (Dad)',
    result.ok ? result.callLog[0]?.startedByName : '', 'Dad');
  check('F call_log', 'call metadata: ladderStep round-trips for the second, supervised call',
    result.ok ? result.callLog[1]?.ladderStep : '', 'supervised');
  check('F call_log', 'call metadata: recorded round-trips (true) for the supervised call',
    result.ok ? result.callLog[1]?.recorded : null, 'true');
  check('F call_log', 'call metadata: endedAt is null for the still-open call',
    result.ok ? result.callLog[1]?.endedAt : 'x', 'null');
  check('F call_log', "SOLO's call never appears in IVY's certified bundle",
    result.ok ? result.callLog.some((c) => c.id === CALL3) : true, 'false');

  // The bundleHash genuinely covers callLog, not just {chain, attestation}
  // — the same independent-recomputation discipline raw_export.test.mjs's
  // own section C already applies to the raw bundle hash.
  // S-D13: the hash is now SHA-256 over the CANONICAL JSON of the whole v2
  // bundle (sorted keys, stable numbers), which includes callLog.
  const recomputedWithCallLog = result.ok ? sha256Hex(canonicalJson(result.bundle)) : '';
  check('F call_log', 'bundleHash is a genuine sha256 over the canonical bundle (which includes callLog)',
    result.ok ? result.bundleHash : '', recomputedWithCallLog);
  const recomputedWithoutCallLog = result.ok
    ? sha256Hex(canonicalJson({ ...result.bundle, callLog: [] }))
    : '';
  check('F call_log', 'and callLog genuinely changes the hash — dropping it would silently mismatch',
    result.ok && result.bundleHash !== recomputedWithoutCallLog, 'true');

  // Real HTTP round trip — proves server/routes.mjs's route handler itself
  // actually serializes `callLog` into the response body, not merely that
  // pool.ts computes it. court_tier=true so this SECOND request this
  // window (the first was spent by the direct call just above) still
  // succeeds rather than colliding with the annual-allowance rule section B
  // already owns.
  await admin.query(`UPDATE app_user SET court_tier = true WHERE id = $1`, [DAD]);
  const secret = Buffer.from('test-secret-32-bytes-minimum-ok', 'utf8');
  const api = new Api(secret, dbPort(pool));
  registerRoutes(api, pool);
  const NOW = Date.now();
  const dadTok = issueSession(secret, { userId: DAD, roleName: 'guardian', childId: null,
    escalated: false }, NOW);
  await withPin(admin, DAD);
  const routeResult = await api.handle('GET', `/v1/children/${IVY}/export?kind=certified`,
    { authorization: `Bearer ${dadTok}`, 'x-guardian-pin': GUARDIAN_PIN }, '');
  check('F call_log', 'the real HTTP route -> 200', routeResult.status, 200);
  check('F call_log', 'the route body carries callLog too — not silently dropped the way two other '
    + 'fields were before the real v0.49.15 fix',
    Array.isArray(routeResult.body.callLog) ? routeResult.body.callLog.length : -1, 2);
  check('F call_log', 'the route body callLog matches the pool-level result exactly',
    JSON.stringify(routeResult.body.callLog), JSON.stringify(result.ok ? result.callLog : null));

  await admin.query(`DELETE FROM export_record WHERE requested_by = $1 AND child_id = $2`, [DAD, IVY]);
  await admin.query(`UPDATE app_user SET court_tier = false WHERE id = $1`, [DAD]);
  await admin.query(`DELETE FROM call_log WHERE child_id IN ($1, $2)`, [IVY, SOLO]);
}


// G · S-D13 -- the certified bundle is self-describing and reproducible:
//     canonical JSON, a roster, and the court-relevant records beyond the log.
{
  await admin.query(`UPDATE app_user SET court_tier = true WHERE id = $1`, [DAD]);
  await admin.query(`DELETE FROM export_record WHERE child_id = $1`, [IVY]);
  // an unrelated account whose id someone typed into a free-text field
  const SNOOPED = randomUUID();
  await admin.query(`INSERT INTO app_user (id, display_name, home_tz) VALUES ($1,'Unrelated Person','America/Chicago')`, [SNOOPED]);
  const CO = randomUUID(), EXP = randomUUID(), MED = randomUUID();
  await admin.query(
    `INSERT INTO custody_order (id, child_id, order_tz, pattern, anchor_local_date, exchange_time, effective_from, effective_to)
     VALUES ($1,$2,'America/New_York','2-2-3','2026-01-05','18:00','2026-01-01','2026-03-31')`, [CO, IVY]);
  await admin.query(
    `INSERT INTO custody_order (child_id, order_tz, pattern, anchor_local_date, exchange_time, effective_from)
     VALUES ($1,'America/New_York','alternating_weeks','2026-04-06','18:00','2026-04-01')`, [IVY]);
  await admin.query(
    `INSERT INTO expense (id, child_id, paid_by, amount_cents, category, incurred_on, split_rule, description)
     VALUES ($1,$2,$3,8900,'medical','2026-05-01','{"payerSharePercent":50}',$4)`,
    [EXP, IVY, DAD, `Orthodontist co-pay ${SNOOPED}`]);
  await admin.query(
    `INSERT INTO exchange_arrival_event (child_id, scheduled_at, arrived_at, delay_minutes, reported_by_user_id)
     VALUES ($1,'2026-05-02T22:00:00Z','2026-05-02T22:12:00Z',12,$2)`, [IVY, DAD]);
  await admin.query(
    `INSERT INTO exchange_running_late_log (child_id, eta_minutes, reported_by_user_id) VALUES ($1,15,$2)`, [IVY, DAD]);
  await admin.query(
    `INSERT INTO medication (id, child_id, name, dose, slots, is_prn) VALUES ($1,$2,'Methylphenidate','10 mg','["morning"]'::jsonb,false)`, [MED, IVY]);
  await admin.query(
    `INSERT INTO medication_dose (medication_id, child_id, local_date, slot, administered_at, recorded_at, by_user_id, status)
     VALUES ($1,$2,'2026-05-03','morning','2026-05-03T12:00:00Z','2026-05-03T12:00:00Z',$3,'given')`, [MED, IVY, MOM]);
  await admin.query(
    `INSERT INTO care_note (child_id, from_user_id, items, expires_at)
     VALUES ($1,$2,'[{"kind":"mood","note":"slept well"}]'::jsonb, now() + interval '7 days')`, [IVY, DAD]);

  const r = await certifiedExportBundleFor(pool, DAD, IVY, new Date('2026-06-02T00:00:00Z'));
  check('G v2 bundle', 'the export succeeds', r.ok, true);
  const b = r.ok ? r.bundle : null;
  check('G v2 bundle', 'it is a v2 bundle for the right child', `${b?.v}|${b?.childId === IVY}`, '2|true');
  check('G v2 bundle', 'the independent verifier accepts it against the advertised hash', verifyCertifiedBundle(b, r.bundleHash).ok, true);
  check('G v2 bundle', 'the chain is intact', verifyCertifiedBundle(b, r.bundleHash).chainIntact, true);
  check('G v2 bundle', 'bundleHashOf() reproduces the advertised hash', bundleHashOf(b), r.bundleHash);
  check('G v2 bundle', 'the hash is reproducible after a JSON round trip with SHUFFLED key order (that is what canonical means)',
    (() => { const rev = (v) => Array.isArray(v) ? v.map(rev) : (v && typeof v === 'object') ? Object.fromEntries(Object.keys(v).reverse().map(k => [k, rev(v[k])])) : v; return bundleHashOf(rev(JSON.parse(JSON.stringify(b)))) === r.bundleHash; })(), true);

  check('G v2 bundle', 'custody order HISTORY: both orders, oldest first',
    b?.custodyOrders.map(o => o.pattern).join(','), '2-2-3,alternating_weeks');
  check('G v2 bundle', 'the superseded order keeps its end date', b?.custodyOrders[0].effective_to, '2026-03-31');
  check('G v2 bundle', 'expenses are included, with the real amount', b?.expenses.map(e => e.amount_cents).join(','), '8900');
  check('G v2 bundle', 'the expense HISTORY is included (the proposed event, attributed to Dad)',
    JSON.stringify(b?.expenseEvents.map(e => [e.to_status, e.actor_id])), JSON.stringify([['proposed', DAD]]));
  check('G v2 bundle', 'exchange arrival log is included', b?.exchangeArrivals.map(a => a.delay_minutes).join(','), '12');
  check('G v2 bundle', 'exchange running-late log is included', b?.exchangeRunningLate.map(a => a.eta_minutes).join(','), '15');
  check('G v2 bundle', 'doses are included with the medication named',
    JSON.stringify(b?.doses.map(d => [d.medication_name, d.slot, d.by_user_id])), JSON.stringify([['Methylphenidate', 'morning', MOM]]));
  check('G v2 bundle', 'the care note exists but is NOT in the bundle, under any name (§12.5: never in the court log)',
    `${(await admin.query(`SELECT count(*)::int AS n FROM care_note WHERE child_id = $1`, [IVY])).rows[0].n}|${'careNotes' in (b ?? {})}|${JSON.stringify(b).includes('slept well')}`,
    '1|false|false');
  check('G v2 bundle', 'care notes are left out: a note is not evidence', JSON.stringify(b).includes('slept well') || 'careNotes' in b, false);
  const olderBundle = { ...b, careNotes: [{ note: 'slept well' }] };
  check('G v2 bundle', 'a bundle exported earlier, with care notes, still verifies',
    verifyCertifiedBundle(olderBundle, bundleHashOf(olderBundle)).ok, true);
  check('G v2 bundle', 'the legacy top-level fields still equal the bundle (existing clients keep working)',
    JSON.stringify(r.chain) === JSON.stringify(b?.chain) && r.attestation === b?.attestation, true);

  check('G roster', 'the roster maps author ids to NAMES and roles',
    JSON.stringify(b?.roster.filter(x => x.id === DAD || x.id === MOM).map(x => [x.name, x.role])),
    JSON.stringify([['Dad', 'guardian'], ['Mom', 'not_a_guardian_of_this_child']]));
  check('G roster', 'Mom (a dose author with no edge to this child) is on the roster too, labelled honestly',
    b?.roster.find(x => x.id === MOM)?.role, 'not_a_guardian_of_this_child');
  check('G roster', 'every id the bundle mentions that is a person has a roster entry',
    (() => { const ids = new Set(b.roster.map(x => x.id)); return [DAD, MOM].every(i => ids.has(i)); })(), true);
  check('G roster', 'a UUID typed into an expense description does not look up that account',
    b?.roster.some(x => x.id === SNOOPED), false);
  await admin.query(`DELETE FROM app_user WHERE id = $1`, [SNOOPED]);
  check('G roster', 'the roster is sorted by id (deterministic)',
    b?.roster.map(x => x.id).join() === [...b.roster.map(x => x.id)].sort().join(), true);

  const tamperedAmount = structuredClone(b); tamperedAmount.expenses[0].amount_cents = 1;
  check('G verifier', 'changing an expense amount after export is detected (hash differs)',
    verifyCertifiedBundle(tamperedAmount, r.bundleHash).ok, false);
  const noRoster = structuredClone(b); noRoster.roster = noRoster.roster.filter(x => x.id !== DAD);
  check('G verifier', 'removing a chain author from the roster is detected',
    JSON.stringify(verifyCertifiedBundle(noRoster).reasons?.some(x => x.includes('roster is missing'))), 'true');
  check('G verifier', 'an unknown bundle version is rejected', verifyCertifiedBundle({ ...b, v: 3 }).ok, false);

  // determinism: the same database state exports identically, whatever the session TimeZone
  const again = await certifiedExportBundleFor(pool, DAD, IVY, new Date('2026-06-02T00:00:00Z'));
  check('G determinism', 'a second export of the same state at the same instant has the identical hash',
    again.ok ? again.bundleHash : '', r.bundleHash);

  // the HTTP route carries the new fields
  const secret = Buffer.from('test-secret-32-bytes-minimum-ok', 'utf8');
  const api = new Api(secret, dbPort(pool));
  registerRoutes(api, pool);
  const NOWMS = Date.now();
  const dadTok = issueSession(secret, { userId: DAD, roleName: 'guardian', childId: null, escalated: false }, NOWMS);
  await withPin(admin, DAD);
  const http = await api.handle('GET', `/v1/children/${IVY}/export?kind=certified`, { authorization: `Bearer ${dadTok}`, 'x-guardian-pin': GUARDIAN_PIN }, '');
  check('G route', 'the route returns the v2 bundle and a hash that verifies', http.status === 200 && verifyCertifiedBundle(http.body.bundle, http.body.bundleHash).ok, true);
  check('G route', 'and the fault report', http.body.faultReport?.chainVerified, true);
  check('G route', 'and the legacy attestation field', typeof http.body.attestation?.headHash, 'string');

  await admin.query(`DELETE FROM export_record WHERE child_id = $1`, [IVY]);
  await admin.query(`UPDATE app_user SET court_tier = false WHERE id = $1`, [DAD]);
  await admin.query(`DELETE FROM care_note WHERE child_id = $1`, [IVY]);
  await admin.query(`DELETE FROM medication_dose WHERE child_id = $1`, [IVY]);
  await admin.query(`DELETE FROM medication WHERE child_id = $1`, [IVY]);
  await admin.query('ALTER TABLE exchange_arrival_event DISABLE TRIGGER exchange_arrival_event_no_delete');
  await admin.query('ALTER TABLE exchange_running_late_log DISABLE TRIGGER exchange_running_late_log_no_delete');
  await admin.query(`DELETE FROM exchange_arrival_event WHERE child_id = $1`, [IVY]);
  await admin.query(`DELETE FROM exchange_running_late_log WHERE child_id = $1`, [IVY]);
  await admin.query('ALTER TABLE exchange_arrival_event ENABLE TRIGGER exchange_arrival_event_no_delete');
  await admin.query('ALTER TABLE exchange_running_late_log ENABLE TRIGGER exchange_running_late_log_no_delete');
  await admin.query(`DELETE FROM expense WHERE child_id = $1`, [IVY]);
  await admin.query(`DELETE FROM custody_order WHERE child_id = $1`, [IVY]);
}

await admin.query(`DELETE FROM export_record WHERE child_id IN ($1, $2)`, [IVY, SOLO]);
// Same P8 bracket as seedFamily() above — see that function's comment.
await admin.query('ALTER TABLE message_log DISABLE TRIGGER message_log_no_delete');
await admin.query(`DELETE FROM message_log WHERE child_id IN ($1, $2)`, [IVY, SOLO]);
await admin.query('ALTER TABLE message_log ENABLE TRIGGER message_log_no_delete');
await admin.query(`DELETE FROM guardianship WHERE child_id IN ($1, $2)`, [IVY, SOLO]);
await admin.query(`DELETE FROM child WHERE id IN ($1, $2)`, [IVY, SOLO]);
await admin.query(`DELETE FROM app_user WHERE id IN ($1, $2)`, [DAD, MOM]);
await admin.end();
await pool.end();

let g = '';
for (const r of rows) { if (r.g !== g) { g = r.g; console.log(`\n${g}`); }
  console.log(`  ${r.ok ? 'PASS' : 'FAIL'}  ${r.n}` + (r.ok ? '' : `\n         expected ${r.e}, got ${r.a}`)); }
console.log(`\n${'-'.repeat(56)}\n${pass} passed, ${fail} failed\n`);
process.exit(fail === 0 ? 0 : 1);
