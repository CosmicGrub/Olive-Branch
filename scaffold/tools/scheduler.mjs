#!/usr/bin/env node
/**
 * OLIVE BRANCH — scheduled-jobs runner.
 *
 * Three real, disclosed gaps this file closes, all pointing at the same root
 * cause ("no cron/scheduler exists anywhere in this repo yet"):
 *
 *   - MASTERFILE §20.2b, verbatim: "Still only a terminal/log signal: no cron
 *     job and no email/Slack/pager integration exists anywhere in this repo,
 *     and the script's own header says so" — about `tools/health-alert.mjs`.
 *     That script (real, tested, already wired into `tools/verify.sh`)
 *     detects and reports; nothing ever CALLED it on a schedule. This file is
 *     that caller, not a rewrite of its detection logic.
 *
 *   - `scaffold/README.md`'s own delivery-engine section: `materialize()`'s
 *     "future + undelivered only" invalidation guarantee
 *     (`packages/delivery-engine/src/materialize.ts`) is real and proven
 *     (`delivery.test.mjs`'s 37 probes) — but nothing in this repository ever
 *     CALLS it against real Postgres rows. This is not a cosmetic gap: every
 *     `delivery_intent` row is created `state='pending'` with `scheduled_at`
 *     left NULL (`persistCapturedMessage()`, `packages/db/src/pool.ts` —
 *     `captureMessage()` only calls `materialize()` to VALIDATE and derive
 *     retention, it never persists the result), and
 *     `db/migrations/0002_delivery_sweep.sql`'s own `invalidate_for_child()`
 *     resets an already-materialized row back to the same
 *     `pending`/`scheduled_at IS NULL` state on any zone/day-part change.
 *     `claim_due_intents()` (same migration) only ever claims `state='ready'`
 *     rows. Without something calling `materialize()` and writing the result
 *     back, a `pending` intent NEVER becomes `ready`, and NOTHING this
 *     product delivers would ever actually go out. That is the sweep below.
 *
 *   - A gap this file's own FIRST version (v0.49.43) missed entirely, found
 *     by a later gap-inventory pass: `packages/storage/src/storage.ts`'s
 *     `reap()` — real, tested, and stating the stakes in its own header
 *     ("Under the amended [COPPA] Rule the blob IS the regulated personal
 *     information... A reaper that deletes rows and leaves media is not a
 *     retention policy") — had zero production callers. So did its SQL half:
 *     `artifacts_due_for_reaping()` and `reap_tombstone`
 *     (`db/migrations/0004_auth_and_reaper.sql`), already wired into
 *     `health_check`'s `retention_breach` row
 *     (`db/migrations/0009_health_check_canonical.sql`) — the MONITORING
 *     existed and was already live; only the thing it would ever have
 *     anything to monitor was missing. See `runMediaReapSweep()` below.
 *
 * WHAT THIS FILE DOES NOT DO — same honesty discipline as health-alert.mjs's
 * own header:
 *   - Does not touch `materialize.ts`'s or `health-alert.mjs`'s own logic.
 *     Both are called exactly as they already exist.
 *   - (Closed since: the `deliver` job below, run by `deliver-loop` or by the
 *     server's in-process host `server/delivery_tick.mjs`, calls
 *     `expire_stale_intents()` then the rematerialize sweep then
 *     `claim_due_intents()`, so a `ready` intent now becomes `delivered` and
 *     visible in the child's inbox, and then sends one content-free
 *     `message_ready` push per child when a sender is supplied. There is ONE
 *     implementation of that worker (`runDeliverSweep`); the server host only
 *     adds a timer, a post-send nudge and a readiness signal around it.
 *     `end-stale-calls` ends abandoned call sessions.)
 *   - Does not resolve `on_event` targets. `childCtxFor()`
 *     (`packages/db/src/pool.ts`) never populates `ChildCtx.eventInstants`
 *     (no caller anywhere in this repo does), so an `on_event` intent's
 *     `materialize()` call always returns `{ok:false, reason:
 *     'unresolvable_event'}` here — same as it always has. Left `pending` for
 *     the next sweep, never expired, since that is a configuration gap, not
 *     a time-past one.
 *
 * ---------------------------------------------------------------- LOCKING --
 * Six named jobs (`rematerialize`, `reap-media`, `purge-challenges`,
 * `expiry-digest`, `backup`, `health-alert` -- see JOB_NAMES) can each
 * run at most once at a time, enforced with a real Postgres SESSION-level
 * advisory lock
 * (`pg_try_advisory_lock`), one dedicated connection held for the whole job,
 * keyed per job name (`hashtext('olive_branch_scheduler:' || jobName)`) so
 * the two jobs never contend with each other, only with a second, concurrent
 * invocation of THE SAME job.
 *
 * Chosen over a `scheduled_job_run` table + `UNIQUE(job_name, run_date)`
 * for one concrete reason: crash safety with no separate cleanup. A session-
 * level advisory lock is tied to the physical connection that took it —
 * Postgres releases it automatically the moment that connection closes, for
 * ANY reason, clean exit or a killed process alike. A `UNIQUE` row, by
 * contrast, needs its own "this job died without ever marking itself
 * finished" recovery logic (a stale `running` row past some timeout), or a
 * crashed run permanently wedges every future run of that job. The advisory
 * lock gets that property for free, at the cost of nothing this deployment
 * needs (no cross-run history — `tools/verify.sh`'s own stdout/stderr lines
 * from cron/Docker `logs` are this project's real audit trail for a
 * self-hosted single-family deployment, the same posture `health-alert.mjs`
 * already takes for its own output).
 *
 * ------------------------------------------------------------------- CLI --
 *   node tools/scheduler.mjs run rematerialize   # one sweep, then exit
 *   node tools/scheduler.mjs run reap-media      # one reap pass, then exit
 *   node tools/scheduler.mjs run purge-challenges # delete expired auth_challenge rows (P-08)
 *   node tools/scheduler.mjs run backup          # dump + encrypt? + prune 7d/4w + sync? (P-04; off unless BACKUP_DIR set)
 *   node tools/scheduler.mjs run health-alert    # one health check (+ stale-backup alarm), then exit
 *   node tools/scheduler.mjs run deliver         # one delivery tick: expire, rematerialize, claim
 *   node tools/scheduler.mjs run all             # every job above, in that order
 *   node tools/scheduler.mjs deliver-loop        # the delivery tick every DELIVERY_TICK_MS (default 30 s), forever
 *   node tools/scheduler.mjs loop                # runs `all` on a schedule, forever
 *
 * `loop` is what `docker-compose.dev.yml`'s new, opt-in `scheduler` service
 * runs — see that file and `scaffold/docs/scheduler.md` for how an operator
 * actually turns this on and why it defaults OFF.
 */
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, join } from 'node:path';
import { DateTime } from 'luxon';
import { existsSync, mkdirSync, readdirSync, unlinkSync } from 'node:fs';
import { createPool, withSystemSession, childCtxFor, purgeExpiredChallenges, endStaleCalls,
         adoptUntrackedBlobs, orphanedUploads, sweepOrphanedUpload, MEDIA_ORPHAN_AGE_HOURS }
  from '../packages/db/src/pool.mjs';
import { materialize, PAST_GRACE_MINUTES } from '../packages/delivery-engine/src/materialize.mjs';
import { notifyDevices } from '../packages/transport/src/notify.mjs';
import { FilesystemStorage, reap } from '../packages/storage/src/storage.mjs';
import { digestRecordFor, DIGEST_LEAD_DAYS } from '../packages/storage/src/retention.mjs';
import { encryptFile, pruneBackups, DEFAULT_DAILY_KEEP, DEFAULT_WEEKLY_KEEP } from './backup_lib.mjs';
import { sweepBackups } from '../server/family_backup.mjs';

const execFileAsync = promisify(execFile);
const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const HEALTH_ALERT_SCRIPT = join(REPO_ROOT, 'tools', 'health-alert.mjs');

// Same env-var override / same default root server/routes.mjs's own
// `defaultMediaStorage` uses (see that file's header) — this process needs
// to delete the SAME real blobs the server writes, not a second, divergent
// notion of where they live.
const MEDIA_STORAGE_ROOT = process.env.MEDIA_STORAGE_ROOT ?? join(REPO_ROOT, 'data', 'media');

// -------------------------------------------------------------- logging ---
// Same flat `key=value` shape as health-alert.mjs's own ALERT lines, so both
// scripts' output greps the same way from cron/Docker `logs`. Values with
// whitespace/quotes/`=` are wrapped in quotes (only `error=` messages ever
// need this in practice).
function fmt(fields) {
  return Object.entries(fields).map(([k, v]) => {
    if (v === null || v === undefined) return `${k}=`;
    const s = String(v);
    return /[\s"=]/.test(s) ? `${k}="${s.replace(/"/g, "'")}"` : `${k}=${s}`;
  }).join(' ');
}
function logLine(fields) { console.log(fmt({ scope: 'scheduler', ...fields })); }
function errLine(fields) { console.error(fmt({ scope: 'scheduler', ...fields })); }

// -------------------------------------------------------- advisory lock ---
const LOCK_NAMESPACE = 'olive_branch_scheduler';

/**
 * Runs `fn` while holding a real session-level `pg_try_advisory_lock` keyed
 * by `jobName`, on a connection dedicated to this call for its whole
 * duration. Returns `{ locked: false }` immediately (never calls `fn`) if
 * another session already holds this job's lock. A rejection from `fn`
 * propagates to the caller AFTER the lock is released (the inner `finally`
 * below always unlocks first) — this function never swallows a job error.
 */
export async function withJobLock(pool, jobName, fn) {
  const client = await pool.connect();
  const lockKey = `${LOCK_NAMESPACE}:${jobName}`;
  // A checked-out pg client has no 'error' listener of its own; a DB restart
  // while a long job holds this lock connection would otherwise raise an
  // unhandled 'error' event and kill the scheduler (P-01 follow-up).
  let lockConnErr;
  const onClientError = (e) => { lockConnErr = lockConnErr ?? e; };
  client.on?.('error', onClientError);
  try {
    const { rows } = await client.query(
      `SELECT pg_try_advisory_lock(hashtext($1)::bigint) AS locked`, [lockKey]);
    if (!rows[0].locked) return { locked: false };
    try {
      const result = await fn();
      return { locked: true, result };
    } finally {
      await client.query(`SELECT pg_advisory_unlock(hashtext($1)::bigint)`, [lockKey]);
    }
  } finally {
    client.removeListener?.('error', onClientError);
    client.release(lockConnErr);
  }
}

// ------------------------------------------------------- rematerialize ----
export const DEFAULT_REMATERIALIZE_BATCH = 500;

/**
 * The nightly (or on-demand) rematerialization sweep: every `delivery_intent`
 * row still `state='pending'` — freshly created and never yet resolved, OR
 * reset there by `invalidate_for_child()`'s own zone/day-part trigger — gets
 * a real `materialize()` call against a real `ChildCtx` loaded from Postgres
 * (`childCtxFor()`, cached per child within one sweep so a batch of 50
 * siblings' intents costs one `childCtxFor()` call per CHILD, not per row).
 *
 * Per intent:
 *   - `materialize()` ok  → `state='ready'`, `scheduled_at`/`materialized_tz`/
 *     `materialized_at` written. This is the row `claim_due_intents()`
 *     (0002_delivery_sweep.sql) can finally see.
 *   - `already_expired` / `target_in_past` → `state='expired'`. Genuinely
 *     unrecoverable (COPPA §10.1's own retention window, or an explicitly
 *     dated `on_local_date`/`at_instant`/`on_event` target that's fallen
 *     more than `PAST_GRACE_MINUTES` behind `now` — see materialize.ts's own
 *     comment on why that grace window exists and what it's for).
 *   - any other skip reason (`daypart_undefined`, `no_reachable_window`,
 *     `unresolvable_event`) → left `pending`, retried next sweep. These are
 *     CONFIGURATION gaps (no day-part/availability data yet, or an
 *     unresolvable event id), not time-past ones — expiring them would
 *     permanently lose a message a guardian could still fix by adding the
 *     missing day-part.
 *
 * Every write is a compare-and-swap (`WHERE id = $1 AND state = 'pending'`),
 * mirroring `claim_due_intents()`'s own reasoning: this sweep already can't
 * overlap ITSELF (the advisory lock above), but a CAS is cheap insurance
 * against any other future writer of this table, not just this one.
 */
export async function runRematerializeSweep(pool, opts = {}) {
  const now = opts.now ?? DateTime.utc();
  const batchLimit = opts.batchLimit ?? DEFAULT_REMATERIALIZE_BATCH;

  // target_instant/expires_at are `timestamptz` — a bare `::text` cast
  // renders Postgres's default space-separated DateStyle ("2026-08-24
  // 01:44:28+00"), not ISO-8601, and materialize.ts's own `Intent` type
  // documents both fields as "ISO instant" and parses them with Luxon's
  // `DateTime.fromISO()`, which silently returns an Invalid DateTime (never
  // throws) for that format — every `<=`/`<` comparison against it is then
  // always false, so the already_expired/target_in_past guards never fire.
  // Reproduced live and fixed 2026-08-24 (round-5 engineering-systems
  // review). `to_char(... AT TIME ZONE 'UTC', ...)` is this codebase's own
  // established fix for the identical class of bug — see pool.ts's
  // `loadMessageChain()` doing the same for `message_log.at`.
  // target_local_date is a plain DATE column; DATE is unaffected by
  // DateStyle's timestamp formatting and `::text` already yields a real
  // 'YYYY-MM-DD' string, so it is left as-is.
  const pendingRows = await withSystemSession(pool, (q) => q(
    `SELECT id, child_id, policy,
            to_char(target_instant AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') AS target_instant,
            target_daypart, target_local_date::text AS target_local_date,
            target_event_id, batch_seq,
            to_char(expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') AS expires_at
       FROM delivery_intent
      WHERE state = 'pending'
      ORDER BY created_at
      LIMIT $1`,
    [batchLimit],
  ));

  let materialized = 0, expired = 0, stillPending = 0, skippedRows = 0, errored = 0;
  const ctxCache = new Map();

  for (const row of pendingRows) {
    // S-D20 -- ONE bad row must never abort the sweep for every other family.
    // An invalid time-zone name used to throw inside resolveWallClock and the
    // exception unwound the whole loop: nothing after that row was
    // materialised, on this run or any later one, until someone found it. Each
    // row is now isolated; a failure is counted, logged with the row's ids and
    // left `pending` (a retry next sweep, never expired -- the cause is data,
    // not time), and the job reports `errored` so it cannot go unnoticed.
    try {
    let ctx = ctxCache.get(row.child_id);
    if (ctx === undefined) {
      ctx = await childCtxFor(pool, row.child_id);
      ctxCache.set(row.child_id, ctx);
    }
    if (!ctx) {
      // Should be unreachable — child_id is `REFERENCES child(id) ON DELETE
      // CASCADE`, so a delivery_intent row cannot outlive its child. Handled
      // defensively anyway (an honest skip + a warning line) rather than
      // letting one bad row crash the whole sweep.
      skippedRows++;
      errLine({ event: 'warn', job: 'rematerialize', reason: 'missing_child_ctx',
        intent_id: row.id, child_id: row.child_id, at: DateTime.utc().toISO() });
      continue;
    }

    const intent = {
      id: row.id, childId: row.child_id, policy: row.policy, state: 'pending',
      expiresAt: row.expires_at,
      targetInstant: row.target_instant ?? undefined,
      targetDaypart: row.target_daypart ?? undefined,
      targetLocalDate: row.target_local_date ?? undefined,
      targetEventId: row.target_event_id ?? undefined,
      batchSeq: row.batch_seq ?? undefined,
    };

    const result = materialize(intent, ctx, now);

    if (result.ok) {
      const updated = await withSystemSession(pool, (q) => q(
        `UPDATE delivery_intent
            SET state = 'ready', scheduled_at = $2::timestamptz,
                materialized_tz = $3, materialized_at = now()
          WHERE id = $1 AND state = 'pending'
          RETURNING id`,
        [row.id, result.scheduledAt.toUTC().toISO(), result.tz],
      ));
      if (updated.length) materialized++; else stillPending++;
      continue;
    }

    if (result.reason === 'already_expired' || result.reason === 'target_in_past') {
      const updated = await withSystemSession(pool, (q) => q(
        `UPDATE delivery_intent SET state = 'expired'
          WHERE id = $1 AND state = 'pending' RETURNING id`,
        [row.id],
      ));
      if (updated.length) expired++; else stillPending++;
      continue;
    }

    stillPending++;
    } catch (e) {
      errored++;
      errLine({ event: 'row_error', job: 'rematerialize', intent_id: row.id,
        child_id: row.child_id, error: String(e?.message ?? e).slice(0, 300),
        at: DateTime.utc().toISO() });
    }
  }

  return {
    scanned: pendingRows.length, materialized, expired, stillPending, skippedRows, errored,
    batchLimitHit: pendingRows.length === batchLimit,
  };
}

// --------------------------------------------------------------- deliver ----
export const DEFAULT_DELIVER_BATCH = 200;
/**
 * A `ready` row whose instant passed more than the engine's grace ago (the worker was down)
 * goes back to `pending`, so the rematerialize step applies materialize()'s own lateness
 * policy: "next bedtime" rolls forward, a dated night expires. Without this the restart
 * would deliver every missed night at once. An `immediate` message is still wanted late,
 * and a deceased child's rows stay exactly as they are (section 18.3).
 */
async function requeueOverdueReady(pool, now) {
  await withSystemSession(pool, (q) => q(
    `UPDATE delivery_intent d SET state = 'pending', scheduled_at = NULL, materialized_at = NULL
      WHERE d.state = 'ready' AND d.policy <> 'immediate'
        AND d.scheduled_at < $1::timestamptz - make_interval(mins => $2::int)
        AND NOT EXISTS (SELECT 1 FROM child c WHERE c.id = d.child_id AND c.deceased_at IS NOT NULL)`,
    [now.toUTC().toISO(), PAST_GRACE_MINUTES]));
}

/**
 * The DELIVERY WORKER -- the step that, until this existed, nothing in the
 * running system performed (G1): a captured message sat `pending` or `ready`
 * forever and the child's inbox, which shows only `delivered`/`opened` rows,
 * stayed empty. One tick, in this order:
 *
 *   1. expire_stale_intents()  -- anything undelivered past its retention
 *      window is closed rather than delivered late (COPPA 10.1).
 *      Then rows that became overdue while no worker ran go back to pending
 *      (requeueOverdueReady), so step 2 applies the engine's lateness policy.
 *   2. runRematerializeSweep() -- pending rows (never resolved, or reset by a
 *      zone/day-part change) get their delivery instant, so a bedtime edit
 *      re-times a queued message within one tick instead of at 03:00 UTC.
 *   3. claim_due_intents(n)    -- ready rows whose instant has arrived move to
 *      `delivered` (FOR UPDATE SKIP LOCKED + compare-and-swap, so two workers
 *      never double-deliver). The child app reads by polling its inbox; this
 *      is the moment a row becomes visible to her.
 *
 *   4. push (only when `opts.notify` is supplied) -- one content-free
 *      `message_ready` per child that just received something, best effort:
 *      a push failure never undoes a delivery. The payload carries an opaque
 *      intent id and the kind and NOTHING else (no sender, count, caption or
 *      time; child-safety P1-P11), and notify.mjs applies sendGuard() and the
 *      asleep/school gate on top, so a sleeping child's lock screen never
 *      lights. The app stays offline-first: it still learns of a message by
 *      polling its inbox, push only shortens the wait. With `opts.deferPush`
 *      the pushes are returned as `out.sendPushes()` instead of sent, so
 *      runDeliverPass() can send them outside the job lock. No push provider is
 *      configured by default (FCM needs the owner's Firebase project), in which
 *      case notify reports a per-device config result and nothing is sent.
 *
 * Every step is independent: a failure in one is reported and does not stop
 * the next, because a stuck rematerialize must never block delivery of rows
 * that are already ready.
 */
export async function runDeliverSweep(pool, opts = {}) {
  const now = opts.now ?? DateTime.utc();
  const limit = opts.limit ?? DEFAULT_DELIVER_BATCH;
  const out = { expired: 0, rematerialized: null, delivered: 0, ids: [], children: [], errors: [],
                pushed: 0, pushFailed: 0, silent: 0, noDevice: 0 };

  try {
    const r = await withSystemSession(pool, (q) => q(`SELECT expire_stale_intents() AS n`));
    out.expired = r[0]?.n ?? 0;
  } catch (e) { out.errors.push(`expire: ${String(e?.message ?? e).slice(0, 200)}`); }

  try {
    await requeueOverdueReady(pool, now);
    out.rematerialized = await runRematerializeSweep(pool, { now, batchLimit: opts.rematerializeLimit });
    if (out.rematerialized.errored > 0) out.errors.push(`rematerialize: ${out.rematerialized.errored} row(s) errored`);
  } catch (e) { out.errors.push(`rematerialize: ${String(e?.message ?? e).slice(0, 200)}`); }

  try {
    const claimed = await withSystemSession(pool, (q) => q(
      `SELECT id, child_id FROM claim_due_intents($1)`, [limit]));
    out.delivered = claimed.length;
    out.ids = claimed.map((r) => r.id);
    out.children = [...new Set(claimed.map((r) => r.child_id))];
    // One push per child however many messages landed; the ref is the newest intent id.
    // DELIVERY_PUSH=off keeps the delivery and skips this step (a server with no Firebase
    // project still delivers; the child finds the message when she opens the app).
    if (opts.notify && (opts.env ?? process.env).DELIVERY_PUSH !== 'off') {
      const newest = new Map();
      for (const r of claimed) newest.set(r.child_id, r.id);
      const send = () => pushDelivered(pool, opts.notify, [...newest], out, opts.pushBudgetMs);
      if (opts.deferPush) out.sendPushes = send; else await send();
    }
  } catch (e) { out.errors.push(`claim: ${String(e?.message ?? e).slice(0, 200)}`); }

  return out;
}

/** The longest one pass may spend on pushes: it must end inside the delivery container's 15 s stop grace
 *  (docker-compose.prod.yml). */
export const DEFAULT_PUSH_BUDGET_MS = 10_000;
// Google or Apple being slow for one child must not make every other child wait in line.
const PUSH_CONCURRENCY = 8;
/** Nothing went wrong: her quiet hours, no push-capable device, or a server with no provider set up. */
const SILENT_PUSH_CODES = new Set(['gated_quiet_hours', 'no_push_capability', 'fcm_config_missing', 'apns_config_missing']);

/** Sends one `message_ready` per [childId, intentId], `budgetMs` in total, and counts the outcomes into `out`. Never throws. */
async function pushDelivered(pool, notify, targets, out, budgetMs = DEFAULT_PUSH_BUDGET_MS) {
  let next = 0, settled = 0, timeUp = false, timer;
  const worker = async () => {
    while (!timeUp && next < targets.length) {
      const [childId, intentId] = targets[next++];
      let kind;
      try {
        const results = await notify(pool, { childId }, {
          kind: 'message_ready', ref: intentId, collapseKey: 'message_ready' });
        if (results.some((x) => x.ok)) kind = 'pushed';
        else if (results.length === 0) kind = 'noDevice';
        // notifyDevices() returns provider errors as results, it does not throw them
        else if (results.some((x) => !SILENT_PUSH_CODES.has(x.code))) kind = 'pushFailed';
        else kind = 'silent'; // delivered, not woken
      } catch { kind = 'pushFailed'; } // the message is already delivered; a push error is not a delivery error
      if (!timeUp) { out[kind]++; settled++; }
    }
  };
  await Promise.race([
    Promise.all(Array.from({ length: PUSH_CONCURRENCY }, worker)),
    new Promise((resolve) => { timer = setTimeout(resolve, budgetMs); }),
  ]);
  clearTimeout(timer);
  timeUp = true;
  out.pushFailed += targets.length - settled;
}

/**
 * The sweep as a host runs it: the database steps under the `deliver` lock, the pushes after the lock
 * is given back. The network is not under our control, and while the lock is held no other worker can
 * deliver anything to any child. Same return shape as withJobLock().
 */
export async function runDeliverPass(pool, opts = {}, sweep = runDeliverSweep) {
  const out = await withJobLock(pool, 'deliver', () => sweep(pool, { ...opts, deferPush: true }));
  if (out.locked && out.result.sendPushes) {
    await out.result.sendPushes();
    delete out.result.sendPushes;
  }
  return out;
}

// ------------------------------------------------------- end-stale-calls ---
/**
 * A call whose clients crashed never hits /end, and its room stayed joinable
 * (every /join mints a fresh token) for ever. This ends every call still live
 * past CALL_MAX_AGE_MINUTES (default 240) with reason 'stale'; callSessionFor()
 * refuses to hand a join token for such a session even before this runs.
 */
export async function runEndStaleCallsJob(pool, opts = {}) {
  return { ended: await endStaleCalls(pool, opts.maxAgeMinutes) };
}

// ------------------------------------------------------ sweep-orphan-media -
/**
 * S-B8: POST .../media writes a blob before any message exists, and a capture
 * that is never sent used to live on disk forever (an unreferenced photo of a
 * child is a retention exposure; reap-media works from media_artifact rows and
 * never sees it). This job (1) adopts blobs the media_upload ledger has never
 * heard of (uploads from before migration 0041) so they start a 24 h clock,
 * then (2) deletes every ledger blob older than `olderThanHours` that no
 * media_artifact row references: blob first, then its ledger row, so a failed
 * blob delete leaves a visible row to retry (the same order reap() uses).
 */
export async function runOrphanMediaSweep(pool, storage, opts = {}) {
  const olderThanHours = opts.olderThanHours ?? MEDIA_ORPHAN_AGE_HOURS;
  const limit = opts.limit ?? 500;
  const adopted = await adoptUntrackedBlobs(pool, await storage.list('children/'));
  const keys = await orphanedUploads(pool, olderThanHours, limit);
  const out = { adopted, examined: keys.length, blobsDeleted: 0, blobsAlreadyGone: 0,
                rowsDeleted: 0, failed: [] };
  for (const key of keys) {
    try {
      const gone = await sweepOrphanedUpload(pool, key, (k) => storage.delete(k));
      if (!gone) continue; // a message attached it since the list was read
      if (gone.existed) out.blobsDeleted++; else out.blobsAlreadyGone++;
      out.rowsDeleted++;
    } catch (e) {
      out.failed.push(key); // row kept: retried next sweep
    }
  }
  return out;
}

// -------------------------------------------------------------- reap-media -
export const DEFAULT_REAP_BATCH = 500;

/**
 * The retention reaper this codebase already fully built and never called.
 * `packages/storage/src/storage.ts`'s own header states the stakes plainly:
 * "Under the amended [COPPA] Rule the blob IS the regulated personal
 * information — voiceprints, face templates, audio. A reaper that deletes
 * rows and leaves media is not a retention policy." `reap()` itself (blob
 * first, then row — see its own doc comment for why that order is the only
 * discoverable-failure one) has been real and tested since before this pass,
 * exercised only against a fake in-memory `ReaperDb` in
 * `packages/api/test/stack.test.mjs`. So has the SQL side: migration 0004
 * added `artifacts_due_for_reaping()` (a partial index on `media_artifact
 * (expires_at) WHERE preserved = false` sized exactly for this query) and
 * `reap_tombstone` (a blob whose delete failed, kept for retry — the row it
 * points at stays undeleted on purpose, so the media stays discoverable);
 * migration 0009 wired `reap_tombstone` into `health_check`'s own
 * `retention_breach` row, which `tools/health-alert.mjs` already alerts on.
 * Every piece existed except the one that matters most: something that
 * actually calls `artifacts_due_for_reaping()` on a schedule. This is that
 * caller — the third job below, alongside `rematerialize`/`health-alert`.
 *
 * The `ReaperDb` implementation here is intentionally thin, mirroring
 * `runRematerializeSweep()`'s own direct-SQL style in this same file rather
 * than adding a fourth `pool.ts` export for three one-line queries this
 * scheduler is the only caller of.
 */
export async function runMediaReapSweep(pool, storage, opts = {}) {
  const now = opts.now ?? DateTime.utc().toJSDate();
  const limit = opts.limit ?? DEFAULT_REAP_BATCH;

  const db = {
    // `_now` is intentionally unused here — `artifacts_due_for_reaping()`
    // filters on the database's own real `now()`, not a value this process
    // could inject, which is the correct choice for a production sweep (no
    // client/server clock skew to reason about). `reap()`'s own belt-and-
    // braces `expiresAt > now` re-check, below, still runs against the
    // real `now` this function was called with either way.
    async dueForReaping(_now, lim) {
      // Same to_char(... AT TIME ZONE 'UTC', ...) idiom runRematerializeSweep
      // uses above and pool.ts's loadMessageChain() uses too — a bare
      // `expires_at::text` renders Postgres's space-separated DateStyle, not
      // ISO-8601. reap()'s own `new Date(c.expiresAt)` re-check (storage.ts)
      // happens to parse that format correctly under Node's current V8
      // engine, but that is an implementation-defined leniency, not a
      // guarantee — this codebase already paid once to learn not to rely on
      // it (see runRematerializeSweep's own comment above), so it is not
      // relied on twice.
      return withSystemSession(pool, (q) => q(
        `SELECT artifact_id AS "artifactId", storage_key AS "storageKey",
                preserved,
                to_char(expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') AS "expiresAt"
           FROM artifacts_due_for_reaping($1)`,
        [lim],
      ));
    },
    async deleteArtifactRow(id) {
      const deleted = await withSystemSession(pool, (q) => q(
        `DELETE FROM media_artifact WHERE id = $1 RETURNING id`, [id],
      ));
      return deleted.length > 0;
    },
    async tombstone(id, key, error) {
      await withSystemSession(pool, (q) => q(
        `INSERT INTO reap_tombstone (artifact_id, storage_key, error)
              VALUES ($1, $2, $3)
         ON CONFLICT (artifact_id) DO UPDATE
           SET attempts = reap_tombstone.attempts + 1,
               last_attempt = now(),
               error = EXCLUDED.error`,
        [id, key, error],
      ));
    },
  };

  return reap(db, storage, now, limit);
}

// ----------------------------------------------------------- health-alert -
/**
 * `tools/health-alert.mjs` is a standalone top-level script — importing it
 * would run its whole body immediately (including its own `process.exit()`
 * calls) inside THIS process, not a callable function. Run as a real
 * subprocess instead, exactly the way `tools/verify.sh` and
 * `packages/db/test/health_alert.test.mjs` already invoke it — this file
 * adds a caller, not a second copy of its detection logic.
 */
export async function runHealthAlertSubprocess(databaseUrl) {
  try {
    const { stdout, stderr } = await execFileAsync(process.execPath, [HEALTH_ALERT_SCRIPT], {
      env: { ...process.env, DATABASE_URL: databaseUrl },
    });
    return { exitCode: 0, stdout, stderr };
  } catch (e) {
    return {
      exitCode: typeof e.code === 'number' ? e.code : 1,
      stdout: e.stdout ?? '',
      stderr: e.stderr ?? String(e.message ?? e),
    };
  }
}

// ------------------------------------------------------ purge-challenges ---
/**
 * P-08: auth_challenge rows (WebAuthn ceremony nonces) were never deleted --
 * see pool.ts's purgeExpiredChallenges() for what counts as expired.
 */
export async function runPurgeChallengesJob(pool, opts = {}) {
  return { removed: await purgeExpiredChallenges(pool, opts.graceMs) };
}

// --------------------------------------------------------- sweep-backups ---
/**
 * Encrypted family backup housekeeping (migration 0054, MASTERFILE 7.22): unfinished uploads that ran out
 * of time give their bytes back, restore requests nobody finished lapse (with a notice), and a set-aside
 * version whose recovery window has ended finally has its bytes purged. It never touches a live version or
 * one still inside its window (the database triggers would refuse anyway).
 */
export async function runSweepBackupsJob(pool, opts = {}) {
  return sweepBackups(pool, opts.now ?? new Date());
}

// ---------------------------------------------------------- expiry-digest ---
export const DEFAULT_DIGEST_BATCH = 5000;
export const DIGEST_KEEP_DAYS = 30;

/**
 * S-D2 -- MASTERFILE §16.2 #5: material that is NOT covered by the standing
 * preservation rule (a child's incidental capture, a call clip, a message a
 * guardian explicitly sent unpreserved) must surface to a guardian BEFORE it
 * is deleted. packages/storage's expiringSoon()/DIGEST_LEAD_DAYS (14 days)
 * had no consumer at all; this is the consumer.
 *
 * It ONLY RECORDS. Per child it builds the pure digest (retention.ts
 * digestRecordFor) from the unpreserved artifacts expiring inside the lead
 * window and inserts one expiry_digest row (migration 0044) when that exact set
 * has not been recorded before -- so the nightly run is idempotent and an
 * unchanged set is not re-recorded every night. Nothing is pushed or sent: a
 * notifier or a guardian screen reads the rows; wiring a push is separate,
 * parked work. Rows older than DIGEST_KEEP_DAYS past their last expiry are
 * purged (the artifacts they describe are gone by then).
 *
 * One child's failure is counted and logged, never allowed to stop the others
 * (S-D20).
 */
export async function runExpiryDigestJob(pool, opts = {}) {
  const now = opts.now ?? new Date();
  const leadDays = opts.leadDays ?? DIGEST_LEAD_DAYS;
  const limit = opts.batchLimit ?? DEFAULT_DIGEST_BATCH;

  let scanned = 0, children = 0, recorded = 0, unchanged = 0, errored = 0;
  const record = async (childId, list) => {
    children++;
    try {
      const rec = digestRecordFor(childId,
        list.sort((a, b) => a.expiresAt.localeCompare(b.expiresAt)), now, leadDays);
      if (!rec) { unchanged++; return; }
      const inserted = await withSystemSession(pool, (q) => q(
        `INSERT INTO expiry_digest
           (child_id, lead_days, item_count, earliest_expiry, latest_expiry, digest_key, digest)
         VALUES ($1, $2, $3, $4::timestamptz, $5::timestamptz, $6, $7::jsonb)
         ON CONFLICT (child_id, digest_key) DO NOTHING
         RETURNING id`,
        [childId, rec.leadDays, rec.itemCount, rec.earliestExpiry, rec.latestExpiry,
         rec.key, JSON.stringify(rec.digest)],
      ));
      if (inserted.length) recorded++; else unchanged++;
    } catch (e) {
      errored++;
      errLine({ event: 'row_error', job: 'expiry-digest', child_id: childId,
        error: String(e?.message ?? e).slice(0, 300), at: DateTime.utc().toISO() });
    }
  };

  // Every qualifying row is read, a page at a time, in child order. A page can end in the middle of a child, so her
  // rows are held until the next child (or the end) shows that all of them have arrived: a digest is of the whole set.
  let after = null, childId = null, list = [];
  for (;;) {
    const page = await withSystemSession(pool, (q) => q(
      `SELECT id, child_id, kind,
              to_char(captured_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') AS captured_at,
              preserved,
              to_char(expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') AS expires_at
         FROM media_artifact
        WHERE NOT preserved AND expires_at IS NOT NULL
          AND expires_at > $1::timestamptz
          AND expires_at <= $1::timestamptz + make_interval(days => $2::int)
          AND ($4::uuid IS NULL OR (child_id, id) > ($4::uuid, $5::uuid))
        ORDER BY child_id, id
        LIMIT $3`,
      [now.toISOString(), leadDays, limit, after?.child_id ?? null, after?.id ?? null],
    ));
    for (const a of page) {
      if (a.child_id !== childId) {
        if (list.length) await record(childId, list);
        childId = a.child_id; list = [];
      }
      list.push({ id: a.id, kind: a.kind, capturedAt: a.captured_at, preserved: a.preserved, expiresAt: a.expires_at });
    }
    scanned += page.length;
    if (page.length < limit) break;
    after = page[page.length - 1];
  }
  if (list.length) await record(childId, list);

  const purged = await withSystemSession(pool, (q) => q(
    `DELETE FROM expiry_digest
      WHERE latest_expiry < $1::timestamptz - make_interval(days => $2::int)
      RETURNING id`,
    [now.toISOString(), DIGEST_KEEP_DAYS],
  ));

  return { scanned, children, recorded, unchanged, errored, purged: purged.length };
}

// ----------------------------------------------------------------- backup ---
const BACKUP_DB_SCRIPT = join(REPO_ROOT, 'tools', 'backup-db.sh');
const BACKUP_MEDIA_SCRIPT = join(REPO_ROOT, 'tools', 'backup-media.sh');

function positiveInt(raw, fallback) {
  const n = Number(raw);
  return Number.isInteger(n) && n > 0 ? n : fallback;
}

/**
 * P-04: the nightly backup, for real. Everything is driven by the operator's
 * environment and NOTHING is invented here:
 *
 *   BACKUP_DIR                  where backups live. Unset => this job is OFF
 *                               (reported as `skipped reason=not_configured`,
 *                               never a failure -- a dev/CI database must not
 *                               alarm about a backup it never promised).
 *   BACKUP_DATABASE_URL         connection string for the dump. Must be the
 *                               backup_reader role (db/migrations/0022): a
 *                               plain app_owner dump fails on FORCE-RLS tables.
 *                               Unset => `skipped reason=no_database_url`.
 *   MEDIA_STORAGE_ROOT          if this directory exists, media is archived too
 *                               (tools/backup-media.sh). BACKUP_MEDIA=0 opts out.
 *   BACKUP_ENCRYPTION_PASSPHRASE  optional: AES-256-GCM encrypt every new file
 *                               at rest (tools/backup_lib.mjs; decrypt with
 *                               tools/backup-decrypt.mjs). Lose it, lose the
 *                               backups -- by design, see the runbook.
 *   BACKUP_SYNC_COMMAND         optional: a shell command run AFTER a good
 *                               backup + prune to push BACKUP_DIR off the host
 *                               (rclone/rsync/aws s3 sync -- the operator's own
 *                               tool and credentials). cwd = BACKUP_DIR; env
 *                               BACKUP_DIR and BACKUP_NEW_FILES (newline-
 *                               separated) are set. Its failure fails the job
 *                               (so the next health-alert/exit code sees it)
 *                               but never deletes the local backup.
 *   BACKUP_DAILY_KEEP / BACKUP_WEEKLY_KEEP   retention (default 7 / 4).
 *
 * The dump itself is tools/backup-db.sh (pg_dump -Fc into a .partial file,
 * 100-byte floor, rename on success) -- so `pg_dump` (version-matched to the
 * server) must exist where the scheduler runs. See docs/backup-and-restore.md.
 * Retention runs only AFTER a new backup succeeded, so a failing night never
 * eats the history it is supposed to be protecting.
 */
export async function runBackupJob(env = process.env, opts = {}) {
  const dir = env.BACKUP_DIR;
  if (!dir) return { status: 'skipped', reason: 'not_configured' };
  const dbUrl = env.BACKUP_DATABASE_URL;
  if (!dbUrl) return { status: 'skipped', reason: 'no_database_url' };
  mkdirSync(dir, { recursive: true });

  const before = new Set(readdirSync(dir));
  const scriptEnv = { ...env, DATABASE_URL: dbUrl };
  const runScript = opts.runScript ?? ((script, args) => execFileAsync('bash', [script, ...args], { env: scriptEnv }));
  const errors = [];

  try {
    await runScript(BACKUP_DB_SCRIPT, [dir]);
  } catch (e) {
    // pg_dump failed: report, change nothing (no prune, no sync).
    return { status: 'failed', stage: 'dump', error: String(e.stderr || e.message || e).trim().slice(-500) };
  }

  const mediaRoot = env.MEDIA_STORAGE_ROOT;
  if (env.BACKUP_MEDIA !== '0' && mediaRoot && existsSync(mediaRoot)) {
    try { await runScript(BACKUP_MEDIA_SCRIPT, [mediaRoot, dir]); }
    catch (e) { errors.push(`media: ${String(e.stderr || e.message || e).trim().slice(-300)}`); }
  }

  const created = readdirSync(dir).filter((f) => !before.has(f) && !f.endsWith('.partial'));
  const newFiles = [];
  const passphrase = env.BACKUP_ENCRYPTION_PASSPHRASE;
  for (const f of created) {
    if (passphrase && !f.endsWith('.enc')) {
      try {
        await encryptFile(join(dir, f), join(dir, `${f}.enc`), passphrase);
        unlinkSync(join(dir, f)); // never leave the plaintext beside its ciphertext
        newFiles.push(`${f}.enc`);
      } catch (e) {
        errors.push(`encrypt ${f}: ${e.message}`);
        // keep the plaintext rather than lose the backup; flagged as an error
        newFiles.push(f);
      }
    } else newFiles.push(f);
  }

  const plan = pruneBackups(dir, {
    daily: positiveInt(env.BACKUP_DAILY_KEEP, DEFAULT_DAILY_KEEP),
    weekly: positiveInt(env.BACKUP_WEEKLY_KEEP, DEFAULT_WEEKLY_KEEP),
  });

  let synced = null;
  if (env.BACKUP_SYNC_COMMAND) {
    try {
      await execFileAsync('sh', ['-c', env.BACKUP_SYNC_COMMAND], {
        cwd: dir, timeout: positiveInt(env.BACKUP_SYNC_TIMEOUT_MS, 30 * 60 * 1000),
        env: { ...env, BACKUP_DIR: dir, BACKUP_NEW_FILES: newFiles.join('\n') },
      });
      synced = true;
    } catch (e) {
      synced = false;
      errors.push(`sync: ${String(e.stderr || e.message || e).trim().slice(-300)}`);
    }
  }

  return {
    status: errors.length ? 'failed' : 'ok', stage: errors.length ? 'post' : undefined,
    files: newFiles, pruned: plan.prune, kept: plan.keep.length, synced,
    encrypted: Boolean(passphrase), error: errors.length ? errors.join('; ') : undefined,
  };
}

// --------------------------------------------------------- job registry ---
export const JOB_NAMES = ['rematerialize', 'deliver', 'end-stale-calls', 'reap-media', 'sweep-orphan-media', 'purge-challenges', 'sweep-backups', 'expiry-digest', 'backup', 'health-alert'];

// One real FilesystemStorage instance, constructed once — same convention
// as HEALTH_ALERT_SCRIPT above. `runNamedJob`'s `storage` param exists
// mainly so packages/db/test/scheduler.test.mjs can inject an isolated
// MemoryStorage/FilesystemStorage rather than sharing this process-wide one.
const defaultMediaStorage = new FilesystemStorage(MEDIA_STORAGE_ROOT);

/**
 * Runs one named job under its own advisory lock, with structured
 * start/end/skip/failure logging. Never throws — a job failure (a thrown
 * error, a non-zero health-alert exit, a lock already held by another
 * invocation) is reported in the return value and in the log lines, so a
 * caller running several jobs in sequence can keep going and still report an
 * honest overall exit code at the end.
 */
export async function runNamedJob(pool, databaseUrl, jobName, storage = defaultMediaStorage, opts = {}) {
  const startedAt = DateTime.utc();
  // `quiet` is for the delivery loop, which ticks every ~30 s: a start line per
  // tick would bury every other line in `docker logs`. Failures still log.
  if (!opts.quiet) logLine({ event: 'start', job: jobName, at: startedAt.toISO() });

  let lockResult;
  try {
    // deliver takes its own lock: its pushes are sent after the lock is released.
    if (jobName === 'deliver') lockResult = await runDeliverPass(pool, { notify: opts.notify ?? notifyDevices });
    else lockResult = await withJobLock(pool, jobName, async () => {
      if (jobName === 'rematerialize') return runRematerializeSweep(pool, {});
      if (jobName === 'end-stale-calls') return runEndStaleCallsJob(pool, {});
      if (jobName === 'reap-media') return runMediaReapSweep(pool, storage, {});
      if (jobName === 'sweep-orphan-media') return runOrphanMediaSweep(pool, storage, {});
      if (jobName === 'purge-challenges') return runPurgeChallengesJob(pool, {});
      if (jobName === 'sweep-backups') return runSweepBackupsJob(pool, {});
      if (jobName === 'expiry-digest') return runExpiryDigestJob(pool, {});
      if (jobName === 'backup') return runBackupJob(process.env, {});
      if (jobName === 'health-alert') return runHealthAlertSubprocess(databaseUrl);
      throw new Error(`unknown job: ${jobName}`);
    });
  } catch (e) {
    const durationMs = DateTime.utc().diff(startedAt).as('milliseconds').toFixed(0);
    errLine({ event: 'end', job: jobName, status: 'failed', duration_ms: durationMs,
      error: e.message ?? String(e), at: DateTime.utc().toISO() });
    return { ok: false, skipped: false };
  }

  if (!lockResult.locked) {
    if (!opts.quiet) logLine({ event: 'skip_already_running', job: jobName, at: DateTime.utc().toISO() });
    // A skip is expected, benign behavior under real contention — not a
    // failure. See db/test suite below, section B, for the proof that
    // exactly one of two concurrent invocations does the real work while
    // the other lands here.
    return { ok: true, skipped: true };
  }

  const durationMs = DateTime.utc().diff(startedAt).as('milliseconds').toFixed(0);

  if (jobName === 'rematerialize') {
    const r = lockResult.result;
    logLine({
      event: 'end', job: jobName, status: 'ok', duration_ms: durationMs,
      scanned: r.scanned, materialized: r.materialized, expired: r.expired,
      still_pending: r.stillPending, skipped_rows: r.skippedRows, errored: r.errored,
      batch_limit_hit: r.batchLimitHit, at: DateTime.utc().toISO(),
    });
    // A sweep that isolated one or more bad rows still did everything it
    // could, but it is not "ok": the exit code must say a row needs a human.
    return { ok: r.errored === 0, skipped: false };
  }

  if (jobName === 'deliver') {
    const r = lockResult.result;
    const ok = r.errors.length === 0;
    // A quiet tick is the normal state of a deployment between messages and
    // runs every ~30 s, so it is not logged -- only ticks that did something,
    // or failed, are. "Did something" is a CHANGE (delivered, expired, re-timed,
    // errored), never "looked at": rows that stay pending (no bedtime defined
    // yet, an on-event row whose event has not happened) are re-scanned every
    // tick and would otherwise log every tick until they expire. A scan that
    // hit its batch limit is logged: a backlog that large is worth a line.
    const rm = r.rematerialized ?? {};
    const busy = r.delivered > 0 || r.expired > 0 || (rm.materialized ?? 0) > 0 ||
      (rm.expired ?? 0) > 0 || (rm.errored ?? 0) > 0 || rm.batchLimitHit === true;
    if (busy || !ok) {
      (ok ? logLine : errLine)({
        event: 'end', job: jobName, status: ok ? 'ok' : 'failed', duration_ms: durationMs,
        delivered: r.delivered, children: r.children.length, expired: r.expired,
        pushed: r.pushed, silent: r.silent, no_device: r.noDevice, push_failed: r.pushFailed,
        scanned: r.rematerialized?.scanned ?? 0, materialized: r.rematerialized?.materialized ?? 0,
        ...(ok ? {} : { error: r.errors.join('; ') }), at: DateTime.utc().toISO(),
      });
    }
    return { ok, skipped: false };
  }

  if (jobName === 'end-stale-calls') {
    logLine({ event: 'end', job: jobName, status: 'ok', duration_ms: durationMs,
      ended: lockResult.result.ended, at: DateTime.utc().toISO() });
    return { ok: true, skipped: false };
  }

  if (jobName === 'reap-media') {
    const r = lockResult.result;
    // A non-empty `tombstoned` list is not itself a job failure — it means
    // `reap()` correctly left an undeletable row in place rather than
    // losing track of its blob (see reap()'s own doc comment on why that
    // order is the only discoverable-failure one). `retention_breach`
    // (migration 0004/0009) is what escalates a tombstone that's still
    // unresolved a day later into a real health-alert breach; logged here
    // as `status: 'ok'` either way, with the count visible for an operator
    // tailing logs to notice a pattern before it reaches that threshold.
    logLine({
      event: 'end', job: jobName, status: 'ok', duration_ms: durationMs,
      examined: r.examined, blobs_deleted: r.blobsDeleted,
      // blobs_already_gone (reap()'s own ReapResult field, added by this
      // project's own post-tier audit) — a real, distinct operational
      // signal, not merged into blobs_deleted: a real spike here means
      // storage.delete() resolved false rather than actually deleting
      // anything, which is exactly the symptom of this process being
      // pointed at the wrong storage root (the docker-compose gap that same
      // audit found and fixed) rather than proof retention is working.
      blobs_already_gone: r.blobsAlreadyGone,
      rows_deleted: r.rowsDeleted, tombstoned: r.tombstoned.length,
      skipped_preserved: r.skippedPreserved, refused_no_clock: r.refusedNoClock,
      at: DateTime.utc().toISO(),
    });
    return { ok: true, skipped: false };
  }

  if (jobName === 'sweep-orphan-media') {
    const r = lockResult.result;
    logLine({
      event: 'end', job: jobName, status: r.failed.length ? 'partial' : 'ok', duration_ms: durationMs,
      adopted: r.adopted, examined: r.examined, blobs_deleted: r.blobsDeleted,
      blobs_already_gone: r.blobsAlreadyGone, rows_deleted: r.rowsDeleted,
      failed: r.failed.length, at: DateTime.utc().toISO(),
    });
    return { ok: true, skipped: false };
  }

  if (jobName === 'purge-challenges') {
    logLine({
      event: 'end', job: jobName, status: 'ok', duration_ms: durationMs,
      removed: lockResult.result.removed, at: DateTime.utc().toISO(),
    });
    return { ok: true, skipped: false };
  }

  if (jobName === 'sweep-backups') {
    const r = lockResult.result;
    logLine({
      event: 'end', job: jobName, status: 'ok', duration_ms: durationMs, vaults: r.vaults,
      expired_uploads: r.expiredUploads, purged_versions: r.purgedVersions, freed_bytes: r.freedBytes,
      expired_restores: r.expiredRestores, at: DateTime.utc().toISO(),
    });
    return { ok: true, skipped: false };
  }

  if (jobName === 'expiry-digest') {
    const r = lockResult.result;
    logLine({
      event: 'end', job: jobName, status: r.errored ? 'partial' : 'ok', duration_ms: durationMs,
      scanned: r.scanned, children: r.children, recorded: r.recorded, unchanged: r.unchanged,
      errored: r.errored, purged: r.purged,
      at: DateTime.utc().toISO(),
    });
    return { ok: r.errored === 0, skipped: false };
  }

  if (jobName === 'backup') {
    const r = lockResult.result;
    if (r.status === 'skipped') {
      logLine({ event: 'end', job: jobName, status: 'skipped', reason: r.reason,
        duration_ms: durationMs, at: DateTime.utc().toISO() });
      return { ok: true, skipped: true };
    }
    const ok = r.status === 'ok';
    (ok ? logLine : errLine)({
      event: 'end', job: jobName, status: r.status, stage: r.stage, duration_ms: durationMs,
      files: r.files?.length, pruned: r.pruned?.length, kept: r.kept,
      encrypted: r.encrypted, synced: r.synced, error: r.error, at: DateTime.utc().toISO(),
    });
    return { ok, skipped: false };
  }

  // health-alert
  const r = lockResult.result;
  const ok = r.exitCode === 0;
  const logger = ok ? logLine : errLine;
  logger({
    event: 'end', job: jobName, status: ok ? 'ok' : 'breach', exit_code: r.exitCode,
    duration_ms: durationMs, at: DateTime.utc().toISO(),
  });
  if (!ok && r.stderr) {
    // health-alert.mjs's own real ALERT lines, passed through verbatim so
    // an operator reading `docker logs` sees exactly what it would have
    // printed running standalone — not summarized or re-worded here.
    for (const line of r.stderr.trim().split('\n')) errLine({ event: 'detail', job: jobName, line });
  }
  return { ok, skipped: false };
}

/** Runs every job in JOB_NAMES, in sequence. Non-zero-worthy if ANY job
 * failed OR reported a real breach — a health breach on a LIVE deployment's
 * database is exactly the kind of thing an operator's cron/Docker-exit-code
 * monitoring needs surfaced, unlike tools/verify.sh's own deliberately softer
 * treatment of the same script against a fresh, disposable CI database (see
 * verify.sh's own comment on why a breach there doesn't gate its exit code —
 * a different concern, a fresh database that is never expected to breach,
 * versus this file watching a real, live one). */
export async function runAll(pool, databaseUrl) {
  let allOk = true;
  for (const name of JOB_NAMES) {
    const r = await runNamedJob(pool, databaseUrl, name);
    if (!r.ok) allOk = false;
  }
  return allOk;
}

// ------------------------------------------------------------------ loop --
function msUntilNextRun(hourUtc) {
  const now = DateTime.utc();
  let next = now.set({ hour: hourUtc, minute: 0, second: 0, millisecond: 0 });
  if (next <= now) next = next.plus({ days: 1 });
  return next.diff(now).as('milliseconds');
}

// Sleeps in short chunks rather than one long setTimeout, so a SIGTERM
// (`docker compose stop`'s default ~10s grace period before SIGKILL) is
// noticed within ~2s instead of the loop blocking a real shutdown for up to
// a full day.
async function interruptibleSleep(totalMs, isStopping) {
  const CHUNK_MS = 2000;
  let remaining = totalMs;
  while (remaining > 0 && !isStopping()) {
    await new Promise((resolve) => setTimeout(resolve, Math.min(CHUNK_MS, remaining)));
    remaining -= CHUNK_MS;
  }
}

/**
 * Runs `all` on a schedule, forever, until SIGTERM/SIGINT. Real loop
 * (sleep + invoke), not a cron daemon — see this file's own header /
 * scaffold/docs/scheduler.md for why that's the simpler, genuinely-correct
 * choice for a Compose stack: no second base image, no separate mechanism
 * for getting `DATABASE_URL` into a cron job's environment (cron does not
 * inherit the container's environment by default — a well-known footgun),
 * one process, one set of logs `docker compose logs` already shows.
 *
 * Default schedule: once daily at `SCHEDULER_HOUR_UTC` (default 3, i.e.
 * 03:00 UTC — late night in every US timezone this product's own MASTERFILE
 * day-part examples use). `SCHEDULER_INTERVAL_MS`, if set, overrides the
 * daily schedule with a fixed interval instead — for an operator who wants a
 * tighter cadence, and for exercising the loop itself quickly without
 * waiting for a real UTC midnight.
 */
export async function loop(pool, databaseUrl) {
  const intervalOverrideMs = process.env.SCHEDULER_INTERVAL_MS
    ? Number(process.env.SCHEDULER_INTERVAL_MS) : null;
  const hourUtc = Number(process.env.SCHEDULER_HOUR_UTC ?? 3);

  let stopping = false;
  const stop = () => { stopping = true; };
  process.on('SIGTERM', stop);
  process.on('SIGINT', stop);

  logLine({
    event: 'loop_start',
    schedule: intervalOverrideMs ? `every_${intervalOverrideMs}ms` : `daily_${hourUtc}:00_utc`,
  });

  while (!stopping) {
    const sleepMs = intervalOverrideMs ?? msUntilNextRun(hourUtc);
    await interruptibleSleep(sleepMs, () => stopping);
    if (stopping) break;
    await runAll(pool, databaseUrl);
  }
  logLine({ event: 'loop_stop' });
}

// ----------------------------------------------------------- deliver loop --
export const DEFAULT_DELIVER_TICK_MS = 30_000;
export const MIN_DELIVER_TICK_MS = 5_000;

/**
 * The delivery worker's own loop, separate from `loop` above on purpose.
 * `loop` runs EVERY job (backup, health-alert, orphan sweeps...) once a day,
 * and its SCHEDULER_INTERVAL_MS override would run all of them on every tick.
 * Delivery needs the opposite: one cheap job, often. `DELIVERY_TICK_MS`
 * (default 30 s, floor 5 s) sets the cadence; a message becomes visible to
 * the child within one tick of its bedtime.
 *
 * A tick that throws is logged and the loop carries on -- a worker that dies
 * on one bad tick is a worker that silently stops delivering.
 */
export function deliverTickMsFromEnv(env = process.env) {
  const raw = Number(env.DELIVERY_TICK_MS ?? DEFAULT_DELIVER_TICK_MS);
  return Number.isFinite(raw) ? Math.max(MIN_DELIVER_TICK_MS, raw) : DEFAULT_DELIVER_TICK_MS;
}

export async function deliverLoop(pool, databaseUrl, opts = {}) {
  const tickMs = opts.tickMs !== undefined
    ? (Number.isFinite(Number(opts.tickMs)) ? Math.max(MIN_DELIVER_TICK_MS, Number(opts.tickMs)) : DEFAULT_DELIVER_TICK_MS)
    : deliverTickMsFromEnv(process.env);
  let stopping = false;
  const stop = () => { stopping = true; };
  process.on('SIGTERM', stop);
  process.on('SIGINT', stop);
  logLine({ event: 'deliver_loop_start', tick_ms: tickMs });
  while (!stopping) {
    try {
      await runNamedJob(pool, databaseUrl, 'deliver', undefined, { quiet: true });
    } catch (e) {
      errLine({ event: 'deliver_tick_error', error: String(e?.message ?? e).slice(0, 300) });
    }
    await interruptibleSleep(tickMs, () => stopping);
  }
  process.off('SIGTERM', stop);
  process.off('SIGINT', stop);
  logLine({ event: 'deliver_loop_stop' });
}

// -------------------------------------------------------------------- CLI -
function usage() {
  console.error(`usage: node tools/scheduler.mjs run <${JOB_NAMES.join('|')}|all>`);
  console.error('       node tools/scheduler.mjs loop');
  console.error('       node tools/scheduler.mjs deliver-loop');
}

async function main() {
  const [, , cmd, arg] = process.argv;
  const DATABASE_URL = process.env.DATABASE_URL || process.env.ADMIN_DATABASE_URL;
  if (!DATABASE_URL) {
    console.error('DATABASE_URL (or ADMIN_DATABASE_URL) required');
    process.exit(2);
  }
  const pool = createPool(DATABASE_URL);

  if (cmd === 'run') {
    if (arg !== 'all' && !JOB_NAMES.includes(arg)) {
      usage();
      await pool.end();
      process.exit(2);
    }
    const ok = arg === 'all'
      ? await runAll(pool, DATABASE_URL)
      : (await runNamedJob(pool, DATABASE_URL, arg)).ok;
    await pool.end();
    process.exit(ok ? 0 : 1);
  } else if (cmd === 'loop') {
    await loop(pool, DATABASE_URL);
    await pool.end();
    process.exit(0);
  } else if (cmd === 'deliver-loop') {
    await deliverLoop(pool, DATABASE_URL);
    await pool.end();
    process.exit(0);
  } else {
    usage();
    await pool.end();
    process.exit(2);
  }
}

const isMain = process.argv[1]
  ? import.meta.url === pathToFileURL(process.argv[1]).href
  : false;
if (isMain) {
  main().catch((e) => { console.error(e); process.exit(2); });
}
