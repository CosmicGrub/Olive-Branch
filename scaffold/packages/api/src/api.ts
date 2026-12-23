import { createServer, type IncomingMessage, type ServerResponse } from 'node:http';
import { readSession, issueSession, SESSION_TTL_MS, type VerifiedPrincipal, type SessionSecret } from '../../auth/src/auth.ts';
import { can, type Edge, type Action } from '../../family-graph/src/authorize.ts';
import { sweep } from '../../globalaudit/src/globalaudit.ts';

/**
 * MASTERFILE §7 — the API layer.
 *
 * The engines are pure and portless by design, so this is wiring. The wiring is
 * nonetheless where the security properties are either preserved or thrown away,
 * so three rules are enforced structurally rather than by convention:
 *
 *  A1  Every route declares its required `Action`. A route with no declared
 *      action cannot be registered — there is no "public by default".
 *  A2  The session context (`app.role`, `app.child_id`, `app.user_id`) is set
 *      ONLY from the verified principal, inside the transaction, by the handler
 *      wrapper. A handler never receives a raw connection.
 *  A3  `childId` is read from the PATH and authorized against the caller's
 *      edges. It is never taken from a body, a query string, or a header, all of
 *      which are attacker-controlled in the same way.
 */

/**
 * The raw request-body cap BOTH real HTTP entry points enforce — this
 * class's own `listen()` below, and server/index.mjs's own hand-rolled
 * `createServer` (which calls `Api.handle()` directly, never `listen()`,
 * but must refuse an oversized body the identical way rather than being a
 * second, independently-configured copy of the same number — see that
 * file's own import of this constant).
 *
 * §20.2b's storage-wiring pass is what raised this from a flat, uncommented
 * `2_000_000`: routes.mjs's homework-capture route already flagged that
 * number as a real constraint on a base64-encoded PHOTO ("limits a base64-
 * encoded photo to roughly 1.5MB of real image bytes"); a base64-encoded
 * VIDEO — POST .../media, this same pass's new upload route — needs
 * meaningfully more headroom, not a silent truncation. Base64 inflates
 * bytes by 4/3, so 40MiB of request-body characters (base64 is pure ASCII,
 * so "characters" and "bytes" are the same count here) admits roughly 30MB
 * of real recorded bytes before the connection is refused — generous for a
 * short video message, still a real, finite ceiling rather than "however
 * much RAM happens to be free." `MAX_REQUEST_BODY_BYTES` env var overrides
 * it for a deployment that genuinely needs a different number; an invalid
 * or missing value falls back to this default rather than parsing to NaN
 * (NaN > anything is always false, which would silently disable the cap
 * entirely).
 */
const DEFAULT_MAX_REQUEST_BODY_BYTES = 40 * 1024 * 1024;
export const MAX_REQUEST_BODY_BYTES = (() => {
  const raw = Number(process.env.MAX_REQUEST_BODY_BYTES);
  return Number.isFinite(raw) && raw > 0 ? raw : DEFAULT_MAX_REQUEST_BODY_BYTES;
})();

/**
 * P-08 -- the body cap for a caller who has NOT proven a session: the three
 * raw /v1/auth/* login routes in server/index.mjs, every `noSessionRequired`
 * route, and any request whose Bearer token fails verification. A login
 * challenge, an assertion or an invite-accept body is a few hundred bytes to
 * a few KB; 16 KiB leaves generous headroom while closing "an anonymous
 * caller can make the server buffer 40 MiB". `MAX_UNAUTH_BODY_BYTES`
 * overrides; invalid/missing falls back (same NaN-disables-the-cap guard as
 * above).
 */
const DEFAULT_MAX_UNAUTH_BODY_BYTES = 16 * 1024;
export const MAX_UNAUTH_BODY_BYTES = (() => {
  const raw = Number(process.env.MAX_UNAUTH_BODY_BYTES);
  return Number.isFinite(raw) && raw > 0 ? raw : DEFAULT_MAX_UNAUTH_BODY_BYTES;
})();

export type BodyRead = { ok: true; body: string } | { ok: false; reason: 'too_large' | 'aborted' };

/**
 * P-05 -- read a request body byte-exactly. The previous `raw += chunk` on
 * Buffer chunks decoded each chunk to a string SEPARATELY, so any multi-byte
 * UTF-8 sequence split across a chunk boundary became U+FFFD (reproduced
 * with a 200,008-character 'é' body). Here chunks are collected as Buffers,
 * the cap counts BYTES (not UTF-16 code units, which under-count non-ASCII
 * by up to 4x), and the body is decoded exactly once at the end.
 *
 * Oversized: stops buffering the moment the cap is crossed (or up front when
 * a truthful Content-Length already exceeds it) and resolves
 * `{ ok: false, reason: 'too_large' }`; the caller answers 413 and closes.
 */
export function readRequestBody(req: IncomingMessage, maxBytes: number): Promise<BodyRead> {
  return new Promise((resolve) => {
    const declared = Number(req.headers['content-length']);
    if (Number.isFinite(declared) && declared > maxBytes) {
      resolve({ ok: false, reason: 'too_large' });
      return;
    }
    const chunks: Buffer[] = [];
    let bytes = 0;
    let settled = false;
    const finish = (r: BodyRead) => {
      if (settled) return;
      settled = true;
      req.off('data', onData); req.off('end', onEnd); req.off('error', onError);
      resolve(r);
    };
    const onData = (c: Buffer | string) => {
      const buf = typeof c === 'string' ? Buffer.from(c, 'utf8') : c;
      bytes += buf.length;
      if (bytes > maxBytes) { chunks.length = 0; finish({ ok: false, reason: 'too_large' }); return; }
      chunks.push(buf);
    };
    const onEnd = () => finish({ ok: true, body: Buffer.concat(chunks).toString('utf8') });
    // A client that aborts mid-body must not be processed as if the body
    // were complete (a truncated JSON/base64 body is not what was sent).
    const onError = () => finish({ ok: false, reason: 'aborted' });
    req.on('data', onData); req.on('end', onEnd); req.on('error', onError);
    req.on('aborted', onError);
  });
}

export type Method = 'GET' | 'POST' | 'PATCH' | 'PUT' | 'DELETE';

export interface Ctx {
  /**
   * Null ONLY for a route that sets `noSessionRequired: true` below — every
   * other route is guaranteed a real, verified principal by the time its
   * handler runs (A2). A `noSessionRequired` handler must not assume it is
   * ever non-null; it authorizes the caller some other way entirely (e.g.
   * a random id in the path standing in for a credential, matching
   * `identityScopedByHandler`'s "the handler does its own check" posture).
   */
  principal: VerifiedPrincipal | null;
  childId: string | null;
  params: Record<string, string>;
  body: any;
  query: URLSearchParams;
  db: DbPort;
  /** Request headers (lower-cased by Node). Used by routes that take a step-up PIN in a header (GET/DELETE have no body). */
  headers: Record<string, string | undefined>;
}

export interface SiblingLinkRow {
  childA: string;
  childB: string;
  contactAllowed: boolean;
}

export interface DbPort {
  edgesFor(userId: string): Promise<Edge[]>;
  withSession<T>(p: VerifiedPrincipal, fn: (q: Query) => Promise<T>): Promise<T>;
  /**
   * §5.14 — the sibling_link row for exactly this pair, or null if none
   * exists. Used only by the game-sync table-open route's own authorization
   * step (packages/game-sync/src/table.ts's `canOpenTable`) — never a
   * traversal path into guardianship access (see that module's own header).
   */
  siblingLinkFor?(childA: string, childB: string): Promise<SiblingLinkRow | null>;
  /**
   * device-pairing-provisioning design spec — checked in `handle()` below
   * for every session that carries a `deviceId` claim (only sessions minted
   * via POST /v1/device-pairing/redeem ever do). Fails CLOSED on an
   * unresolvable device id (deleted row, which nothing in this schema ever
   * does, or a malformed id) — same discipline every other security decision
   * in this codebase already takes on a DB lookup (attemptPinFor,
   * verifyAssertion, ...): "device not found" must never read as "device not
   * revoked."
   */
  isDeviceRevoked(deviceId: string): Promise<boolean>;
  /**
   * Optional richer answer (migration 0056): 'paused' is a device a grown-up marked as lost; 'pin_required' is a
   * found device whose owner has not yet shown their PIN once (reproof_required, same reason
   * refreshPairedDeviceSession() already refuses a refresh for it). When a port provides it, it is what `handle()`
   * asks; a port that does not (a test double) keeps the revoked-or-not behaviour.
   */
  deviceStanding?(deviceId: string): Promise<'active' | 'paused' | 'revoked' | 'pin_required'>;
}
export type Query = (sql: string, params?: unknown[]) => Promise<any[]>;

export interface Route {
  method: Method;
  /** '/v1/children/:childId/messages' */
  path: string;
  /** A1 — mandatory. `null` means identity-only (no child scope). */
  action: Action | null;
  /** Requires live escalation (§8.3). */
  escalated?: boolean;
  /**
   * A1's own escape hatch, and the ONLY one. `action: null` on a `:childId`
   * path is normally refused at registration below — a null action there is
   * indistinguishable from a route that forgot to call `can()`. The WebAuthn/
   * PIN identity routes (server/routes.mjs's kiosk-pin/verify) are a real,
   * narrow exception: the question they answer is "is this session literally
   * THIS exact child", which has nothing to do with a guardianship edge and
   * everything to do with the raw session-vs-path identity match `can()` was
   * never built to answer (a child holds no edge to herself). Setting this
   * to `true` is a promise enforced nowhere but in these words: the handler
   * performs its own `principal.childId !== childId` (or equivalent) check
   * as its very first line, unconditionally, before touching anything else.
   */
  identityScopedByHandler?: boolean;
  /**
   * Opt-out of the A2 outer `db.withSession()` wrapper for a handler that
   * never touches the injected `q` at all — it does every read/write itself,
   * against its OWN, differently-scoped session(s) (see server/routes.mjs's
   * kiosk-pin/verify: it must check PIN hashes as each individual guardian's
   * own session, never as the calling child's, so the outer session can never
   * be the right one for it to use), or has real, possibly slow, CPU/IO work
   * that doesn't touch Postgres at all (homework OCR — see
   * packages/homework/src/capture-route.ts, registered in
   * server/routes.mjs) — holding a pooled Postgres connection open, idle,
   * for the whole duration of a multi-second tesseract.js recognize() call
   * wastes a connection every concurrent capture needs, for no benefit: A1
   * (declared action) and A3 (childId from path) are enforced above, BEFORE
   * this flag is even consulted, so authorization is unaffected either way.
   *
   * Real, confirmed bug this closes: `this.db.withSession()` checks out ONE
   * connection from the shared pg.Pool and holds it for the handler's entire
   * lifetime (see packages/db/src/pool.ts's withSession()). A handler that
   * ignores that connection and instead calls its own pool-scoped accessors
   * checks out a SECOND connection from the SAME bounded pool while the first
   * is still held open doing nothing. Once enough concurrent requests to such
   * a route reach the pool's max size, every slot is filled by outer wrappers
   * each blocked waiting on their own handler, which can never finish because
   * its inner connect() can never be satisfied — a self-referential deadlock
   * that does not resolve on its own (load-tested live: reproduced and fixed
   * during the real-authentication adversarial review, kiosk-pin/verify).
   *
   * P-01 hardening: the rule "a handler that calls a pool-scoped accessor
   * must not also hold the outer connection" is now applied to EVERY such
   * route in server/routes.mjs and server/game_tables.mjs (they register with
   * this flag and run each caller-scoped read in its own short session), the
   * pool has a connect timeout so a future violation fails fast instead of
   * hanging, and packages/db/test/pool_concurrency.test.mjs proves no request
   * ever holds two connections at once.
   *
   * Setting this to `true` is a promise enforced nowhere but in these words:
   * the handler must not read `q` (it is handed a stub that throws if called,
   * specifically so a future edit that starts using `q` fails loudly instead
   * of silently running outside any session/transaction). A route that sets
   * this and still needs Postgres is responsible for opening its own scoped
   * session (`db.withSession(c.principal, ...)`) or a system one, exactly the
   * way routes.mjs's `/now` handler already calls
   * `activeCustodyOrderFor(pool, ...)` alongside its own caller-scoped `q` —
   * there is no third, implicit way to reach the database from a handler.
   */
  skipOuterSession?: boolean;
  /**
   * Escape hatch #3 (after identityScopedByHandler and skipOuterSession):
   * this route is reachable by a caller with NO session at all. Real,
   * narrow need it closes — a genuine, adversarially-audited bug, not a
   * hypothetical one: the guardian-invite accept flow's whole point (see
   * routes.mjs's own comment on `GET /v1/guardian-invites/:inviteId` and
   * `POST .../accept`) is that the invited party has no `app_user` row yet,
   * so there is nothing for them to hold a session token TO — the invite's
   * own long, random path id is what authorizes reading/accepting it, the
   * same "no pre-existing session for api.handle() to authenticate" shape
   * server/index.mjs's webauthn-login endpoints already have, EXCEPT those
   * two are fixed-path and dispatched entirely outside this class, before
   * `api.handle()` is ever called. A route with a real path PARAMETER (an
   * `:inviteId`, not a bare string) still wants `Api`'s own path-matching
   * rather than a second, hand-rolled router, which is what this flag is
   * for: `handle()` skips authentication AND authorization for it
   * entirely (there is no principal to authorize FROM), then dispatches
   * straight to the handler with `ctx.principal: null`.
   *
   * Registration-time enforced: a route with this set MUST also set
   * `skipOuterSession: true` — there is no verified principal here to scope
   * `db.withSession()` with, so the handler must open its own session(s),
   * exactly like every other `skipOuterSession` route already does.
   */
  noSessionRequired?: boolean;
  /**
   * Escape hatch #4, and the narrowest one: opts a route OUT of the global
   * child-payload sweep (globalaudit.ts's own header; `handle()`'s own
   * comment below) for a response to a child principal. A REAL,
   * found-not-guessed need:
   * `POST /v1/children/:childId/handover` (take-and-go, §9.8.4) hands a
   * child her own COMPLETE data bundle — including her real parent-to-
   * parent message log, `rungs.ts`'s own `NOT_HERS_TO_DELETE` rule ("she can
   * have a copy of everything") — and the sweep's `messagelog` entry
   * (correctly banned from a curated CHILD-FACING UI SURFACE, which this is
   * not) 500'd that real, honest response the moment the sweep first shipped.
   * A full self-export is a fundamentally different category from a game
   * screen or a home-screen tile: deliberately, completely unfiltered by
   * product design, not a payload that forgot to be curated. Sweep every
   * OTHER child response by default; a route setting this is a deliberate,
   * auditable, individually-reviewed exception, not a way to quietly widen
   * what a child sees — grep this flag before adding it to a second route.
   */
  skipChildPayloadSweep?: boolean;
  handler: (c: Ctx, q: Query) => Promise<{ status?: number; body?: any }>;
}

/**
 * Server-snoop hardening (spec 4.3): the server never learns a family's network
 * identity. No request body may carry an address, SSID/BSSID, MAC, hostname,
 * LAN address or coordinates, at any depth: the client has no reason to send
 * one, and refusing them means no route (present or future) can store one by
 * accident. Keys are compared case-insensitively with `_`/`-` removed.
 */
export const NETWORK_IDENTITY_KEYS: ReadonlySet<string> = new Set([
  'ip', 'ipaddress', 'ipv4', 'ipv6', 'localip', 'privateip', 'publicip', 'lanip', 'lanaddress',
  'remoteaddress', 'peeraddress', 'clientip', 'ssid', 'bssid', 'wifi', 'wifiname', 'networkname',
  'mac', 'macaddress', 'hostname', 'devicehostname', 'latitude', 'longitude', 'lat', 'lng', 'lon',
  'geo', 'geolocation', 'gps',
]);

/** First network-identity key found in a parsed JSON value (depth/size bounded), or null. */
export function findNetworkIdentityKey(v: unknown): string | null {
  let budget = 20000;
  const walk = (x: unknown, depth: number): string | null => {
    if (x === null || typeof x !== 'object' || depth > 12 || budget-- <= 0) return null;
    if (Array.isArray(x)) {
      for (const e of x) { const r = walk(e, depth + 1); if (r) return r; }
      return null;
    }
    for (const k of Object.keys(x as object)) {
      if (NETWORK_IDENTITY_KEYS.has(k.toLowerCase().replace(/[_-]/g, ''))) return k;
      const r = walk((x as Record<string, unknown>)[k], depth + 1);
      if (r) return r;
    }
    return null;
  };
  return walk(v, 0);
}

const unusedQuery: Query = async () => {
  throw new Error(
    'this route is registered with skipOuterSession: true and must not call q — ' +
    'it is responsible for its own, correctly-scoped database session(s).');
};

/**
 * S-B14 -- path parameters that always name a database uuid. In strict mode
 * (server/index.mjs turns it on) a value that is not a canonical uuid never
 * reaches a handler: Postgres would raise a cast error and the request would
 * surface as a 500 (a cheap DB-amplification probe) instead of a plain 400.
 * `:day`, `:activityKey` and the bag-item `:itemId` are deliberately absent:
 * they are not uuids and their handlers validate them.
 */
const UUID_PARAM_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const UUID_PARAMS: ReadonlySet<string> = new Set([
  'childId', 'inviteId', 'codeId', 'deviceId', 'sessionId', 'messageId', 'expenseId',
  'medicationId', 'letterId', 'artifactId', 'passkeyId',
]);

export interface ApiOptions {
  /** S-B14: refuse a malformed uuid path parameter with 400 bad_path before any handler runs. */
  strictIds?: boolean;
  /**
   * S-B6: per-principal write throttle. Called for every authenticated
   * non-GET request AFTER the session verifies and BEFORE the handler; a
   * `{ ok: false }` answer becomes 429 rate_limited.
   */
  writeLimiter?: (p: VerifiedPrincipal) => { ok: boolean; retryAfterSec: number };
}

export class Api {
  private routes: Route[] = [];
  constructor(
    private secret: SessionSecret,
    private db: DbPort,
    private now: () => number = () => Date.now(),
    private opts: ApiOptions = {},
  ) {}

  register(r: Route): this {
    // A1 enforced at registration. `action: undefined` is a mistake;
    // `action: null` is an explicit declaration of identity-only.
    if (!('action' in r)) throw new Error(`route ${r.path} must declare an action`);
    if (r.path.includes(':childId') && r.action === null && !r.identityScopedByHandler) {
      throw new Error(`route ${r.path} is child-scoped but declares no action`);
    }
    if (r.noSessionRequired && !r.skipOuterSession) {
      throw new Error(`route ${r.path} sets noSessionRequired but not skipOuterSession -- ` +
        `there is no verified principal here to scope db.withSession() with`);
    }
    this.routes.push(r);
    return this;
  }

  private match(method: string, pathname: string) {
    for (const r of this.routes) {
      if (r.method !== method) continue;
      const rp = r.path.split('/'), pp = pathname.split('/');
      if (rp.length !== pp.length) continue;
      const params: Record<string, string> = {};
      let ok = true;
      for (let i = 0; i < rp.length; i++) {
        if (rp[i].startsWith(':')) {
          // decodeURIComponent throws URIError on a malformed escape ("%E0%A4%A"):
          // that is a bad REQUEST (400), never a 500.
          let v: string;
          try { v = decodeURIComponent(pp[i]); }
          catch { return { malformed: true as const }; }
          if (this.opts.strictIds && UUID_PARAMS.has(rp[i].slice(1)) && !UUID_PARAM_RE.test(v)) {
            return { malformed: true as const };
          }
          params[rp[i].slice(1)] = v;
        } else if (rp[i] !== pp[i]) { ok = false; break; }
      }
      if (ok) return { route: r, params };
    }
    return null;
  }

  private safeMatch(method: string, url: string) {
    try { return this.match(method, new URL(url, 'http://x').pathname); }
    catch { return null; }
  }

  /**
   * The matched route's registered TEMPLATE ('/v1/children/:childId/expenses'),
   * never the concrete URL: ids in an access log are both noise and PII.
   * Null when nothing matches.
   */
  routeTemplate(method: string, url: string): string | null {
    const m = this.safeMatch(method, url);
    return m && 'route' in m ? m.route.path : null;
  }

  /**
   * P-08 -- how many body bytes the HTTP entry point may buffer for this
   * request BEFORE any handler runs. A caller who has not proven a session
   * (no route, a `noSessionRequired` route, a missing/forged Bearer token)
   * gets MAX_UNAUTH_BODY_BYTES; only a request carrying a token that
   * verifies gets the large authenticated cap (media/homework uploads).
   */
  bodyLimitFor(method: string, url: string, headers: Record<string, string | undefined>): number {
    const m = this.safeMatch(method, url);
    if (!m || !('route' in m) || m.route.noSessionRequired) return MAX_UNAUTH_BODY_BYTES;
    const auth = headers['authorization'] ?? '';
    const token = auth.startsWith('Bearer ') ? auth.slice(7) : '';
    if (!token) return MAX_UNAUTH_BODY_BYTES;
    return readSession(this.secret, token, this.now()).ok
      ? MAX_REQUEST_BODY_BYTES : MAX_UNAUTH_BODY_BYTES;
  }

  async handle(
    method: string, url: string, headers: Record<string, string | undefined>,
    rawBody: string,
  ): Promise<{ status: number; body: any }> {
    let u: URL;
    try { u = new URL(url, 'http://x'); }
    catch { return { status: 400, body: { error: 'bad_url' } }; }
    const m = this.match(method, u.pathname);
    if (!m) return { status: 404, body: { error: 'not_found' } };
    if ('malformed' in m) return { status: 400, body: { error: 'bad_path' } };

    // ---- pre-session routes ---------------------------------------------------
    // noSessionRequired -- see the Route field's own doc comment. No Bearer
    // token to check and no principal to authorize FROM (the authorize block
    // below is keyed on a verified principal that does not exist for this
    // caller), so both are skipped structurally, not by convention. Body
    // parsing and error handling below otherwise mirror the normal path
    // exactly -- this is the same dispatch, minus the two steps that assume
    // a session.
    if (m.route.noSessionRequired) {
      let noSessionBody: any = null;
      if (rawBody) {
        try { noSessionBody = JSON.parse(rawBody); }
        catch { return { status: 400, body: { error: 'bad_json' } }; }
        if (findNetworkIdentityKey(noSessionBody)) {
          return { status: 400, body: { error: 'network_identity_not_accepted' } };
        }
      }
      const ctx: Ctx = { principal: null, childId: m.params.childId ?? null,
                          params: m.params, body: noSessionBody, query: u.searchParams,
                          db: this.db, headers };
      try {
        // Registration already refused this route if skipOuterSession were
        // not also true (register()'s own check above), so unusedQuery is
        // always the correct thing to hand it here -- there is no principal
        // to open db.withSession() with even if the route wanted one.
        const out = await m.route.handler(ctx, unusedQuery);
        return { status: out.status ?? 200, body: out.body ?? null };
      } catch (e: any) {
        if (e?.status) return { status: e.status, body: { error: e.code ?? 'error' } };
        return { status: 500, body: { error: 'internal' } };
      }
    }

    // ---- authenticate -------------------------------------------------------
    const auth = headers['authorization'] ?? '';
    const token = auth.startsWith('Bearer ') ? auth.slice(7) : '';
    if (!token) return { status: 401, body: { error: 'no_session' } };
    const s = readSession(this.secret, token, this.now());
    if (!s.ok) return { status: 401, body: { error: s.reason } };
    const principal = s.principal;

    // device-pairing-provisioning design spec — a session minted via
    // POST /v1/device-pairing/redeem carries a `deviceId` claim; every OTHER
    // session-issuing path (DEV_LOGIN, WebAuthn login, guardian-invite
    // bootstrap, kiosk-pin escalation) carries none, so this is a pure no-op
    // for every request this codebase served before this claim existed
    // (readSession's own `body.deviceId ?? null` default). Checked here,
    // before authorization, so a revoked device is refused on identity
    // grounds — the same 401 posture `expired`/`bad_signature` already
    // get — rather than reaching A3's childId/edge logic at all.
    if (principal.deviceId) {
      const standing = this.db.deviceStanding
        ? await this.db.deviceStanding(principal.deviceId)
        : ((await this.db.isDeviceRevoked(principal.deviceId)) ? 'revoked' : 'active');
      if (standing === 'revoked') return { status: 401, body: { error: 'device_revoked' } };
      // A phone marked as lost: refused like a revoked one, but with its own word so the phone can lock itself
      // and wait to be told "found" (it is NOT erased). Nothing it asks for is answered.
      if (standing === 'paused') return { status: 401, body: { error: 'device_paused' } };
      // Found, but its owner has not yet shown their PIN once (reproof_required): a session token minted before
      // the device was marked lost must not keep working through this window any more than a refresh would.
      if (standing === 'pin_required') return { status: 401, body: { error: 'pin_required' } };
    }

    if (m.route.escalated && !principal.escalated) {
      return { status: 403, body: { error: 'escalation_required' } };
    }

    // S-B6: a verified session is not a licence to write without bound.
    if (this.opts.writeLimiter && method !== 'GET') {
      const rl = this.opts.writeLimiter(principal);
      if (!rl.ok) return { status: 429, body: { error: 'rate_limited', retryAfterSec: rl.retryAfterSec } };
    }

    // ---- authorize ----------------------------------------------------------
    // A3 — childId from the PATH only.
    const childId = m.params.childId ?? null;
    if (m.route.action !== null) {
      if (!childId) return { status: 400, body: { error: 'child_scope_required' } };
      if (principal.roleName === 'child') {
        // A child may act only within their own scope, and never on an action
        // the authorize layer reserves (P6/P7 return their own reasons).
        if (principal.childId !== childId) {
          return { status: 403, body: { error: 'wrong_child' } };
        }
        const d = can(m.route.action, [], childId, new Date(this.now()), 'child');
        if (!d.allow && (d.reason === 'P7_journal_never' || d.reason === 'P6_child_financial')) {
          return { status: 403, body: { error: d.reason } };
        }
      } else {
        const edges = await this.db.edgesFor(principal.userId!);
        const d = can(m.route.action, edges, childId, new Date(this.now()),
                      principal.roleName);
        if (!d.allow) return { status: 403, body: { error: d.reason } };
      }
    }

    // ---- parse body ---------------------------------------------------------
    let body: any = null;
    if (rawBody) {
      try { body = JSON.parse(rawBody); }
      catch { return { status: 400, body: { error: 'bad_json' } }; }
      if (findNetworkIdentityKey(body)) {
        return { status: 400, body: { error: 'network_identity_not_accepted' } };
      }
    }

    // ---- A2: run inside the session context (unless explicitly opted out) ---
    const ctx: Ctx = { principal, childId, params: m.params, body,
                        query: u.searchParams, db: this.db, headers };
    try {
      // skipOuterSession — see the Route field's own doc comment: this
      // handler manages its own, correctly-scoped session(s) (or has real
      // work that doesn't touch Postgres at all) and must not be handed a
      // connection it will never use, which is exactly the shape that
      // self-deadlocked the shared pool under concurrency.
      const out = m.route.skipOuterSession
        ? await m.route.handler(ctx, unusedQuery)
        : await this.db.withSession(principal, (q) => m.route.handler(ctx, q));
      const body = out.body ?? null;
      // The global sweep (globalaudit.ts's own header — not MASTERFILE
      // §20.5, a wrong citation corrected the same pass this shipped),
      // wired in here for real, not just held by a demo. A 2026-08-24
      // audit found `auditChildSurface()`/
      // `GLOBAL_CHILD_FORBIDDEN` existed as exactly the "no future module
      // writes its own — it imports this" guard this file's own header
      // describes, with zero real callers anywhere: every product package
      // still relied solely on its own local forbidden-field list, the
      // precise failure mode (a field one author knew was dangerous
      // protects only the surfaces they personally wrote) the sweep exists
      // to close. This is the one real choke point every response to a
      // child principal passes through, so it's the one real place this
      // can be enforced structurally rather than by a route author
      // remembering to call it. Fails closed — the same posture every
      // other child-safety check in this file already takes — rather than
      // logging a leak and shipping it anyway. `skipChildPayloadSweep`
      // (its own doc comment above) is the one, narrow, individually-
      // reviewed exception, found real and necessary the same pass this
      // shipped: a full self-export bundle is deliberately unfiltered by
      // product design, not a curated UI payload the sweep is meant for.
      if (principal.roleName === 'child' && !m.route.skipChildPayloadSweep) {
        const leaks = sweep(body);
        if (leaks.length > 0) {
          return { status: 500, body: { error: 'child_payload_leak',
            fields: leaks.map(l => l.path) } };
        }
      }
      return { status: out.status ?? 200, body };
    } catch (e: any) {
      if (e?.status) return { status: e.status, body: { error: e.code ?? 'error' } };
      return { status: 500, body: { error: 'internal' } };
    }
  }

  /**
   * Mints a real session for a route that has just proven identity some
   * OTHER way than the Bearer token this same call would otherwise require
   * — server/routes.mjs's guardian-invite bootstrap route (the account-
   * creation gap CHANGELOG v0.49.9 named and left open: "no account-
   * creation route ... for a first OR an invited guardian") is the one real
   * caller today. Exists so a route dispatched THROUGH `register()` can
   * mint a token without this class handing its signing `secret` out to
   * routes.mjs, which never receives it directly (`registerRoutes(api,
   * pool)` takes only those two). server/index.mjs's own pre-session login
   * routes (webauthnLoginVerify, devLogin) call auth.ts's issueSession()
   * directly for the identical reason, but they run entirely OUTSIDE this
   * class, before api.handle() is ever invoked (see this file's own
   * noSessionRequired doc comment) — they have no `Api` instance to ask.
   * The `noSessionRequired` route below, by contrast, IS registered on this
   * instance and already has one in scope via its own closure.
   */
  issueSessionToken(
    p: Omit<VerifiedPrincipal, 'verified' | 'expiresAt'>,
    ttlMs?: number,
  ): string {
    return issueSession(this.secret, p, this.now(), ttlMs);
  }

  /**
   * The expiry (epoch ms) a session issued RIGHT NOW would carry — exposed so a
   * route that mints a session can tell its client when it lapses
   * (`expiresAt` in the device-pairing redeem / session-refresh bodies) from
   * the same clock and TTL `issueSessionToken` signs, rather than every route
   * re-deriving `Date.now() + SESSION_TTL_MS` and drifting from a test's
   * injected clock.
   */
  sessionExpiresAt(ttlMs: number = SESSION_TTL_MS): number {
    return this.now() + ttlMs;
  }

  listen(port: number) {
    const server = createServer(async (req: IncomingMessage, res: ServerResponse) => {
      const headers = {
        // charset=utf-8 explicit -- see server/index.mjs's own header on
        // this exact fix, found via court_export.dart's live wiring.
        'content-type': 'application/json; charset=utf-8',
        // Child media must never be cached by an intermediary.
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
      };
      const read = await readRequestBody(req,
        this.bodyLimitFor(req.method ?? 'GET', req.url ?? '/', req.headers as any));
      if (!read.ok) {
        if (read.reason === 'aborted') { req.destroy(); return; }
        // Drain (discard, never buffer) what the client is still sending so
        // closing the socket after the 413 is a clean FIN, not an RST that
        // can destroy the 413 before the client reads it.
        req.resume();
        res.writeHead(413, { ...headers, connection: 'close' });
        res.end(JSON.stringify({ error: 'payload_too_large' }));
        return;
      }
      const out = await this.handle(req.method ?? 'GET', req.url ?? '/',
        req.headers as any, read.body);
      res.writeHead(out.status, headers);
      res.end(JSON.stringify(out.body));
    });
    return new Promise<{ close: () => Promise<void>; port: number }>((resolve) => {
      server.listen(port, () => resolve({
        port: (server.address() as any).port,
        close: () => new Promise<void>((r) => server.close(() => r())),
      }));
    });
  }
}

export const httpError = (status: number, code: string) =>
  Object.assign(new Error(code), { status, code });
