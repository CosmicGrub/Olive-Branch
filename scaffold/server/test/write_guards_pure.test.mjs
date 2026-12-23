/**
 * Write-path guards, pure (no database): a scripted pg pool answers each query, so what is checked is which
 * statements a route sends and what it answers.
 */
import { registerRoutes } from '../routes.mjs';

let pass = 0, fail = 0; const rows = [];
const check = (g, n, a, e) => { const ok = String(a) === String(e); ok ? pass++ : fail++;
  rows.push({ g, n, ok, a: String(a), e: String(e) }); };
const keepAlive = setInterval(() => {}, 1000);

const id = (n) => `${String(n).repeat(8)}-${String(n).repeat(4)}-4${String(n).repeat(3)}-8${String(n).repeat(3)}-${String(n).repeat(12)}`;
const DAD = id(1), MOM = id(2), KID = id(3), DEVICE = id(4);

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

let g = '';
for (const r of rows) { if (r.g !== g) { g = r.g; console.log(`\n${g}`); }
  console.log(`  ${r.ok ? 'PASS' : 'FAIL'}  ${r.n}` + (r.ok ? '' : `\n         expected ${r.e}, got ${r.a}`)); }
console.log(`\n${'-'.repeat(56)}\n${pass} passed, ${fail} failed\n`);
clearInterval(keepAlive);
process.exit(fail === 0 ? 0 : 1);
