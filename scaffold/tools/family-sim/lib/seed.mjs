// Seeding + cleanup, done with a Postgres ADMIN connection.
//
// THIS IS ITSELF A FINDING (see gaps): the server has no sign-up, no
// family-creation and no child-creation route, so the accounts, children and
// guardianship edges cannot be created through the API. The harness inserts
// them with SQL, exactly the way server/seed-dev.mjs and every route test do.
// Everything after this point goes through the real server routes.
import { NS } from './families.mjs';

const OPEN = `tstzrange(now() - interval '1 year', null)`;

function localHMS(ms, tz) {
  const f = new Intl.DateTimeFormat('en-GB', { timeZone: tz, hour12: false, hour: '2-digit', minute: '2-digit', second: '2-digit' });
  return f.format(new Date(ms)).replace(/^24:/, '00:');
}

/**
 * A compressed "day" laid across REAL time. The server has no clock hook, so the
 * only way to cross day-part boundaries fast is to put the boundaries where the
 * real clock will be: virtual 15:00..21:30 maps onto [startMs, startMs + 6.5 * msPerVHour].
 */
export function dayPlan(startMs, msPerVHour) {
  const parts = [['after_school', 15, 17.5], ['dinner', 17.5, 19], ['wind_down', 19, 20.5], ['bedtime', 20.5, 21.5]];
  return { startMs, msPerVHour, parts,
    realAt: (vh) => startMs + (vh - 15) * msPerVHour,
    virtualAt: (ms) => 15 + (ms - startMs) / msPerVHour };
}
/**
 * The day_part rows a plan puts in ONE child's zone, as [kind, startsLocal, endsLocal, reachable].
 * Pure (no clock, no DB) so the test can sweep every minute of the day.
 *
 * A part that straddles the child's local midnight is written WRAPPED (starts_local > ends_local,
 * e.g. 23:56 -> 00:06). That is exactly how the product models it (0042's day_part_no_overlap
 * handles it, and materialize()/activeDayPart() read it by START time). This used to be SKIPPED
 * ("never write a bad range"), so for ~10 minutes a day per zone (for Europe/Stockholm in
 * winter: 21:56-22:05 UTC) the child had no bedtime and a bank-for-bedtime send answered
 * 400 daypart_undefined: a seeding bug in the sim, not a product bug.
 */
export function dayPartRows(plan, tz) {
  return plan.parts.map(([kind, a, b]) => {
    const s = localHMS(plan.realAt(a), tz);
    // End = start + the part's length as plain wall-clock arithmetic (mod 24h), NOT a second
    // zone lookup: on a DST fall-back night the second lookup can land BEFORE the start
    // (01:55 -> 01:05) and would make a bogus 23h range. Bedtime is wall-clock by design (0001).
    const [h, m, sec] = s.split(':').map(Number);
    const len = Math.round((b - a) * plan.msPerVHour / 1000);
    const end = (h * 3600 + m * 60 + sec + len) % 86400;
    const e = [Math.floor(end / 3600), Math.floor(end % 3600 / 60), end % 60]
      .map((n) => String(n).padStart(2, '0')).join(':');
    return [kind, s, e, kind !== 'dinner'];
  });
}
export const fmtVirtual = (vh) => {
  const h = Math.floor(vh), m = Math.floor((vh - h) * 60);
  return `${String(((h % 24) + 24) % 24).padStart(2, '0')}:${String(m).padStart(2, '0')}`;
};

export async function cleanup(admin, { userIds, childIds }) {
  const fks = (await admin.query(`
    SELECT c.conrelid::regclass::text AS tbl, a.attname AS col, c.confrelid::regclass::text AS ref
      FROM pg_constraint c
      JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
     WHERE c.contype = 'f' AND array_length(c.conkey, 1) = 1
       AND c.confrelid IN ('public.child'::regclass, 'public.app_user'::regclass)`)).rows;
  await admin.query('BEGIN');
  try {
    await admin.query(`SET LOCAL session_replication_role = replica`);   // no triggers / FK actions: exact, order-free delete
    // paired_device.target_id has no foreign key, so the loop below would never find these rows; they go first,
    // while the codes they came from still exist.
    await admin.query(`DELETE FROM paired_device WHERE target_id = ANY($1::uuid[])
      OR paired_via IN (SELECT id FROM device_pairing_code WHERE created_by = ANY($2::uuid[]))`, [[...childIds, ...userIds], userIds]);
    for (let pass = 0; pass < 2; pass++) {
      for (const f of fks) {
        const ids = f.ref === 'child' || f.ref === 'public.child' ? childIds : userIds;
        await admin.query(`DELETE FROM ${f.tbl} WHERE ${f.col} = ANY($1::uuid[])`, [ids]);
      }
    }
    await admin.query(`DELETE FROM child WHERE id = ANY($1::uuid[])`, [childIds]);
    await admin.query(`DELETE FROM app_user WHERE id = ANY($1::uuid[])`, [userIds]);
    await admin.query('COMMIT');
  } catch (e) { await admin.query('ROLLBACK'); throw e; }
}

/**
 * The local start/end of a day-part laid across real time. A part that would wrap the child's local midnight
 * (the window sits at "now + a few minutes", so this happens for about ten minutes a day in each timezone)
 * is clamped to end at the last second of the day instead of being dropped: dropping it left a family with no
 * bedtime part and made "a message banks" fail with daypart_undefined whenever CI ran near local midnight.
 * Returns null only when there is no room at all before midnight.
 */

export async function seedFamily(admin, fam, { plan = null } = {}) {
  for (const g of fam.guardians) {
    await admin.query(`INSERT INTO app_user (id, display_name, home_tz) VALUES ($1,$2,$3)`, [g.id, g.name, fam.tz]);
  }
  for (const k of fam.kids) {
    await admin.query(`INSERT INTO child (id, display_name, birth_date, home_tz) VALUES ($1,$2,$3,$4)`,
      [k.id, k.name, k.birthDate, fam.tz]);
    for (const g of fam.guardians) {
      await admin.query(`INSERT INTO guardianship (child_id, user_id, role, scope, valid) VALUES ($1,$2,'guardian','{}',${OPEN})`,
        [k.id, g.id]);
    }
    if (plan) {
      for (const [kind, s, e, reachable] of dayPartRows(plan, fam.tz)) {
        await admin.query(
          `INSERT INTO day_part (child_id, kind, starts_local, ends_local, days_of_week, reachable, effective)
           VALUES ($1,$2,$3,$4,'{0,1,2,3,4,5,6}', $5, '[2020-01-01,2099-01-01)')`,
          [k.id, kind, s, e, reachable]);
      }
    }
    if (fam.custody) {
      const d = (n) => new Date(Date.now() + n * 86400000).toISOString().slice(0, 10);
      await admin.query(
        `INSERT INTO custody_order (child_id, order_tz, pattern, anchor_local_date, exchange_time, effective_from)
         VALUES ($1,$2,'alternating_weeks',$3,'18:00',$4)`, [k.id, fam.tz, d(-3), d(-30)]);
    }
  }
  // One medication + one bag item on the first child: there is no create route for either (gap).
  const c0 = fam.kids[0].id;
  await admin.query(`INSERT INTO medication (id, child_id, name, dose, slots) VALUES ($1,$2,'Simdrops','1 tab','["am"]'::jsonb)`,
    [fam.medicationId, c0]);
  await admin.query(`INSERT INTO exchange_bag_item (id, child_id, label) VALUES ($1,$2,'sim-bag')`, [fam.bagItemId, c0]);
}

export const idSet = (fams) => ({
  userIds: fams.flatMap((f) => f.guardians.map((g) => g.id)),
  childIds: fams.flatMap((f) => f.kids.map((k) => k.id)),
});
export { NS };
