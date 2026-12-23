/**
 * packages/db — childCtxFor() and persistCapturedMessage(). MASTERFILE §9.5,
 * §5.17/§5.18. db/migrations/0001_phase0_init.sql.
 *
 * Mirrors pool.test.mjs / custody_order.test.mjs's own pattern exactly (same
 * DATABASE_URL/ADMIN_DATABASE_URL split, same check() harness): requires a
 * real Postgres, and is NOT part of `npm test`'s default JS-suite chain for
 * the same reason those two aren't.
 *
 * Two things this file proves that packages/messaging/test/pipeline.test.mjs
 * alone cannot: captureMessage() is pure and writes nothing, so nothing
 * before this file ever proved its `ok: true` output actually lands as real
 * rows, or that a real `ChildCtx` loaded from Postgres round-trips into
 * exactly the shape materialize() consumes.
 */
import pg from 'pg';
import { DateTime } from 'luxon';
import {
  createPool, childCtxFor, persistCapturedMessage,
} from '../src/pool.mjs';
import { captureMessage } from '../../messaging/src/pipeline.mjs';
import { resolveZone } from '../../time-engine/src/time.mjs';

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

const CHILD = '77777777-7777-7777-7777-777777777777';
const NOCTX = '88888888-8888-8888-8888-888888888888';   // no tz/day-part rows at all
const DAD = '99999999-9999-9999-9999-999999999999';
// A child whose tz interval is BOUNDED at both ends (a six-week summer stay),
// so section A2 exercises both the `start` and the `end` of a loaded interval.
//
// NOT a repeating-digit UUID on purpose: 'aaaaaaaa-…' is the repo's canonical
// seeded child (db/test/*.sql, live.test.mjs, table.test.mjs), and earlier
// suites in verify.sh's shared database leave undeletable append-only
// message_log rows against it (P8) — so this file's own `DELETE FROM child`
// below died on message_log_child_id_fkey in CI, ran zero assertions, and
// that cascaded into the C7/D2 assertion-count checks. A suite run alone on
// a fresh database cannot see that collision; only verify.sh's real order can.
const BOUNDED = '7c1e5b2a-4d3f-4a86-9b0e-5f2d8c6a1e34';

await admin.query('BEGIN');
await admin.query(`DELETE FROM child_tz_interval WHERE child_id = $1`, [BOUNDED]);
await admin.query(`DELETE FROM child WHERE id = $1`, [BOUNDED]);
await admin.query(`DELETE FROM delivery_intent WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM media_artifact WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM intent_batch WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM day_part WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM child_tz_interval WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM guardianship WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM child WHERE id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM app_user WHERE id = $1`, [DAD]);
await admin.query(
  `INSERT INTO app_user (id, display_name, home_tz) VALUES ($1,'Dad','America/Chicago')`, [DAD]);
await admin.query(
  `INSERT INTO child (id, display_name, birth_date, home_tz) VALUES
     ($1,'Ivy','2016-04-02','America/New_York'),
     ($2,'NoCtx','2018-01-01','America/New_York')`, [CHILD, NOCTX]);
await admin.query(
  `INSERT INTO child (id, display_name, birth_date, home_tz)
   VALUES ($1,'Bounded','2016-04-02','America/New_York')`, [BOUNDED]);
await admin.query(
  `INSERT INTO child_tz_interval (child_id, tz, valid, source)
   VALUES ($1, 'America/Los_Angeles',
           tstzrange('2026-06-01T00:00:00Z', '2026-08-15T00:00:00Z'), 'manual')`, [BOUNDED]);
await admin.query(
  `INSERT INTO guardianship (child_id, user_id, role, scope, valid)
   VALUES ($1, $2, 'guardian', '{}', tstzrange(now() - interval '1 year', null))`,
  [CHILD, DAD]);
await admin.query(
  `INSERT INTO day_part (child_id, kind, starts_local, ends_local, days_of_week,
                        reachable, effective)
   VALUES ($1,'bedtime','20:30','21:00','{0,1,2,3,4,5,6}', true, '[2020-01-01,2099-01-01)')`,
  [CHILD]);
await admin.query(
  `INSERT INTO child_tz_interval (child_id, tz, valid, source)
   VALUES ($1, 'America/Chicago', tstzrange('2020-01-01', null), 'manual')`, [CHILD]);
await admin.query('COMMIT');

const edge = (o = {}) => ({ childId: CHILD, userId: DAD, role: 'guardian', scope: {},
  observerOnly: false, restricted: false, validFrom: '2020-01-01T00:00:00Z',
  validTo: null, expiresAt: null, closedAt: null, ladderStep: null, ...o });

// ===========================================================================
// A · childCtxFor — a real ChildCtx, loaded from Postgres
// ===========================================================================
{
  const ctx = await childCtxFor(pool, CHILD);
  check('A childCtxFor', 'a real child resolves', ctx !== null, 'true');
  check('A childCtxFor', 'homeTz round-trips', ctx?.homeTz, 'America/New_York');
  check('A childCtxFor', 'her tz interval overrides home_tz', ctx?.tzIntervals[0]?.tz,
    'America/Chicago');
  check('A childCtxFor', 'an open interval has a null end', ctx?.tzIntervals[0]?.end, 'null');
  check('A childCtxFor', 'day-parts round-trip', ctx?.dayParts.length, 1);
  check('A childCtxFor', 'day-part kind round-trips', ctx?.dayParts[0]?.kind, 'bedtime');
  check('A childCtxFor', 'daysOfWeek is a real array of 7', ctx?.dayParts[0]?.daysOfWeek.length, 7);
  check('A childCtxFor', 'reachable round-trips as a real boolean', ctx?.dayParts[0]?.reachable,
    'true');

  // A real child with no tz/day-part rows at all — honest empty arrays,
  // never a crash, never a guess.
  const bare = await childCtxFor(pool, NOCTX);
  check('A childCtxFor', 'a child with no tz rows gets an empty tzIntervals array',
    bare?.tzIntervals.length, 0);
  check('A childCtxFor', 'a child with no day-parts gets an empty dayParts array',
    bare?.dayParts.length, 0);

  // Honest absence: not a real child at all.
  const missing = await childCtxFor(pool, '00000000-0000-0000-0000-000000000000');
  check('A childCtxFor', 'a nonexistent child gets null, never a guess', missing, 'null');
}

// ===========================================================================
// A2 · the loaded interval bounds must be USABLE, not merely present
//
// Real bug, found by review and reproduced: childCtxFor() used to select
// `lower(valid)::text`, which Postgres renders as '2026-06-01 00:00:00+00' —
// a space instead of 'T', and a bare '+00' offset. Luxon's fromISO() rejects
// that shape (invalid DateTime, NaN millis), so resolveZone() silently found
// no matching interval and fell back to home_tz for essentially every real
// row. Every assertion in section A above passed anyway, because they only
// check that the tz string and a null end round-trip — never that the bounds
// can actually be resolved against an instant, which is the one thing the
// delivery gate, materialize() and the messaging pipeline all do with them.
// ===========================================================================
{
  const ctx = await childCtxFor(pool, CHILD);
  const parses = (s) => DateTime.fromISO(s, { zone: 'utc' }).isValid;
  check('A2 zone resolution', 'an open interval\'s start is a parseable ISO instant',
    parses(ctx?.tzIntervals[0]?.start), 'true');
  check('A2 zone resolution', 'resolveZone() over the LOADED intervals picks the interval tz, not the home_tz fallback',
    resolveZone(ctx.tzIntervals, DateTime.fromISO('2026-06-15T12:00:00Z', { zone: 'utc' }), ctx.homeTz),
    'America/Chicago');

  const b = await childCtxFor(pool, BOUNDED);
  check('A2 zone resolution', 'a bounded interval\'s start is a parseable ISO instant',
    parses(b?.tzIntervals[0]?.start), 'true');
  check('A2 zone resolution', 'a bounded interval\'s end is a parseable ISO instant',
    parses(b?.tzIntervals[0]?.end), 'true');
  const at = (iso) => DateTime.fromISO(iso, { zone: 'utc' });
  check('A2 zone resolution', 'inside the bounded stay, her zone is the interval tz',
    resolveZone(b.tzIntervals, at('2026-07-01T12:00:00Z'), b.homeTz), 'America/Los_Angeles');
  check('A2 zone resolution', 'after the bounded stay ends, she is back on home_tz',
    resolveZone(b.tzIntervals, at('2026-09-01T12:00:00Z'), b.homeTz), 'America/New_York');
  check('A2 zone resolution', 'the interval is half-open: its exact end instant is already outside it',
    resolveZone(b.tzIntervals, at('2026-08-15T00:00:00Z'), b.homeTz), 'America/New_York');
  check('A2 zone resolution', 'the interval\'s exact start instant is inside it',
    resolveZone(b.tzIntervals, at('2026-06-01T00:00:00Z'), b.homeTz), 'America/Los_Angeles');
}

// ===========================================================================
// B · persistCapturedMessage — captureMessage()'s `ok: true` output, as real
//     rows, with the seam (M1 in pipeline.test.mjs) intact end to end.
// ===========================================================================
{
  const ctx = await childCtxFor(pool, CHILD);
  const now = DateTime.fromISO('2026-08-11T18:00:00Z');
  const capture = captureMessage({
    childId: CHILD, senderId: DAD, senderRole: 'guardian',
    storageKey: 'device/reply-1', durationMs: 5300,
    targetLocalDate: null, daypart: 'bedtime', preserve: false,
  }, [edge()], ctx, now);
  check('B persist', 'captureMessage() itself accepts the fixture', capture.ok, 'true');

  const persisted = await persistCapturedMessage(pool, capture);
  check('B persist', 'a real artifact id comes back',
    typeof persisted.artifactId === 'string' && persisted.artifactId.length > 0, 'true');
  check('B persist', 'a real intent id comes back',
    typeof persisted.intentId === 'string' && persisted.intentId.length > 0, 'true');
  check('B persist', 'no batch was requested, so batchId is null', persisted.batchId, 'null');

  const artRows = await admin.query(
    `SELECT child_id, author_id, kind, storage_key, duration_ms, preserved, expires_at
       FROM media_artifact WHERE id = $1`, [persisted.artifactId]);
  check('B persist', 'exactly one media_artifact row landed', artRows.rows.length, 1);
  check('B persist', 'storage_key round-trips', artRows.rows[0]?.storage_key, 'device/reply-1');
  check('B persist', 'kind is video_msg', artRows.rows[0]?.kind, 'video_msg');
  check('B persist', 'author_id is the real sender', artRows.rows[0]?.author_id, DAD);

  const intentRows = await admin.query(
    `SELECT child_id, sender_id, payload_kind, payload_ref, policy, state, expires_at,
            batch_id
       FROM delivery_intent WHERE id = $1`, [persisted.intentId]);
  check('B persist', 'exactly one delivery_intent row landed', intentRows.rows.length, 1);
  check('B persist', 'payload_ref points at the artifact just inserted',
    intentRows.rows[0]?.payload_ref, persisted.artifactId);
  check('B persist', 'policy is at_daypart (no explicit date)', intentRows.rows[0]?.policy,
    'at_daypart');
  // G6: captureMessage() carries its materialize() probe on the intent, and
  // persist stores the row READY with that instant (no nightly sweep needed).
  check('B persist', 'state is ready: the capture-time probe is persisted (G6)', intentRows.rows[0]?.state, 'ready');
  check('B persist', 'persisted.state agrees', persisted.state, 'ready');
  const sched = await admin.query(
    `SELECT scheduled_at, materialized_tz, materialized_at FROM delivery_intent WHERE id = $1`, [persisted.intentId]);
  check('B persist', 'scheduled_at is the child-local bedtime (20:30 Central daylight = 01:30Z next day)',
    sched.rows[0].scheduled_at.toISOString(), '2026-08-12T01:30:00.000Z');
  check('B persist', 'materialized_tz and materialized_at are stamped',
    `${sched.rows[0].materialized_tz}/${sched.rows[0].materialized_at !== null}`, 'America/Chicago/true');
  // An intent WITHOUT a probe result (any other caller of persist) is still
  // stored pending, exactly as before, and left to the sweep.
  const bare = structuredClone(capture);
  delete bare.intent.scheduledAt; delete bare.intent.materializedTz;
  bare.artifact.storageKey = 'device/reply-bare';
  const pBare = await persistCapturedMessage(pool, bare);
  const bareRow = await admin.query(`SELECT state, scheduled_at FROM delivery_intent WHERE id = $1`, [pBare.intentId]);
  check('B persist', 'no probe on the intent -> stays pending with no scheduled_at',
    `${bareRow.rows[0].state}/${bareRow.rows[0].scheduled_at}`, 'pending/null');
  const same = structuredClone(capture);
  same.artifact.storageKey = 'device/reply-same-schedule';
  check('B persist', 'timed against the schedule still in force -> ready',
    (await persistCapturedMessage(pool, same, { timedWith: ctx })).state, 'ready');
  const stale = structuredClone(capture);
  stale.artifact.storageKey = 'device/reply-stale-schedule';
  check('B persist', 'the schedule was edited after the capture read it -> pending, for the sweep to re-time',
    (await persistCapturedMessage(pool, stale, { timedWith: { ...ctx, homeTz: 'Asia/Tokyo' } })).state, 'pending');
  const halfRow = structuredClone(capture);
  delete halfRow.intent.materializedTz;               // instant without a zone: not trusted
  halfRow.artifact.storageKey = 'device/reply-half';
  const pHalf = await persistCapturedMessage(pool, halfRow);
  check('B persist', 'a probe missing its zone is not trusted (stays pending)',
    (await admin.query(`SELECT state FROM delivery_intent WHERE id = $1`, [pHalf.intentId])).rows[0].state, 'pending');
  check('B persist', 'batch_id is null on the row too', intentRows.rows[0]?.batch_id, 'null');

  // THE SEAM, on real rows this time (pipeline.test.mjs's M1 proves the pure
  // computation; this proves it survived the round trip through Postgres).
  const aExp = DateTime.fromJSDate(artRows.rows[0].expires_at);
  const iExp = DateTime.fromJSDate(intentRows.rows[0].expires_at);
  check('B persist', 'the persisted artifact still outlives the persisted intent',
    aExp > iExp, 'true');
}

// ===========================================================================
// C · persistCapturedMessage with opts.newBatch — message banking's shape
// ===========================================================================
{
  const ctx = await childCtxFor(pool, CHILD);
  const now = DateTime.fromISO('2026-08-11T18:00:00Z');
  const capture = captureMessage({
    childId: CHILD, senderId: DAD, senderRole: 'guardian',
    storageKey: 'device/banked-1', durationMs: 4100,
    targetLocalDate: '2026-09-01', daypart: 'bedtime', preserve: true,
  }, [edge()], ctx, now);
  check('C batch', 'captureMessage() accepts the banked fixture', capture.ok, 'true');

  const persisted = await persistCapturedMessage(pool, capture, {
    newBatch: { label: 'Deployment Sep–Feb', reason: 'deployment', cadence: 'daily',
      startsLocal: '2026-09-01', endsLocal: '2027-02-28' },
  });
  check('C batch', 'a real batch id comes back', typeof persisted.batchId === 'string', 'true');

  const batchRows = await admin.query(
    `SELECT child_id, sender_id, label, reason, cadence, daypart
       FROM intent_batch WHERE id = $1`, [persisted.batchId]);
  check('C batch', 'exactly one intent_batch row landed', batchRows.rows.length, 1);
  check('C batch', 'label round-trips', batchRows.rows[0]?.label, 'Deployment Sep–Feb');
  check('C batch', 'daypart is carried from the intent, not hardcoded',
    batchRows.rows[0]?.daypart, 'bedtime');

  const intentRows = await admin.query(
    `SELECT batch_id FROM delivery_intent WHERE id = $1`, [persisted.intentId]);
  check('C batch', 'the delivery_intent row is filed under the new batch',
    intentRows.rows[0]?.batch_id, persisted.batchId);

  const artRows = await admin.query(
    `SELECT preserved, expires_at FROM media_artifact WHERE id = $1`, [persisted.artifactId]);
  check('C batch', 'a preserved artifact has no expiry, even through persistence',
    artRows.rows[0]?.expires_at, 'null');
  check('C batch', 'preserved flag round-trips true', artRows.rows[0]?.preserved, 'true');
}

// ===========================================================================
// D · a CHILD sender — db/migrations/0021_child_message_sender.sql. Proves
//     the identity is correctly RECORDED (real rows, real columns, via the
//     real NOSUPERUSER NOBYPASSRLS `pool` role — the same connection every
//     write above already used, not a superuser standing in for it) and
//     correctly ENFORCED (the CHECK constraints reject a bad row for EVERY
//     role, proven here as `admin`/superuser specifically so the assertion
//     is "even the strongest role cannot write this", not merely "the app
//     role's own queries happen not to try").
//
//     media_artifact/delivery_intent carry no row-level security at all
//     (confirmed: neither name appears in health_check's own `rls_unforced`
//     audit list built by 0008/0013/0014/0017/0018) — a real, pre-existing,
//     DEFERRED gap named in packages/db/src/pool.ts's own persistCaptured
//     Message() header, NOT something this migration or this suite closes.
//     There is no guardian-read RLS policy on these tables to test against;
//     the CHECK constraints below are the real enforcement mechanism this
//     migration actually adds, and what is tested here.
// ===========================================================================
{
  const ctx = await childCtxFor(pool, CHILD);
  const now = DateTime.fromISO('2026-08-11T18:00:00Z');
  const capture = captureMessage({
    childId: CHILD, senderRole: 'child', senderChildId: CHILD,
    storageKey: 'device/child-reply-1', durationMs: 3300,
    targetLocalDate: null, daypart: 'bedtime', preserve: false,
  }, [], ctx, now);   // empty edges — a child holds no edge to herself.
  check('D child sender', 'captureMessage() accepts her own capture', capture.ok, 'true');

  const persisted = await persistCapturedMessage(pool, capture);

  const artRows2 = await admin.query(
    `SELECT author_id, author_child_id FROM media_artifact WHERE id = $1`,
    [persisted.artifactId]);
  check('D child sender', 'author_id is null for a child-authored artifact',
    artRows2.rows[0]?.author_id, 'null');
  check('D child sender', 'author_child_id names the real sending child',
    artRows2.rows[0]?.author_child_id, CHILD);

  const intentRows2 = await admin.query(
    `SELECT sender_id, sender_child_id FROM delivery_intent WHERE id = $1`,
    [persisted.intentId]);
  check('D child sender', 'sender_id is null for a child-originated intent',
    intentRows2.rows[0]?.sender_id, 'null');
  check('D child sender', 'sender_child_id names the real sending child',
    intentRows2.rows[0]?.sender_child_id, CHILD);

  // ENFORCED, not just conventionally true — even a superuser INSERT is
  // refused by the CHECK constraints themselves, for every shape this
  // migration's header describes as unrepresentable.
  const rejects = async (sql, params) => {
    try { await admin.query(sql, params); return 'ALLOWED'; }
    catch (e) { return e.constraint ?? e.message; }
  };

  check('D child sender', 'a row naming BOTH author_id and author_child_id is refused',
    await rejects(
      `INSERT INTO media_artifact
         (child_id, author_id, author_child_id, kind, storage_key,
          captured_at, captured_tz, expires_at)
       VALUES ($1,$2,$3,'video_msg','x','2026-01-01T00:00:00Z','UTC',
               '2026-02-01T00:00:00Z')`,
      [CHILD, DAD, CHILD]),
    'author_is_one_kind');

  check('D child sender', "a row attributing a DIFFERENT child's artifact is refused",
    await rejects(
      `INSERT INTO media_artifact
         (child_id, author_child_id, kind, storage_key,
          captured_at, captured_tz, expires_at)
       VALUES ($1,$2,'video_msg','x','2026-01-01T00:00:00Z','UTC',
               '2026-02-01T00:00:00Z')`,
      [CHILD, NOCTX]),
    'child_author_is_self');

  check('D child sender', 'a delivery_intent naming NEITHER sender_id nor sender_child_id is refused',
    await rejects(
      `INSERT INTO delivery_intent
         (child_id, payload_kind, payload_ref, policy, target_daypart, expires_at)
       VALUES ($1,'video_msg',$2,'at_daypart','bedtime','2026-02-01T00:00:00Z')`,
      [CHILD, persisted.artifactId]),
    'sender_is_exactly_one_kind');

  check('D child sender', 'a delivery_intent naming BOTH sender_id and sender_child_id is refused',
    await rejects(
      `INSERT INTO delivery_intent
         (child_id, sender_id, sender_child_id, payload_kind, payload_ref,
          policy, target_daypart, expires_at)
       VALUES ($1,$2,$3,'video_msg',$4,'at_daypart','bedtime','2026-02-01T00:00:00Z')`,
      [CHILD, DAD, CHILD, persisted.artifactId]),
    'sender_is_exactly_one_kind');

  check('D child sender', "a delivery_intent attributing a DIFFERENT child's send is refused",
    await rejects(
      `INSERT INTO delivery_intent
         (child_id, sender_child_id, payload_kind, payload_ref,
          policy, target_daypart, expires_at)
       VALUES ($1,$2,'video_msg',$3,'at_daypart','bedtime','2026-02-01T00:00:00Z')`,
      [CHILD, NOCTX, persisted.artifactId]),
    'child_sender_is_self');

  // Message banking stays guardian-only (this migration's own header) —
  // persistCapturedMessage() fails loudly rather than reaching intent_
  // batch's raw NOT NULL violation when a child-originated capture is
  // (wrongly) asked to start a batch.
  let batchWithChildSender = 'ALLOWED';
  try {
    await persistCapturedMessage(pool, capture, {
      newBatch: { label: 'x', cadence: 'daily', startsLocal: '2026-09-01',
        endsLocal: '2026-09-02' },
    });
  } catch (e) { batchWithChildSender = e.message; }
  check('D child sender', 'a child-originated capture cannot start a batch',
    batchWithChildSender.includes('cannot start a batch'), 'true');
}

await admin.query(`DELETE FROM delivery_intent WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM media_artifact WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM intent_batch WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM day_part WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM child_tz_interval WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM guardianship WHERE child_id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM child WHERE id IN ($1, $2)`, [CHILD, NOCTX]);
await admin.query(`DELETE FROM child_tz_interval WHERE child_id = $1`, [BOUNDED]);
await admin.query(`DELETE FROM child WHERE id = $1`, [BOUNDED]);
await admin.query(`DELETE FROM app_user WHERE id = $1`, [DAD]);
await admin.end();
await pool.end();

let g = '';
for (const r of rows) { if (r.g !== g) { g = r.g; console.log(`\n${g}`); }
  console.log(`  ${r.ok ? 'PASS' : 'FAIL'}  ${r.n}` + (r.ok ? '' : `\n         expected ${r.e}, got ${r.a}`)); }
console.log(`\n${'-'.repeat(56)}\n${pass} passed, ${fail} failed\n`);
process.exit(fail === 0 ? 0 : 1);
