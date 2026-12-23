// OLIVE BRANCH — live-backed child home. UNVERIFIED at the live-device/live-
// server level (this screen has never been run against a real deployed
// backend or a paired Wear OS watch). tools/verify.sh's own automated
// pipeline still has no Flutter toolchain, so this marker stays present —
// but see wear_sync_channel.dart's own header for the real, actually-run
// `flutter analyze`/`flutter test` verification this file's own §21.5
// changes got this pass, against a real local Flutter toolchain. MASTERFILE
// §7, §8.1.
//
// The first screen in this app wired to real network calls rather than
// hardcoded demo constants (see main.dart's own header, and server/index.mjs
// for what's actually running behind it). Reuses ChildHome unmodified — this
// widget's only job is fetching real data and mapping it onto ChildHome's
// existing constructor, so every invariant ChildHome's own test suite already
// asserts (her name not an id, no settings affordance, sleeps not hours,
// HER frame first) still holds for the live path with zero duplicated logic.
//
// All four of ChildHome's fields are real now. `presence` (this pass) is
// backed by the real GET .../presence route (api_client.dart's
// `fetchPresence` / `childPresence` path) -- see `_load()` below for how a
// failure there is kept from breaking the rest of this screen, and
// `ParentPresence`'s own construction for how the server's `free` shape maps
// onto ChildHome's existing constructor field unchanged (ChildHome itself is
// untouched -- its `_PresenceCard` already renders nothing when `presence`
// is null, an honest absence, not a guess, exactly as before).
// sleepsUntilHandover and childName are real too.
// sleepsUntilHandover (v0.49.15): a prior pass found the real custody
// endpoint (db/migrations/0007_custody_order.sql, packages/db/src/pool.mjs's
// activeCustodyOrderFor, routes.mjs's /now calling schedule.mjs's real
// sleepsUntilSideChange) had landed and stayed landed, but this screen never
// called it -- OliveApi.fetchNow() existed, contract-checked, with zero
// callers anywhere in this client. `_load()` now calls it alongside
// fetchMe() and reads its real `sleepsUntilHandover` key
// (honestly `null` when the child has no active custody_order row -- /now's
// own documented absence, not this screen inventing a second one).
// The unread count this screen once derived from /inbox is gone (MASTERFILE 7.19): a child's home carries no
// unread dot, badge or count, and it no longer reads her inbox at all (inbox_screen.dart does, itself).
//
// Phone -> watch sync (§21.5): this screen is the one real place a live
// `sleepsUntilHandover` reaches wear_sync_channel.dart's WearSyncChannel,
// which pushes it to a paired Wear OS companion via the Data Layer API
// (android/app/.../WearSyncBridge.kt on the native side). `_syncWear()`
// below only ever forwards `_sleepsUntilHandover` itself, so as of v0.49.15
// this is a real sync of a real value whenever an active custody order
// exists, and correctly still a no-op (never a placeholder) when it doesn't
// -- see wear_sync_channel.dart's own doc comment on why a guess must never
// be sent.
//
// Watch -> phone (§21.5, new this pass): this is also the one real place a
// watch's "Call Dad" tap reaches this client. `_handleWatchCallDad()` below
// is registered against `_wearSync.listenForCallDad()` in `initState()`
// (before `_load()` even resolves, so a tap arriving unusually early is
// still caught) and opens the exact same real `CallScreen(who: 'ivy', ...)`
// child_home.dart's own existing "Call Dad" button (`_PresenceCard`) already
// opens -- see wear_sync_channel.dart's and WearSyncBridge.kt's own headers
// for the full watch -> phone -> Dart path and for exactly why THIS is the
// honest target rather than guardian_more.dart's guardian-only real
// `POST /v1/children/:childId/calls` route (server/routes.mjs refuses a
// child session there by design). Gated on `widget.navigatorKey` being
// supplied, same posture as `_initPush`'s own `buildCallIncomingHandler`
// wiring below -- null there is not a regression, it's the same honest gap
// every build without a navigator key already had.
//
// NO SIGNAL (offline-first, audit C-06's companion). When the load fails — no
// network, server down, anything — she is NEVER shown an error screen or a
// sentence about servers or status codes (the cause goes to the debug log
// only). If this device remembers her (the `profile` area of LocalStore:
// her first name, her age and the grown-up's hide/pace choices from the last
// good load), her own home opens from that, with a small cloud-off picture and
// a refresh picture in the corner and nothing else different. If it has never
// seen her, she gets a picture-only screen: a cloud-off picture and one big
// refresh button. No text either way. Nothing on this path calls the network
// beyond the same retry the old error screen had.
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'activity_overrides.dart';
import 'auth_session.dart';
import 'calendar_day_logic.dart' show DayPartLite;
import 'call_screen.dart';
import 'child_call_desk.dart';
import 'child_home.dart';
import 'child_receive.dart' show drainOpenedReceipts;
import 'child_home_bands_ui.dart' show LocalMidnightWatch;
import 'child_home_growth.dart';
import 'family_structure_logic.dart' show FamilyPrincipal, bandDef;
import 'family_structure_store.dart';
import 'access_settings.dart' show kChildTarget, sharedAccess;
import 'access_shell.dart' show sharedReadAloud;
import 'local_repositories.dart';
import 'local_services.dart';
import 'incoming_call_channel.dart';
import 'push_channel.dart';
import 'push_service.dart';
import 'wear_sync_channel.dart';

enum _LoadState { loading, error, ready }

class LiveChildHomeScreen extends StatefulWidget {
  const LiveChildHomeScreen({
    super.key,
    required this.baseUrl,
    required this.childId,
    this.httpClient,
    this.wearSync,
    this.pushChannel,
    this.pushService,
    this.incomingCallChannel,
    this.navigatorKey,
    this.callDesk,
    this.familyService,
    this.clock,
    this.growthRepository,
    this.localOnly = false,
    this.localName,
    this.localAge,
  });

  final String baseUrl;
  final String childId;
  /// Injectable for tests (e.g. package:http/testing.dart's MockClient).
  final http.Client? httpClient;
  /// Injectable for tests, matching kiosk_shell.dart's `channel` param.
  /// Defaults to the real Android-only Data Layer client.
  final WearSyncChannel? wearSync;
  /// Injectable for tests (see push_channel_test.dart). Defaults to a real
  /// [PushChannel] built from the session token this screen fetches for
  /// itself in [_LiveChildHomeScreenState._load] — MASTERFILE §11. This is
  /// the one place in this client a real, authenticated session actually
  /// exists (mirrors this file's own `api`/`token` for the same reason
  /// `_syncWear` piggybacks on it), so push registration lives here rather
  /// than inventing a second, parallel session concept.
  final PushChannel? pushChannel;

  /// Injectable for tests: the guarded door to push (push_service.dart). Null = the real one, which does
  /// nothing at all unless the build was given Firebase settings and this device has a signed-in session.
  final PushService? pushService;

  /// Injectable for tests: the phone's own ring surface (incoming_call_channel.dart). Null = the real bridge.
  final IncomingCallChannel? incomingCallChannel;
  /// The real, previously-missing wire call_knock_screen.dart's own header
  /// named directly: "a `call_incoming` push carries only kind/ref/
  /// callHandle — buildCallIncomingHandler is real, tested wiring ready to
  /// pass as PushChannel.onForegroundPointer the day this client's root
  /// widget gains a `GlobalKey&lt;NavigatorState&gt;` — it doesn't have one yet."
  /// Null (the default) means exactly what it always meant here: an
  /// incoming call push falls through to PushChannel's own generic debug-
  /// log fallback instead of opening CallKnockScreen — not a regression,
  /// the same behavior every build without this param already had.
  final GlobalKey<NavigatorState>? navigatorKey;

  /// The knock and the push listener, owned by the app root so they keep working while the kiosk shows the PIN pad
  /// instead of this screen (child_call_desk.dart). This screen lends it her name and a session and never disposes it.
  /// Null = this screen makes its own, which lives as long as the screen does.
  final ChildCallDesk? callDesk;
  /// Age bands and family structure (suites J and K), local-first: the structure a guardian built
  /// and released on THIS device. Null = the shared in-process [localFamilyService]. Nothing here
  /// touches the network; syncing between devices comes later.
  final FamilyService? familyService;

  /// Her local clock (null = the device clock). Drives the local-midnight birthday tick; tests inject it.
  final DateTime Function()? clock;

  /// Where 'your home grows' is kept. Null = this device's own store for this child.
  final GrowthRepository? growthRepository;

  /// True for a tablet a grown-up approved on the same network: it has NO server account and NO session, so her
  /// home is drawn from what this device holds (the name and age the pairing delivered, the profile it remembers)
  /// and nothing here ever asks a server. No cloud picture, no retry button, no error of any kind is shown to her
  /// on this path. False (the default) is the connected path above, unchanged.
  final bool localOnly;

  /// The name and age the pairing delivered, used when the profile area has nothing (or nothing newer). Only read
  /// when [localOnly] is true.
  final String? localName;
  final int? localAge;

  @override
  State<LiveChildHomeScreen> createState() => _LiveChildHomeScreenState();
}

class _LiveChildHomeScreenState extends State<LiveChildHomeScreen> {
  _LoadState _state = _LoadState.loading;
  // What this device remembers of her, for the no-signal home (see _load()).
  ProfileCache? _cache;
  String _childName = '';
  // C-05: her real age in whole years, from GET /v1/me's `yearsOld` (the
  // server computes it from birth_date; a birthdate never reaches her
  // device). Fail-closed: if the server somehow omits it, assume the youngest
  // end of the catalogue so a young child never meets an older child's games
  // or screens — the age gate must never fail open.
  static const int _failClosedAge = 5;
  // A paired tablet that was told no age and remembers none: the youngest home there is (3 to 4). Unlike a server, which
  // always has a birth date, an older pairing really can lack it.
  static const int _unknownLocalAge = 3;
  int _childAge = _failClosedAge;
  // C-10: today's real day parts in HER zone, from GET /now's `dayParts`.
  List<DayPartLite> _dayParts = const <DayPartLite>[];
  // Minutes from this device's clock to hers, from GET /now's `childLocalTime`: the day parts are in HER zone, so "now"
  // in My day has to be too. Null (an answer without it) = this device's own clock.
  int? _herClockAhead;

  static final RegExp _clock12 = RegExp(r'^(\d{1,2}):(\d{2}) (AM|PM)$');
  int? _clockAhead(Object? childLocalTime) {
    final RegExpMatch? m = childLocalTime is String ? _clock12.firstMatch(childLocalTime.toUpperCase()) : null;
    if (m == null) return null;
    final int hers = (int.parse(m[1]!) % 12 + (m[3] == 'PM' ? 12 : 0)) * 60 + int.parse(m[2]!);
    final DateTime here = _now();
    return hers - (here.hour * 60 + here.minute);
  }

  String _herHhmm() {
    final DateTime here = _now();
    final int m = (here.hour * 60 + here.minute + _herClockAhead!) % 1440;
    return '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
  }
  // Still null -- see file header. Kept as a field (not a bare literal on
  // ChildHome's constructor below) so _syncWear() has a real value to read
  // once a live custody endpoint exists to populate it from.
  int? _sleepsUntilHandover;
  // Real, fetched from GET .../presence in `_load()` below. Honestly null
  // whenever the server reports `{free: null}`, OR whenever the presence
  // fetch itself failed -- both are the same "no live signal to show" state
  // from ChildHome's own point of view, matching `_sleepsUntilHandover`'s
  // own null-is-honest-absence posture above.
  ParentPresence? _presence;
  // Parental controls, visibility & pacing (docs/superpowers/specs/2026-09-
  // 13-parental-controls-pacing-design.md) — fetched ONCE per load, in its
  // own try/catch below, same "a secondary fetch never traps the primary
  // screen" posture `presence`'s own comment already states. Null (never
  // fetched, or the fetch failed) means every tile/game/joke/activity
  // renders exactly as it did before this feature existed — the honest,
  // fail-open-to-"show everything" default this app already takes for
  // every other optional signal on this screen.
  Map<String, ActivityOverride>? _overrides;
  // The session token _load() mints is otherwise used-once-and-discarded
  // (only `api` above holds it); retained here so ChildHome's own Homework
  // tile can reach the REAL capture_gate.dart path (§9.1, §20.2b) with the
  // same real session, instead of every child-facing screen needing its own
  // separate dev-login call.
  String? _sessionToken;
  late final WearSyncChannel _wearSync = widget.wearSync ?? WearSyncChannel();
  PushChannel? _pushChannel;
  ChildCallDesk? _ownDesk;
  ChildCallDesk? _desk;
  // Her derived home (age band, My people, birthday line) from the local family structure.
  // Null (never loaded, or the local read failed) renders the home exactly as before.
  FamilyChildSnapshot? _family;
  // Wave 2a: 'your home grows' after a birthday, and the local-midnight age. Nothing here asks a server.
  late final ChildGrowth _growth = ChildGrowth(repository: widget.growthRepository ?? _defaultGrowthRepo());
  DateTime? _ageDay; // the local day _childAge was last known to be right for
  int? _ageFloor; // an age this device moved to at midnight today; a stale server answer never lowers it

  GrowthRepository _defaultGrowthRepo() {
    try {
      return LocalGrowthRepository(LocalServices.current.area('homegrowth', ownerId: widget.childId));
    } catch (_) {
      return MemoryGrowthRepository();
    }
  }

  DateTime _now() => (widget.clock ?? DateTime.now)();

  /// At every local midnight: if it is her birthday, she is a year older. The new age re-derives her home on this
  /// device (the band can change), and the growth page is readied if the age crossed a key.
  Future<void> _onMidnight(DateTime now) async {
    final String? md = _family?.birthMonthDay;
    final DateTime last = _ageDay ?? now.subtract(const Duration(days: 1));
    _ageDay = now;
    if (md == null) return;
    final int month = int.parse(md.substring(0, 2)), day = int.parse(md.substring(3));
    final int next = ageAtLocalDay(age: _childAge, month: month, day: day, lastDay: last, today: now);
    if (next == _childAge) return;
    FamilyChildSnapshot? family;
    try {
      family = await (widget.familyService ?? localFamilyService).childSnapshot(
          FamilyPrincipal(roleName: 'child', childId: widget.childId), childId: widget.childId, yearsOld: next);
    } catch (e) {
      debugPrint('[olive.family] not re-derived at midnight: $e');
    }
    if (!mounted) return;
    setState(() {
      _childAge = next;
      _ageFloor = next;
      _family = family ?? _family;
    });
    sharedAccess.setAge(next);
    // A tablet with no server has no later answer to re-learn her age from: keep the new one on this device.
    if (widget.localOnly) unawaited(_rememberProfile(yearsOld: next));
    unawaited(_growLockedAge(next));
    await _growth.observe(_homeAge());
  }

  /// The age of the home she actually has: while a guardian holds an earlier band across a birthday, the oldest age of
  /// that band. The 'your home grew' page waits for the home to change, not for the day.
  int _homeAge() {
    final FamilyChildSnapshot? f = _family;
    final int? oldest = f == null ? null : bandDef(f.view.band).maxYears;
    return oldest != null && _childAge > oldest ? oldest : _childAge;
  }
  // Through the shared read-aloud controller, so this screen's readings obey the
  // same rules as every tile's: tap-started only, one at a time, ended by a route change.
  Future<void> _speak(String text) async {
    await sharedReadAloud.speak(text);
  }

  @override
  void initState() {
    super.initState();
    // Registered before `_load()` resolves on purpose -- see file header.
    // A desk owned by the app root listens itself, so the watch also works while the PIN pad replaces this screen.
    if (widget.callDesk == null) _wearSync.listenForCallDad(_handleWatchCallDad);
    _attachCalls();
    _load();
  }

  @override
  void dispose() {
    _pushChannel?.dispose();
    _ownDesk?.dispose();
    super.dispose();
  }

  /// The locally paired tablet's home: no server, no session, no error state. Everything comes from this device.
  Future<void> _loadLocal() async {
    final ProfileCache? cached = await _readProfileCache();
    FamilyChildSnapshot? family;
    // A newly delivered name replaces the remembered one, so re-pairing after a correction takes effect.
    final String? knownName = (widget.localName?.trim().isNotEmpty ?? false)
        ? widget.localName!.trim()
        : (cached?.displayName?.trim().isNotEmpty ?? false) ? cached!.displayName!.trim() : null;
    final String name = knownName ?? 'there';
    // A grown-up's PIN-locked age on this device wins; else what a NEW pairing delivered (so a correction made on the
    // grown-up's device takes effect on re-pairing); else what the device remembers, which has had her birthdays
    // since; else the youngest end of the catalogue, so the age gate never fails open.
    final int? delivered = widget.localAge;
    final bool newlyDelivered = delivered != null && delivered != await _readPairedAge();
    final int? knownAge = (cached?.ageLocked ?? false) || !newlyDelivered
        ? (cached?.yearsOld ?? delivered)
        : delivered;
    final int age = knownAge ?? _unknownLocalAge;
    try {
      family = await (widget.familyService ?? localFamilyService).childSnapshot(
          FamilyPrincipal(roleName: 'child', childId: widget.childId),
          childId: widget.childId, yearsOld: age);
    } catch (e) {
      debugPrint('[olive.family] not loaded this run: $e');
    }
    if (!mounted) return;
    final DateTime today = _now();
    setState(() {
      _childName = name;
      _childAge = (_ageFloor != null && _ageDay != null && _ageDay!.year == today.year && _ageDay!.month == today.month &&
              _ageDay!.day == today.day && _ageFloor! > age) ? _ageFloor! : age;
      _ageDay = today;
      sharedAccess.setAge(_childAge);
      _overrides = cached?.overrides == null
          ? null
          : decodeActivityOverrides(Map<String, dynamic>.from(cached!.overrides!));
      _family = family;
      _state = _LoadState.ready;
    });
    unawaited(_growth.observe(_homeAge()));
    // Remember only what was really known, never the stand-in name or the fail-closed age.
    unawaited(_rememberProfile(displayName: knownName, yearsOld: knownAge).then((_) async {
      if (newlyDelivered) await _writePairedAge(delivered);
    }));
  }

  // The age the pairing on this tablet delivered, once it has been taken in. The pairing hands over the same number at
  // every start; only a different one is news.
  static const String _pairedAgeKey = 'pairedAge';

  Future<int?> _readPairedAge() async {
    try {
      final Object? v = await LocalServices.current.area('profile', ownerId: widget.childId).get(_pairedAgeKey);
      return v is int ? v : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writePairedAge(int age) async {
    try {
      await LocalServices.current.area('profile', ownerId: widget.childId).put(_pairedAgeKey, age);
    } catch (_) {
      // Not kept: the next start takes the delivered age again, as before.
    }
  }

  Future<void> _load() async {
    if (widget.localOnly) {
      await _loadLocal();
      return;
    }
    setState(() => _state = _LoadState.loading);
    try {
      final api = await apiFor(widget.baseUrl,
          childId: widget.childId, client: widget.httpClient);
      final me = await api.fetchMe();
      final now = await api.fetchNow(widget.childId);
      // Fetched in its own try/catch, deliberately NOT alongside the three
      // awaits directly above: presence is a supplementary signal, not core
      // to this screen's own readiness, matching `_initPush`'s own posture
      // below for push registration (a design-spec-literal inline await
      // here would let a presence-fetch failure throw into this method's
      // outer catch and trap her name/inbox/sleeps behind an error screen
      // too -- this app's established "never let a secondary fetch trap the
      // primary screen" posture, same as `_initPush`'s own comment states).
      Map<String, dynamic>? presenceJson;
      try {
        presenceJson = await api.fetchPresence(widget.childId);
      } catch (e) {
        debugPrint('[olive.presence] not loaded this run: $e');
      }
      // Parental controls, visibility & pacing — same best-effort,
      // never-traps-the-primary-screen posture as presence immediately
      // above. A failed fetch here fails OPEN (every tile/game/joke/
      // activity shows at its catalogue default), the same posture this
      // screen already takes for every other optional signal — a disclosed
      // tradeoff for a parental-control feature, not a silent gap; see
      // this feature's own PR description.
      Map<String, dynamic>? overridesJson;
      try {
        overridesJson = await api.fetchActivityOverrides(widget.childId);
      } catch (e) {
        debugPrint('[olive.activityOverrides] not loaded this run: $e');
      }
      // The age locked on this device wins, as it does with no signal: what the server says does not move it (§8.5.10).
      final ProfileCache? known = await _readProfileCache();
      final int served = ((known?.ageLocked ?? false) ? known!.yearsOld : null) ??
          (me['yearsOld'] as num?)?.toInt() ?? _failClosedAge;
      FamilyChildSnapshot? family;
      try {
        // Local-first, a secondary read: a failure here never traps the primary screen.
        family = await (widget.familyService ?? localFamilyService).childSnapshot(
            FamilyPrincipal(roleName: 'child', childId: widget.childId),
            childId: widget.childId, yearsOld: served);
      } catch (e) {
        debugPrint('[olive.family] not loaded this run: $e');
      }
      if (widget.httpClient == null) api.close();
      if (!mounted) return;
      // Her inbox is NOT read here any more: the Messages screen (inbox_screen.dart) reads it itself, so a broken or
      // hostile inbox answer can never trap her home, and this home carries no unread dot or count (MASTERFILE 7.19).
      setState(() {
        _childName = (me['displayName'] as String?) ?? 'there';
        final DateTime today = _now();
        // A birthday this device already applied today is not undone by an answer that was computed before it.
        _childAge = (_ageFloor != null && _ageDay != null && _ageDay!.year == today.year && _ageDay!.month == today.month &&
                _ageDay!.day == today.day && _ageFloor! > served)
            ? _ageFloor!
            : served;
        _ageDay = today;
        sharedAccess.setAge(_childAge);
        _dayParts = _decodeDayParts(now['dayParts']);
        _herClockAhead = _clockAhead(now['childLocalTime']);
        // Real, fetched from /now -- see file header. Honestly null when
        // the child has no active custody_order row (/now's own absence).
        _sleepsUntilHandover = (now['sleepsUntilHandover'] as num?)?.toInt();
        // §1's own disclosure lives at the server computation site
        // (server/routes.mjs), not here -- this is a pure wire-shape decode,
        // matching how `now` is decoded immediately above.
        final free = presenceJson?['free'] as Map<String, dynamic>?;
        _presence = free == null ? null : ParentPresence(
          free['name'] as String,
          free['theirLocalTime'] as String,
          free['freeUntilHerTime'] as String,
        );
        _overrides = overridesJson == null ? null : decodeActivityOverrides(overridesJson);
        _sessionToken = api.sessionToken;
        _desk?.childName = _childName;
        _desk?.callerName = _presence?.name;
        _family = family;
        _state = _LoadState.ready;
      });
      unawaited(_growth.observe(_homeAge()));
      // Offline-first: remember what a no-signal start-up needs (her name, her
      // age, the grown-up's hide/pace choices) so the next one is never blank.
      unawaited(_rememberProfile(
          displayName: me['displayName'] as String?,
          yearsOld: (me['yearsOld'] as num?)?.toInt(),
          overrides: overridesJson));
      // Receipts she made while the server could not be reached go now, silently (the offline outbox).
      unawaited(drainOpenedReceipts(
          baseUrl: widget.baseUrl, childId: widget.childId, sessionToken: api.sessionToken,
          httpClient: widget.httpClient));
      await _syncWear();
      await _initPush(api.sessionToken);
    } catch (e) {
      // No signal (or the server could not be asked). She never reads a status
      // code or an error sentence: the cause goes to the debug log only, and
      // the screen below is pictures. If this device remembers her, her own
      // home opens from the cache.
      debugPrint('[olive.childHome] load failed: $e');
      final cached = await _readProfileCache();
      if (!mounted) return;
      final int? remembered = cached?.yearsOld;
      if (remembered != null) sharedAccess.setAge(remembered); // read-aloud follows her age offline too
      setState(() {
        _cache = cached;
        _state = _LoadState.error;
      });
    }
  }

  /// A birthday moves a locked age too: it is the one the home reads, with or without a server.
  Future<void> _growLockedAge(int next) async {
    try {
      if ((await _profile.load())?.ageLocked ?? false) await _profile.lockAge(next);
    } catch (_) {
      // Tried again on her next birthday; a grown-up can also set it.
    }
  }

  ProfileCacheRepository get _profile => ProfileCacheRepository(
      LocalServices.current.area('profile', ownerId: widget.childId));

  Future<ProfileCache?> _readProfileCache() async {
    try {
      return await _profile.load();
    } catch (_) {
      return null;
    }
  }

  Future<void> _rememberProfile(
      {String? displayName, int? yearsOld, Map<String, dynamic>? overrides}) async {
    try {
      await _profile.rememberHome(
          displayName: displayName, yearsOld: yearsOld,
          overrides: overrides == null ? null : jsonSafe(overrides) as Map<String, Object?>?);
    } catch (_) {
      // A full or unwritable store only means the next offline start-up is
      // blank again; it must never break a good online load.
    }
  }

  /// Decodes /now's `dayParts` (`[{kind, startsLocal, endsLocal, reachable}]`).
  /// Anything malformed is skipped, so one bad row never blanks her day.
  static List<DayPartLite> _decodeDayParts(Object? raw) {
    if (raw is! List) return const <DayPartLite>[];
    final out = <DayPartLite>[];
    for (final dynamic p in raw) {
      if (p is! Map) continue;
      final kind = p['kind'], s = p['startsLocal'], e = p['endsLocal'];
      if (kind is! String || s is! String || e is! String) continue;
      out.add(DayPartLite(kind: kind, startsLocal: s, endsLocal: e,
          reachable: p['reachable'] != false));
    }
    return out;
  }

  // Forwards a real sleepsUntilHandover to a paired Wear OS companion
  // (§21.5). Real as of v0.49.15 whenever the child has an active custody
  // order (see file header); still correctly a no-op when she doesn't --
  // WearSyncChannel itself has no validation against being handed a
  // placeholder, so the "never send a guess" guarantee lives here, at the
  // one call site.
  Future<void> _syncWear() async {
    final sleeps = _sleepsUntilHandover;
    if (sleeps != null) await _wearSync.syncSleepsUntilHandover(sleeps);
  }

  // Real watch -> phone "Call Dad" handler (§21.5) -- see file header for
  // the full path and why this specific screen (CallScreen(who: 'ivy', ...),
  // no knownToken) is the honest target. Reads `_childName` live rather than
  // closing over it at registration time, since `listenForCallDad` above
  // runs in `initState()` before `_childName` has a real fetched value --
  // by the time any real watch tap can plausibly arrive (well after this
  // screen has had a chance to load), this reads whatever `_childName`
  // actually is then, same as `ChildHome`'s own build() below already does.
  //
  // Deliberately does NOT check `_state == _LoadState.ready`: a real "Call
  // Dad" tap should reach Dad even if this screen's own name/inbox fetch is
  // still in flight or has failed -- matching this affordance's own
  // unconditional presence on the watch face (no presence gate, unlike
  // child_home.dart's own `_PresenceCard`, which only ever renders when a
  // real `_presence` is both fetched AND non-null -- see file header).
  void _handleWatchCallDad() {
    if (!mounted) return;
    final navigator = widget.navigatorKey?.currentState;
    if (navigator == null) return;
    navigator.push(MaterialPageRoute<void>(
      builder: (_) => CallScreen(who: 'ivy', displayName: _childName)));
  }

  // The knock (child_call_desk.dart): a connected device (not a locally paired tablet), no injected test channel, and a
  // navigator to knock on. Attached before the server load, never behind it.
  void _attachCalls() {
    if (widget.localOnly || widget.pushChannel != null) return;
    final GlobalKey<NavigatorState>? navKey = widget.navigatorKey;
    if (widget.callDesk == null && navKey != null) {
      _ownDesk = ChildCallDesk(
          baseUrl: widget.baseUrl, childId: widget.childId, navigatorKey: navKey, httpClient: widget.httpClient,
          incomingCallChannel: widget.incomingCallChannel, pushService: widget.pushService);
    }
    _desk = widget.callDesk ?? _ownDesk;
    _desk?.attach();
  }

  // Push and calls for a CONNECTED child device (§11, §7.18). Runs after this screen has a real session, and is
  // never allowed to fail this screen's own readiness or to show her anything:
  //  * a build with no Firebase settings does nothing here at all (push_service.dart, push_config.dart);
  //  * a locally paired tablet never reaches this method (it has no session, `_load` returns early);
  //  * an injected [PushChannel] (tests) is used exactly as it always was.
  // What each push means once it arrives is push_service.dart's PushDispatcher: a ring becomes a knock
  // (incoming_call.dart decides if it is shown), a hang-up quietly removes the knock, "something new" is not
  // wired to her home at all (it has no dot or count to refresh; the Messages screen reads the inbox itself). The system's "allow notifications" box is never shown to her: a grown-up answers it from
  // Guardian mode (alerts_card.dart).
  Future<void> _initPush(String token) async {
    final injected = widget.pushChannel;
    if (injected != null) {
      _pushChannel = injected;
      try {
        await injected.initialize();
      } catch (e) {
        debugPrint('[olive.push] not registered this run: ${e.runtimeType}');
      }
      return;
    }
    await _desk?.startPush(token);
  }

  /// The no-signal home. See the file header: pictures only, never raw text.
  Widget _offlineHome(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final cached = _cache;
    final String? name = cached?.displayName;
    if (name == null || name.isEmpty) {
      // Nothing is remembered about her yet: one calm picture and one big
      // button to try again.
      return Scaffold(body: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.cloud_off, key: const Key('childOfflineIcon'), size: 72,
          color: scheme.onSurfaceVariant),
        const SizedBox(height: 24),
        IconButton.filledTonal(
          key: const Key('childOfflineRetry'),
          tooltip: 'Try again',
          iconSize: 40,
          constraints: const BoxConstraints(minWidth: 72, minHeight: 72),
          onPressed: _load,
          icon: const Icon(Icons.refresh)),
      ])));
    }
    final overrides = cached?.overrides;
    return Scaffold(body: SafeArea(child: Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 8, 0),
        child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
          Icon(Icons.cloud_off, key: const Key('childOfflineIcon'), size: 24,
            color: scheme.onSurfaceVariant),
          IconButton(
            key: const Key('childOfflineRetry'),
            tooltip: 'Try again',
            constraints: const BoxConstraints(minWidth: kChildTarget, minHeight: kChildTarget),
            onPressed: _load,
            icon: const Icon(Icons.refresh)),
        ]),
      ),
      Expanded(child: ChildHome(
        childName: name,
        presence: null,
        sleepsUntilHandover: null,
        baseUrl: widget.baseUrl,
        childId: widget.childId,
        sessionToken: null,
        httpClient: widget.httpClient,
        // The grown-up's last-known hide/pace choices, so being offline never
        // unhides something they hid.
        overrides: overrides == null ? null : decodeActivityOverrides(Map<String, dynamic>.from(overrides)),
        childAge: cached?.yearsOld ?? _failClosedAge,
        dayParts: const <DayPartLite>[],
      )),
    ])));
  }

  @override
  Widget build(BuildContext context) {
    switch (_state) {
      case _LoadState.loading:
        return const Scaffold(body: Center(child: CircularProgressIndicator()));
      case _LoadState.error:
        return _offlineHome(context);
      case _LoadState.ready:
        // C-23: no development banner here any more ("Live: name and message
        // count are real..." was a build-time note aimed at the developer, shown
        // to the child on every launch).
        return Scaffold(body: SafeArea(child: Column(children: [
          Expanded(child: LocalMidnightWatch(clock: widget.clock, onMidnight: (DateTime n) => unawaited(_onMidnight(n)), child: ChildHome(
            childName: _childName,
            presence: _presence, // real, from GET .../presence
            sleepsUntilHandover: _sleepsUntilHandover, // still null -- see header and _load()
            // Real homework-capture wiring (§9.1, §20.2b) — the same
            // session _load() already minted, reused rather than each
            // child-facing screen calling devLoginFor() again on its own.
            baseUrl: widget.baseUrl,
            childId: widget.childId,
            sessionToken: _sessionToken,
            httpClient: widget.httpClient,
            overrides: _overrides,
            childAge: _childAge,
            dayParts: _dayParts,
            nowHhmm: _herClockAhead == null ? null : _herHhmm,
            guardianName: _presence?.name,
            family: _family,
            speak: _speak,
            growth: _growth,
            clock: widget.clock,
          ))),
        ])));
    }
  }
}
