// OLIVE BRANCH — the guardian shell's boot, shared by the unified live entry
// (main_live.dart) and the thin legacy wrapper (main_live_guardian.dart). No longer
// UNVERIFIED as code — analysed by CI (`flutter analyze`) and its widgets and pure parts
// are tested (client/test/main_live_guardian_test.dart, guardian_boot_test.dart); the
// on-device run is manual. MASTERFILE §7, §8.5.8, §8.5.9.
//
// This is the body of what main_live_guardian.dart used to be, moved here so ONE entry
// point can reach it (owner requirement 2026-11-08: the role decides the shell; the audits
// note both targets share one package id). The behaviour below is unchanged unless it says
// otherwise:
//
//  * The live shell ([bootLiveGuardian], [OliveLiveGuardian]) is the real GuardianHome on a
//    real AuthSession (device credential -> short sessions, auth_session.dart), with the
//    server-PIN gate (`GET /v1/me` hasPin -> GuardianSetupScreen). The dev path
//    (OLIVE_GUARDIAN_ID, or OLIVE_DEV_LOGIN=1) additionally needs the server's DEV_LOGIN=1;
//    guardianId defaults to seed-dev.mjs's "Dad".
//  * A guardian pairing code binds a device to the CALLER'S OWN app_user.id, never to a child,
//    so this build's `childId` stays the pre-existing `OLIVE_CHILD_ID` default (a real,
//    disclosed gap; see docs/superpowers/specs/2026-09-12-device-pairing-provisioning-design.md).
//
// WHAT IS NEW (MASTERFILE §8.5.9):
//  * LOCAL FIRST. A grown-up who has not connected runs [bootGuardianFlow]: the guardian
//    onboarding (a local family and a local PIN), then the offline home ([OliveLocalGuardian]).
//    Connecting stays available, last in the onboarding and afterwards in Settings > Account.
//  * NO MORE OFFLINE SERVER-PIN TRAP. The boot gate used to treat "could not ask the server"
//    as "no PIN" and show a server-PIN setup that needs the server. [resolveGuardianEntry]
//    (live_boot_plan.dart) now tells the three apart: the server says yes (enter), the server
//    says no (the server-PIN setup, unchanged), the server cannot be asked (a LOCAL PIN is
//    enough to enter; without one, a local PIN is set, which works offline). While a session
//    exists and the server answers, the server PIN rules are exactly what they were.
//  * A connected grown-up who is offline and has a local family lands on the local home, not on
//    the "Couldn't reach the server" error.
import 'dart:async';

import 'package:flutter/material.dart';

import 'api_client.dart';
import 'auth_session.dart';
import 'device_identity.dart';
import 'device_role.dart';
import 'family_account_entry.dart';
import 'family_account_screens.dart' show FamilyAccountScreen;
import 'family_account_service.dart' show FamilyAccountService;
import 'family_account_store.dart';
import 'guardian_home_live.dart';
import 'app_lock.dart';
import 'screen_share_ui.dart';
import 'guardian_local_scope.dart';
import 'play_notice.dart' show PlayAudience, PlayAudienceScope;
import 'guardian_onboarding.dart';
import 'guardian_setup.dart';
import 'live_boot_plan.dart';
import 'live_common.dart';
import 'local_family.dart';
import 'local_guardian_home.dart';
import 'local_pin.dart' show kLocalGuardianScope;
import 'local_pin_screens.dart';
import 'local_services.dart';
import 'onboarding_draft.dart' show kPendingDeviceScope;
import 'pairing_redeem_screen.dart';
import 'theme.dart';
import 'theme_data.dart';
import 'update_controller.dart' show AppUpdater;
import 'update_screens.dart' show UpdateHost, UpdateScope;

/// The one session for a paired guardian device. When it ends (sign-out, revoked,
/// deactivated) the shell returns to pairing, or to the offline home if this device has a
/// local family ([_returnToPairing]).
AuthSession _deviceSession(DeviceIdentity identity) =>
    AuthSession.device(baseUrl: kLiveBaseUrl, identity: identity, onSignedOut: _returnToPairing);

/// Where a grown-up goes when the connection ends. With a local family and PIN the device keeps
/// working offline: back to that home. Without them, the code screen, as before.
void _returnToPairing() {
  unawaited(() async {
    try {
      final LocalServices s = LocalServices.current;
      final GuardianLocalServices local = GuardianLocalServices.from(s);
      if (await local.families.load() != null && await local.pin.isSet()) {
        await bootGuardianFlow(DeviceRole.other, reuseStorage: true);
        return;
      }
    } catch (_) {
      // Fall through to the code screen.
    }
    runApp(const _PairingBootApp(baseUrl: kLiveBaseUrl));
  }());
}

/// The theme half of session bootstrap — same fail-closed discipline as main_live.dart's
/// `_fetchInitialTheme`: any failure resolves to [defaultAppTheme], never a thrown
/// exception before the first frame.
Future<AppTheme> _fetchInitialTheme(String guardianId, String childId) async {
  try {
    final api = await apiFor(kLiveBaseUrl, userId: guardianId);
    final wire = await api.fetchTheme(childId);
    api.close();
    return AppTheme.fromWire(wire['theme'] as Map<String, dynamic>?);
  } on DeviceRevokedException {
    return defaultAppTheme;
  } catch (_) {
    return defaultAppTheme;
  }
}

/// GET /v1/me's `hasPin` field (Automatic First-Run Detection). Three answers, not two: true,
/// false, and null when the server could not be asked (no signal, a failed call). The old
/// version folded null into false, which is what trapped an offline grown-up on a server-PIN
/// setup that needs the server ([resolveGuardianEntry] now tells them apart). A revoked
/// device still reports false (the session has already sent the shell back to pairing).
Future<bool?> _fetchServerHasPin(String guardianId) async {
  try {
    final api = await apiFor(kLiveBaseUrl, userId: guardianId);
    final me = await api.fetchMe();
    api.close();
    return me['hasPin'] == true;
  } on DeviceRevokedException {
    return false;
  } catch (_) {
    return null;
  }
}

/// Real POST /v1/me/pin for the boot-time gate. First-PIN only: the server needs no proof
/// when no PIN exists yet (the gate only shows when hasPin is false).
Future<void> Function(String pin) _liveSetGuardianPin({required String guardianId}) {
  return (String pin) async {
    final api = await apiFor(kLiveBaseUrl, userId: guardianId);
    try {
      await api.setGuardianPin(pin);
    } finally {
      api.close();
    }
  };
}

/// GuardianSetupScreen.checkExistingPin for the boot-time gate.
Future<bool> Function() _liveCheckExistingPin({required String guardianId}) {
  return () async => (await _fetchServerHasPin(guardianId)) ?? false;
}

/// The scope storage opens under before the child is known. Until December 2026 it was also where a connected phone kept
/// the areas that name no child, whichever account was signed in ([_showChild] moves those to their child).
const String kUnknownChildScope = 'guardian-device';

/// From here on this phone shows [childId], and what earlier builds kept under a shared placeholder is hers.
Future<void> _showChild(String childId, List<String> earlier) async {
  final LocalServices s = LocalServices.current.showing(childId);
  LocalServices.install(s);
  try {
    await s.adoptChildData(to: childId, from: earlier);
  } catch (e) {
    debugPrint('[olive.localStore] earlier data not moved this run: ${e.runtimeType}');
  }
}

LocalStoreLocalFamilyRepository _localFamilies() =>
    LocalStoreLocalFamilyRepository(LocalServices.current.area('localfamily', ownerId: kLocalGuardianScope));

/// The phone with no connected child: its own family's child, under the name she was last connected as if she was
/// ([showConnectedChild]), so a connection that ends never empties the emergency card. [adopt] is false while a
/// connected phone cannot find out who she is: earlier data may be another child's, so it is not given to anyone yet.
@visibleForTesting
Future<void> showLocalChild({bool adopt = true}) async {
  final LocalStoreLocalFamilyRepository families = _localFamilies();
  final String? linked = await _safe(families.loadChildScope, null);
  // A family made on this phone keeps its own card even then: that place never held anyone else's.
  final bool own = adopt || await _safe(families.load, null) != null;
  await _showChild(linked ?? (own ? kLocalChildScope : kUnknownChildScope),
      adopt ? const <String>[kPendingDeviceScope, kUnknownChildScope, kLiveChildId] : const <String>[]);
}

/// The connected child. With a family of its own on this phone she is that family's child: what was written before
/// connecting comes along, and stays reachable if the connection ends. Without one, nothing local is hers to take.
@visibleForTesting
Future<void> showConnectedChild(String id) async {
  final LocalStoreLocalFamilyRepository families = _localFamilies();
  final bool ours = await _safe(families.load, null) != null;
  await _showChild(id, <String>[if (ours) kLocalChildScope, if (ours) kPendingDeviceScope, kUnknownChildScope, kLiveChildId]);
  if (!ours) return;
  try {
    await families.saveChildScope(id);
  } catch (e) {
    debugPrint('[olive.localStore] the family\'s child was not noted this run: ${e.runtimeType}');
  }
}

/// Opens this device's on-device storage. If the platform storage cannot be opened the app
/// runs in memory (nothing persists that run) rather than failing to boot.
Future<void> _openLocalStorage(String guardianId) async {
  try {
    await LocalServices.boot(childId: kUnknownChildScope, guardianId: guardianId, isLive: true);
  } catch (e) {
    debugPrint('[olive.localStore] on-device storage unavailable, running in memory: $e');
    LocalServices.install(LocalServices.memory(
        childId: kUnknownChildScope, guardianId: guardianId, isLive: true, demoSeeds: false));
  }
}

/// Boots the real (connected) guardian shell for [guardianId] — the common tail of the dev path
/// and a freshly-redeemed pairing. Also what GuardianSetupScreen's `onComplete` re-invokes
/// ("the very next boot proceeds to GuardianHome normally").
Future<void> bootLiveGuardian({required String guardianId, required AuthSession session}) async {
  // Installed BEFORE anything below calls apiFor() — every live screen reads the same
  // process-wide session (audit G-02/G-06).
  AuthSession.use(session);
  // On-device storage for this grown-up (Parent Learn, sealed, keyed by their own id). The
  // local family and local PIN areas are keyed by [kLocalGuardianScope], so they survive
  // connecting.
  await _openLocalStorage(guardianId);
  unawaited(_startUpdater());
  final LiveChild child = await findLiveChild(
    buildChildId: kHasChildIdDartDefine ? kLiveChildId : null,
    record: accountRecordStoreFor(LocalServices.current),
    askServer: () async => fetchMyChildren(kLiveBaseUrl, await session.token()),
  );
  // Ended while asking: whatever its handler opened has its own child to show (see the same check below).
  if (session.hasEnded) return;
  final String? childId = child is LiveChildKnown ? child.id : null;
  switch (child) {
    case LiveChildKnown(:final String id):
      await showConnectedChild(id);
    case LiveChildNotAdded():
      await showLocalChild();
    case LiveChildUnknown():
      await showLocalChild(adopt: false); // there is a child, she just can't be named today
  }
  final GuardianLocalServices local = GuardianLocalServices.from(LocalServices.current);
  final initialTheme = childId == null ? defaultAppTheme : await _fetchInitialTheme(guardianId, childId);
  final bool? serverHasPin = await _fetchServerHasPin(guardianId);
  final bool localPinSet = await _safe(local.pin.isSet, false);
  final GuardianEntry entry = resolveGuardianEntry(serverHasPin: serverHasPin, localPinSet: localPinSet);
  final LocalFamily? family = await _safe(local.families.load, null);
  // The session ended while the server was being asked (revoked, signed out): its own handler has already opened the
  // code screen or the offline home, and the connected home must not be drawn over it.
  if (session.hasEnded) return;
  // No child to show: the family's own home on this phone keeps working, with the account page one tap away in
  // Settings. With no such home, finish setting up the account, or say plainly that the server could not be asked.
  void again() => unawaited(bootLiveGuardian(guardianId: guardianId, session: AuthSession.current ?? session));
  if (childId == null && entry == GuardianEntry.home) {
    if (family != null) {
      runApp(OliveLocalGuardian(initialTheme: initialTheme,
          controller: GuardianLocalController(local, family: family, onConnect: _openConnect, onAccount: _openAccount,
              onRetry: child is LiveChildUnknown ? again : null, onCleared: again)));
    } else {
      runApp(GuardianNoChildApp(
          notAdded: child is LiveChildNotAdded,
          onAgain: again));
    }
    return;
  }
  // A server that could not be asked can be asked again from the local home; a connected home has its own retry.
  final GuardianLocalController controller = GuardianLocalController(local,
      family: family, onRetry: serverHasPin == null ? again : null, onCleared: again);
  // Offline (the server could not be asked) with a local family: its own home, not an error.
  if (serverHasPin == null && entry == GuardianEntry.home && family != null) {
    runApp(OliveLocalGuardian(initialTheme: initialTheme, controller: controller));
    return;
  }
  runApp(OliveLiveGuardian(
    initialTheme: initialTheme,
    guardianId: guardianId,
    childId: childId,
    session: session,
    hasPin: entry != GuardianEntry.serverPinSetup,
    entry: entry,
    local: controller,
  ));
}

Future<T> _safe<T>(Future<T> Function() f, T fallback) async {
  try {
    return await f();
  } catch (_) {
    return fallback;
  }
}

/// The dev path (OLIVE_GUARDIAN_ID provisioned): a refreshable dev-login session.
Future<void> bootGuardianDev() async {
  AuthSession.devLoginEnabled = true;
  await bootLiveGuardian(
    guardianId: kLiveGuardianId,
    session: AuthSession.dev(baseUrl: kLiveBaseUrl, userId: kLiveGuardianId, refreshable: true),
  );
}

/// A connected guardian device (a stored identity).
Future<void> bootGuardianPaired(DeviceIdentity stored) =>
    bootLiveGuardian(guardianId: stored.targetId, session: _deviceSession(stored));

/// A successful redeem: store the identity FIRST, then boot the connected shell.
Future<void> completeGuardianRedeem(Map<String, dynamic> result) async {
  final identity = DeviceIdentity(
    sessionToken: result['sessionToken'] as String,
    deviceId: result['deviceId'] as String,
    role: result['role'] as String? ?? 'guardian',
    targetId: result['targetId'] as String,
    deviceCredential: result['deviceCredential'] as String?,
  );
  // A different grown-up replacing the stored sign-in must not inherit the previous account's child or half-finished
  // join. The same grown-up connecting again keeps both.
  DeviceIdentity? previous;
  try {
    previous = await DeviceIdentityStore().load();
  } catch (_) {
    previous = null;
  }
  if (previous != null && previous.targetId != identity.targetId) {
    await forgetAccountOnThisPhone();
  } else if (previous == null) {
    // A sign-in that was revoked leaves no name to compare: the child remembered from it may be another account's, and
    // the server is there to ask.
    try {
      await accountRecordStoreFor(LocalServices.current).clear();
    } catch (_) {}
  }
  await DeviceIdentityStore().save(identity);
  await bootLiveGuardian(guardianId: identity.targetId, session: _deviceSession(identity));
}

/// The grown-up's app updater (Settings > App updates, the gentle line on the home screen). Grown-up shells only: the
/// child's shell never calls this. A build with no update source, or with no native side, ends up with the feature
/// absent; any failure here leaves the app exactly as it was (an updater must never be why the app does not start).
Future<void> _startUpdater() async {
  if (UpdateHost.notifier.value != null) return;
  try {
    final AppUpdater u = await AppUpdater.forApp();
    await u.start();
    UpdateHost.notifier.value = u;
    unawaited(u.maybeCheckAtOpen());
  } catch (_) {
    UpdateHost.notifier.value = null;
  }
}

/// A grown-up role with no identity: the local family. Runs the guardian onboarding when there
/// is no local family and PIN yet, otherwise opens the offline home. [reuseStorage] keeps the
/// already-open store (the unified entry opened it to read the role).
Future<void> bootGuardianFlow(DeviceRole role, {bool reuseStorage = false}) async {
  if (!reuseStorage) await _openLocalStorage(kLocalGuardianScope);
  await showLocalChild();
  final GuardianLocalServices local = GuardianLocalServices.from(LocalServices.current);
  final LocalFamily? family = await _safe(local.families.load, null);
  final bool pinSet = await _safe(local.pin.isSet, false);
  if (family != null && pinSet) {
    unawaited(_startUpdater());
    final GuardianLocalController controller =
        GuardianLocalController(local, family: family, onConnect: _openConnect, onAccount: _openAccount,
            // Storage is opened again too: the key that sealed it was erased with it.
            onCleared: () => unawaited(bootGuardianFlow(role)));
    runApp(OliveLocalGuardian(initialTheme: defaultAppTheme, controller: controller));
    return;
  }
  // A family saved by a run that was stopped before the PIN was chosen: reopen on "Choose your PIN" (nothing asked again).
  // A family with no PIN never reaches the home, so locked features cannot exist without a PIN to open them.
  runApp(_GuardianOnboardingApp(role: role, services: local, resumeFamily: pinSet ? null : family));
}

/// Settings > Account > Connect this device: the optional code screen. "Not now" goes back.
void _openConnect(BuildContext context) {
  Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (BuildContext routeContext) => PairingRedeemScreen(
      baseUrl: kLiveBaseUrl,
      role: 'guardian',
      localFirst: true,
      onNotNow: () => Navigator.of(routeContext).pop(),
      onRedeemed: (Map<String, dynamic> r) => unawaited(completeGuardianRedeem(r)),
    ),
  ));
}

/// Settings > Account > Family account: the optional account page (make an account, sign in, add a child, invite another
/// grown-up). Everything on this phone keeps working whatever happens there.
void _openAccount(BuildContext context) => openFamilyAccount(context,
    baseUrl: kLiveBaseUrl, onCodeRedeemed: completeGuardianRedeem);

/// A connected phone with no child to show and no family of its own. Either the account was made and nobody was added to
/// it yet ([notAdded]: carry on where that stopped), or this phone does not know her and the server cannot be asked.
class GuardianNoChildApp extends StatefulWidget {
  const GuardianNoChildApp({super.key, required this.notAdded, required this.onAgain, this.service});
  final bool notAdded;

  /// Starts the shell again: a child is there now, or it is worth asking again.
  final VoidCallback onAgain;

  /// Tests supply their own. Null = the real one, on this phone's storage.
  final FamilyAccountService? service;

  @override
  State<GuardianNoChildApp> createState() => _GuardianNoChildAppState();
}

class _GuardianNoChildAppState extends State<GuardianNoChildApp> {
  late final FamilyAccountService _service =
      widget.service ?? buildFamilyAccountService(kLiveBaseUrl, onSignedOut: _returnToPairing);
  bool _left = false;

  void _again() {
    if (_left) return;
    _left = true;
    widget.onAgain();
  }

  @override
  void dispose() {
    if (widget.notAdded && widget.service == null) _service.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Olive (set up)',
        theme: buildThemeData(defaultAppTheme),
        home: widget.notAdded
            ? FamilyAccountScreen(
                service: _service, baseUrl: kLiveBaseUrl, onCodeRedeemed: completeGuardianRedeem, onChildThere: _again)
            : Builder(builder: (BuildContext context) => Scaffold(
                  key: const Key('guardianNoChildOffline'),
                  body: SafeArea(child: Center(child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
                      Icon(Icons.cloud_off, size: 40, color: Theme.of(context).colorScheme.onSurfaceVariant),
                      const SizedBox(height: 12),
                      Text("Couldn't reach the server", style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 4),
                      const Text('This phone needs it once to know which child to show.', textAlign: TextAlign.center),
                      const SizedBox(height: 16),
                      FilledButton(key: const Key('guardianNoChildAgain'), onPressed: _again, child: const Text('Try again')),
                    ]),
                  ))),
                )),
      );
}

/// The pairing screen alone, for a device that was connected and has been cut off and has no
/// local family to fall back to.
class _PairingBootApp extends StatelessWidget {
  const _PairingBootApp({required this.baseUrl});
  final String baseUrl;

  Future<void> _onRedeemed(Map<String, dynamic> result) => completeGuardianRedeem(result);

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Olive (pairing)',
    theme: buildThemeData(defaultAppTheme),
    home: PairingRedeemScreen(baseUrl: baseUrl, role: 'guardian', onRedeemed: _onRedeemed),
  );
}

/// The guardian onboarding in a bare MaterialApp (no shell exists yet). On finish it boots the
/// local flow again, which now finds the family and PIN and opens the offline home.
class _GuardianOnboardingApp extends StatelessWidget {
  const _GuardianOnboardingApp({required this.role, required this.services, this.resumeFamily});
  final DeviceRole role;
  final GuardianLocalServices services;
  final LocalFamily? resumeFamily;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Olive (set up)',
    theme: buildThemeData(defaultAppTheme),
    home: GuardianOnboardingFlow(
      role: role,
      services: services,
      resumeFamily: resumeFamily,
      serverAvailable: true,
      baseUrl: kLiveBaseUrl,
      onRedeemed: (Map<String, dynamic> r) => unawaited(completeGuardianRedeem(r)),
      onFinished: (LocalFamily _) => unawaited(bootGuardianFlow(role, reuseStorage: true)),
    ),
  );
}

/// The MaterialApp both guardian apps share: the same theme handling the live guardian always
/// had, plus the local scope above the Navigator so pushed screens can reach it.
Widget _guardianApp({
  required ThemeController theme,
  required String title,
  required Widget home,
  GuardianLocalController? local,
}) =>
    AnimatedBuilder(
      animation: theme,
      builder: (context, _) {
        final scheme = colorSchemeFor(theme.value);
        final themeData = ThemeData(colorScheme: scheme, useMaterial3: true);
        return MaterialApp(
          title: title,
          theme: themeData,
          darkTheme: themeData,
          themeMode: theme.value.brightness == ThemeBrightness.dark ? ThemeMode.dark : ThemeMode.light,
          builder: (context, child) {
            final Widget animated = AnimatedTheme(
              data: themeData,
              duration: const Duration(milliseconds: 380),
              curve: Curves.easeInOut,
              child: child!,
            );
            // The guardian shell speaks the adult's voice in the ad-hoc play notices (play_notice.dart).
            final Widget voiced = PlayAudienceScope(audience: PlayAudience.adult, child: animated);
            final Widget shell = local == null
                ? voiced
                : GuardianLocalScope(
                    controller: local,
                    // App lock + quick hide (app_lock.dart): covers the guardian app only.
                    child: AppLockGuard(
                        controller: local.services.appLock,
                        // Share this screen with another grown-up (screen_share_ui.dart): the capture target.
                        child: ShareCaptureScope(service: local.services.shares, child: voiced)));
            // The updater is reachable from the grown-up's screens only (a null updater adds nothing).
            return UpdateScope(child: shell);
          },
          home: home,
        );
      },
    );

class OliveLiveGuardian extends StatefulWidget {
  const OliveLiveGuardian({super.key, this.initialTheme = defaultAppTheme,
    required this.guardianId, required this.session, required this.hasPin,
    this.entry, this.local, this.childId});
  final AppTheme initialTheme;

  /// Resolved BEFORE this widget is constructed — either the dart-define value, or a
  /// redeemed/stored identity's own targetId.
  final String guardianId;

  /// The child this shell looks at: the one named by the build, else the one added to this phone's account
  /// ([findLiveChild]). Null means the seeded default [kLiveChildId] (widget tests, older callers).
  final String? childId;

  /// The installed [AuthSession] ([bootLiveGuardian] installs it process-wide BEFORE
  /// constructing this widget) — real for a paired device and for the explicit dev path; null
  /// only in a widget test that supplies its own transport.
  final AuthSession? session;

  /// GET /v1/me's `hasPin`, resolved BEFORE construction. `false` renders [GuardianSetupScreen]
  /// in place of the home — a hard, non-dismissible gate, re-resolved on every launch. Applies
  /// identically whether [guardianId] came from a dart-define or a redeemed pairing.
  final bool hasPin;

  /// Overrides [hasPin] with the three-way boot answer ([resolveGuardianEntry]). Null keeps the
  /// two-way behaviour tests and older callers use.
  final GuardianEntry? entry;

  /// The local family, PIN and connect hook, offered to screens below via [GuardianLocalScope].
  final GuardianLocalController? local;

  @override
  State<OliveLiveGuardian> createState() => _OliveLiveGuardianState();
}

class _OliveLiveGuardianState extends State<OliveLiveGuardian> {
  late final ThemeController _themeController = ThemeController(widget.initialTheme);

  @override
  void dispose() {
    _themeController.dispose();
    super.dispose();
  }

  Widget _home() {
    final GuardianEntry entry =
        widget.entry ?? (widget.hasPin ? GuardianEntry.home : GuardianEntry.serverPinSetup);
    switch (entry) {
      case GuardianEntry.home:
        return LiveGuardianHomeScreen(
          baseUrl: kLiveBaseUrl,
          guardianId: widget.guardianId,
          childId: widget.childId ?? kLiveChildId,
        );
      case GuardianEntry.serverPinSetup:
        return GuardianSetupScreen(
          setGuardianPin: _liveSetGuardianPin(guardianId: widget.guardianId),
          checkExistingPin: _liveCheckExistingPin(guardianId: widget.guardianId),
          onComplete: () => bootLiveGuardian(guardianId: widget.guardianId, session: widget.session!),
        );
      case GuardianEntry.localPinSetup:
        return LocalPinSetupScreen(
          service: widget.local!.services.pin,
          onDone: () => unawaited(bootLiveGuardian(guardianId: widget.guardianId, session: widget.session!)),
        );
    }
  }

  @override
  Widget build(BuildContext context) => _guardianApp(
        theme: _themeController,
        title: 'Olive (live guardian)',
        home: _home(),
        local: widget.local,
      );
}

/// The offline guardian: the local family's home, no server and no session. Same theme handling
/// as [OliveLiveGuardian].
class OliveLocalGuardian extends StatefulWidget {
  const OliveLocalGuardian({super.key, this.initialTheme = defaultAppTheme, required this.controller});
  final AppTheme initialTheme;
  final GuardianLocalController controller;

  @override
  State<OliveLocalGuardian> createState() => _OliveLocalGuardianState();
}

class _OliveLocalGuardianState extends State<OliveLocalGuardian> {
  late final ThemeController _themeController = ThemeController(widget.initialTheme);

  @override
  void dispose() {
    _themeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _guardianApp(
        theme: _themeController,
        title: 'Olive (guardian)',
        local: widget.controller,
        home: ListenableBuilder(
          listenable: widget.controller,
          builder: (BuildContext context, Widget? _) {
            final LocalFamily? f = widget.controller.family;
            return f == null ? const Scaffold(body: Center(child: CircularProgressIndicator())) : LocalGuardianHome(family: f);
          },
        ),
      );
}
