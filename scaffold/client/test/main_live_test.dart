// OLIVE BRANCH — main_live.dart tests: the new device-pairing-provisioning
// boot branch. docs/superpowers/specs/2026-09-12-device-pairing
// -provisioning-design.md.
//
// `main()` itself calls `Firebase.initializeApp()` and reads real on-device
// secure storage before ever calling `runApp()`, neither of which
// `flutter test`'s harness can honestly exercise (no platform channels) —
// the same reason this file, like every OTHER top-level entry point in this
// client, has never had a `main_live_test.dart` before this pass. Two
// real, complementary things ARE testable and both are covered below:
//
//  A. WIDGET — [OliveLive] itself (public, unlike the private boot helpers
//     that call it) accepts the resolved childId/sessionToken this file's
//     new boot branch computes, and genuinely threads them into the real
//     KioskShell/LiveChildHomeScreen tree — proven by construction, not by
//     re-running main().
//  B. SOURCE STRUCTURE — the boot-branch DECISION itself (bool.hasEnvironment,
//     not a defaultValue comparison; the dart-define path staying
//     unconditional when the define IS set) is a real, load-bearing
//     property no widget test can observe (it's resolved before any widget
//     exists), so it's asserted directly against this file's own source —
//     the identical technique packages/transport/test/transport.test.mjs's
//     own "I contract" section already uses for Dart source it can't
//     otherwise exercise, applied here in Dart instead of Node.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:olive_client/child_home_live.dart';
import 'package:olive_client/kiosk_channel.dart';
import 'package:olive_client/kiosk_shell.dart';
import 'package:olive_client/main_live.dart';
import 'package:olive_client/theme.dart';

void main() {
  group('A — OliveLive widget threads the resolved boot identity through', () {
    // Same setup kiosk_shell_test.dart's own header requires: no native
    // kiosk bridge exists under `flutter test`, and the event channel needs
    // SOME handler registered or listening throws.
    const eventChannel = KioskChannel.eventChannel;
    setUp(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventChannel, _NoOpStreamHandler());
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventChannel, null);
    });

    testWidgets('a redeemed device builds the real kiosk tree '
        'for its OWN childId, not the seed default', (tester) async {
      await tester.pumpWidget(const OliveLive(
        initialTheme: defaultAppTheme, childId: 'redeemed-child-42', session: null));
      await tester.pump();
      expect(find.byType(KioskShell), findsOneWidget);
      final home = tester.widget<LiveChildHomeScreen>(find.byType(LiveChildHomeScreen));
      expect(home.childId, 'redeemed-child-42');
      expect(home.calls, isNotNull, reason: 'calls are owned above the kiosk shell, which replaces her home');
    });

    testWidgets('a locally paired tablet (localHome) reaches her home with no session and asks no server at all', (tester) async {
      final List<String> requests = <String>[];
      final http.Client dead = MockClient((http.Request r) async {
        requests.add('${r.method} ${r.url.path}');
        throw http.ClientException('no route to host');
      });
      await http.runWithClient(() async {
        await tester.pumpWidget(const OliveLive(
            initialTheme: defaultAppTheme, childId: 'kid-1', session: null,
            localHome: true, localName: 'Ivy', localAge: 6));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 30));
        final home = tester.widget<LiveChildHomeScreen>(find.byType(LiveChildHomeScreen));
        expect(home.localOnly, isTrue);
        expect(home.calls, isNull);
        expect(home.localName, 'Ivy');
        expect(home.localAge, 6);
        expect(find.byKey(const Key('childOfflineIcon')), findsNothing);
        expect(find.byIcon(Icons.cloud_off), findsNothing);
        expect(requests, isEmpty, reason: 'no request on the local path: $requests');
      }, () => dead);
    });

    testWidgets('the dart-define path builds the identical tree shape',
        (tester) async {
      await tester.pumpWidget(const OliveLive(
        initialTheme: defaultAppTheme, childId: 'dart-define-child', session: null));
      await tester.pump();
      expect(find.byType(KioskShell), findsOneWidget);
      final home = tester.widget<LiveChildHomeScreen>(find.byType(LiveChildHomeScreen));
      expect(home.childId, 'dart-define-child');
    });
  });

  group('B — the boot-branch decision itself, asserted against this file\'s own source', () {
    final src = File('lib/main_live.dart').readAsStringSync();

    // The dart-defines moved to live_common.dart when the two live targets became one entry point.
    final common = File('lib/live_common.dart').readAsStringSync();

    test('detects the dart-define via bool.hasEnvironment, never a defaultValue comparison '
        '(the two are NOT the same question — see live_common.dart)', () {
      expect(common, contains("bool.hasEnvironment('OLIVE_CHILD_ID')"));
      expect(src, contains('const _hasChildIdDartDefine = kHasChildIdDartDefine;'));
    });

    test('the boot decision is gated on that exact flag, and nothing is read from the device first', () {
      final String live = src.split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');
      expect(live, contains('hasChildDefine: _hasChildIdDartDefine'));
      expect(live.indexOf('hasChildDefine: _hasChildIdDartDefine'),
          lessThan(live.indexOf('DeviceIdentityStore().load()')));
    });

    test('a missing stored identity is what actually triggers the pairing screen', () {
      expect(src, contains('DeviceIdentityStore().load()'));
      expect(src, contains('if (stored == null)'));
    });

    test('the pairing screen it boots into is the real PairingRedeemScreen, compiled '
        'for role: child', () {
      expect(src, contains("PairingRedeemScreen(baseUrl: baseUrl, role: 'child'"));
    });

    test('a successful redeem persists the identity before re-entering the app', () {
      expect(src, contains('DeviceIdentityStore().save(identity)'));
    });

    test('device_revoked is recognized distinctly (not folded into the generic catch); '
        'the AuthSession clears the stored identity and the shell returns to pairing', () {
      expect(src, contains('on DeviceRevokedException'));
      expect(src, contains('onSignedOut: _returnToPairing'));
      expect(src, isNot(contains('DeviceIdentityStore().clear()')));
    });

    test('a paired device boots on a real AuthSession built from its stored identity; '
        'the dev path is opt-in and devLoginFor is never called here', () {
      expect(src, contains('session: _deviceSession(identity)'));
      expect(src, contains("deviceCredential: result['deviceCredential'] as String?"));
      expect(File('lib/live_common.dart').readAsStringSync(), contains("bool.fromEnvironment('OLIVE_DEV_LOGIN')"));
      expect(src, contains('AuthSession.devLoginEnabled = _devLoginDartDefine;'));
      expect(RegExp(r'await devLoginFor\(').hasMatch(src), isFalse);
    });
  });

  group('C — Automatic First-Run Detection\'s own boot gate (docs/superpowers/'
      'specs/2026-09-14-automatic-first-run-detection-design.md), asserted '
      'against this file\'s own source, mirroring Group B\'s own technique', () {
    final src = File('lib/main_live.dart').readAsStringSync();

    test('BOTH boot paths go through _bootWithOnboardingGate now, never '
        '_bootLiveApp directly -- applies identically regardless of how '
        'identity was resolved', () {
      expect(src, contains(
        'await _bootWithOnboardingGate(childId: stored!.targetId, session: _deviceSession(stored));'));
      expect(src, contains(
        'await _bootWithOnboardingGate(childId: _dartDefineChildId, session: _devSession());'));
      expect(src, contains(
        'await _bootWithOnboardingGate(childId: identity.targetId, session: _deviceSession(identity));'));
    });

    test('hasOnboarded is fetched fresh from GET /v1/me before deciding the '
        'boot branch and re-checked every launch; the server\'s answer always '
        'wins, and the device\'s remembered answer is ONLY the fallback for an '
        'unreachable server (audit C-06: an onboarded child who boots offline '
        'does not restart onboarding)', () {
      expect(src, contains("me['hasOnboarded'] == true"));
      expect(src, contains('fetch: () => _fetchHasOnboarded(childId, token), cache: profile);'));
      expect(src, contains('final hasOnboarded = await resolveHasOnboarded('));
    });

    test('hasOnboarded true proceeds straight into _bootLiveApp (KioskShell/'
        'ChildHome); false runs _OnboardingBootApp instead', () {
      expect(src, contains('if (hasOnboarded) {'));
      expect(src, contains('await _bootLiveApp(childId: childId, session: session);'));
      expect(src, contains('runApp(_OnboardingBootApp('));
    });

    test('a network/token-resolution failure fails CLOSED to the onboarding '
        'branch (hasOnboarded false), never a silent pass into KioskShell -- '
        'the same "a broken network must never look like ..." discipline '
        '_verifyGuardianPin already documents, applied here', () {
      // The fetch itself now THROWS when the server cannot be asked, so
      // resolveHasOnboarded (local_repositories.dart, tested directly in
      // local_repositories_test.dart) can fall back to the remembered answer —
      // and with none remembered it returns false: still fail-closed.
      expect(src, contains("if (token == null) throw StateError('no session token: server not asked');"));
    });

    test('_OnboardingBootApp runs the UNCHANGED OnboardingFlowScreen -- the '
        'identical sequence already reached via "Redo the welcome tour", '
        'nothing new invented -- with real live wiring, and its own '
        'onComplete is exactly what proceeds into _bootLiveApp', () {
      expect(src, contains('home: OnboardingFlowScreen('));
      expect(src, contains('onComplete: onOnboarded,'));
      // Finishing the tour is remembered on this device, then proceeds into
      // _bootLiveApp exactly as before.
      expect(src, contains('await profile.markOnboarded();'));
      expect(src, contains('await _bootLiveApp(childId: childId, session: session);'));
    });

    test('_OnboardingBootApp NEVER references KioskShell anywhere in its own '
        'class body -- kiosk lock-task structurally cannot engage while this '
        'branch is on screen, not merely "doesn\'t happen to today"', () {
      final start = src.indexOf('class _OnboardingBootApp');
      final end = src.indexOf('class OliveLive extends StatefulWidget');
      expect(start, greaterThan(-1), reason: '_OnboardingBootApp class not found');
      expect(end, greaterThan(start), reason: 'OliveLive class not found after it');
      final classBody = src.substring(start, end);
      expect(classBody, isNot(contains('KioskShell')));
    });
  });

  group('D — pairing LAST (owner request 2026-11-08), asserted against both '
      "entry points' own source", () {
    final src = File('lib/main_live.dart').readAsStringSync();
    final guardian = File('lib/main_live_guardian.dart').readAsStringSync();
    // Code only, so a comment mentioning a name never trips an assertion.
    String code(String t) =>
        t.split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');

    test('a fresh Kid device boots into the welcome questions (FirstRunFlow), not the bare code screen', () {
      final start = src.indexOf('Future<void> _startKidFirstRun()');
      final end = src.indexOf('/// The explicit dev-login session');
      expect(start, greaterThan(-1));
      expect(end, greaterThan(start));
      final branch = src.substring(start, end);
      expect(branch, contains('_FirstRunApp('));
      expect(branch, isNot(contains('_PairingBootApp')));
      expect(src, contains('home: FirstRunFlow('));
      // ... and the unified entry reaches it for the Kid role (live_boot_plan.dart decides).
      expect(src, contains('case BootRoute.kidFirstRun:'));
      expect(src, contains('await _startKidFirstRun();'));
    });

    test('the draft lives under the pending-device owner; the literal demo-child never appears in code', () {
      expect(src, contains("area('onboarding', ownerId: kPendingDeviceScope)"));
      expect(code(src), isNot(contains("'demo-child'")));
      expect(code(File('lib/first_run_flow.dart').readAsStringSync()), isNot(contains("'demo-child'")));
    });

    test('the identity is stored FIRST, then the boot gate delivers the draft, then her home', () {
      final redeem = src.indexOf('Future<void> _completeRedeem(');
      expect(redeem, greaterThan(-1));
      final body = src.substring(redeem, src.indexOf('class _FirstRunApp'));
      expect(body.indexOf('DeviceIdentityStore().save(identity)'), greaterThan(-1));
      expect(body.indexOf('DeviceIdentityStore().save(identity)'),
          lessThan(body.indexOf('_bootWithOnboardingGate(')));
      final gate = src.substring(src.indexOf('Future<void> _bootWithOnboardingGate('),
          src.indexOf('Future<void> main()'));
      expect(gate.indexOf('deliverPendingDraft('), greaterThan(-1));
      expect(gate.indexOf('deliverPendingDraft('), lessThan(gate.indexOf('resolveHasOnboarded(')));
      // A waiting draft means the tour is done: straight to her home, no second tour.
      expect(gate, contains('delivery.first != DraftSyncOutcome.nothingPending'));
    });

    test('a device that was cut off while booting stays on the pairing screen', () {
      final gate = code(src.substring(src.indexOf('Future<void> _bootWithOnboardingGate('), src.indexOf('Future<void> runLive(')));
      const check = 'if (session.hasEnded) return;';
      final afterDelivery = gate.indexOf(check, gate.indexOf('deliverPendingDraft('));
      expect(afterDelivery, greaterThan(-1));
      expect(afterDelivery, lessThan(gate.indexOf('_bootLiveApp(')));
      final afterAsking = gate.indexOf(check, gate.indexOf('resolveHasOnboarded('));
      expect(afterAsking, greaterThan(-1));
      expect(afterAsking, lessThan(gate.indexOf('if (hasOnboarded)')));
      final boot = code(src.substring(src.indexOf('Future<void> _bootLiveApp('), src.indexOf('Future<String?> _resolveSessionToken(')));
      expect(boot.indexOf(check), greaterThan(boot.indexOf('_fetchInitialTheme(childId)')));
      expect(boot.indexOf(check), lessThan(boot.indexOf('runApp(')));
    });

    test('a phone-only grant takes the code away in the running app, not only after a restart', () {
      final boot = code(src.substring(src.indexOf('Future<void> _bootLocalPaired('), src.indexOf('Future<bool> _safeBool(')));
      expect(boot, contains('bool noCode() => phoneOnly || lapsed();'));
      expect(boot.indexOf('phoneOnly = true;'), greaterThan(boot.indexOf('onPhoneOnly:')));
      expect(boot, contains('noCode() ? false : unlock.verifyBool(pin)'));
      expect(boot, contains('phoneOnlyWhen: noCode'));
    });

    test('delivery asks the server first (its profile wins), then writes through the session', () {
      final attempt = src.substring(src.indexOf('Future<DraftSyncOutcome> _attemptDraftSync('),
          src.indexOf('/// The Automatic First-Run Detection boot gate itself'));
      expect(attempt, contains('syncOnboardingDraft('));
      expect(attempt, contains('_fetchHasOnboarded('));
      expect(attempt, contains('api.putChildGender(childId, gender)'));
      expect(attempt, isNot(contains('devLoginFor')));
    });

    test('the dev paths are untouched: OLIVE_CHILD_ID still skips identity, role and pairing entirely', () {
      final main = code(src.substring(src.indexOf('Future<void> runLive('), src.indexOf('AuthSession _devSession()')));
      expect(main.indexOf('if (dev == BootRoute.childDev) {'),
          lessThan(main.indexOf('DeviceIdentityStore().load()')));
      expect(main.indexOf('if (dev == BootRoute.guardianDev) {'),
          lessThan(main.indexOf('DeviceIdentityStore().load()')));
      expect(main.indexOf('if (dev == BootRoute.childDev) {'), lessThan(main.indexOf('_loadRole()')));
      expect(main, contains('AuthSession.devLoginEnabled = true;'));
      expect(main, contains(
          'await _bootWithOnboardingGate(childId: _dartDefineChildId, session: _devSession());'));
      expect(File('lib/live_common.dart').readAsStringSync(), contains("bool.fromEnvironment('OLIVE_DEV_LOGIN')"));
      expect(src, contains('const _devLoginDartDefine = kDevLoginDartDefine;'));
    });

    test('a device that was connected and cut off returns to the code screen alone, '
        'without re-asking the questions', () {
      expect(src, contains('runApp(const _PairingBootApp(baseUrl: _dartDefineBaseUrl))'));
    });

    test('the GUARDIAN shell is local-first now (role-first, MASTERFILE 8.5.9): the local family and a local PIN '
        'come before anything that needs a server, and Connect this device is the LAST, optional step', () {
      final boot = File('lib/guardian_boot.dart').readAsStringSync();
      final onboarding = File('lib/guardian_onboarding.dart').readAsStringSync();
      expect(boot, contains('GuardianOnboardingFlow('));
      expect(boot, contains("role: 'guardian'"));
      expect(boot, contains('localFirst: true'));
      expect(boot, isNot(contains('FirstRunFlow')));
      expect(boot, isNot(contains('closingStep')));
      // The order inside the onboarding: you, her, zone, pin, then connect (last).
      expect(onboarding, contains('enum GuardianOnboardingStage { you, her, zone, pin, connect }'));
      expect(onboarding, contains('localFirst: true'));
      // The thin wrapper no longer carries a boot of its own.
      expect(guardian, isNot(contains('PairingRedeemScreen(')));
      // The standalone "connect first" copy is still what a cut-off guardian with no local family sees.
      final screen = File('lib/pairing_redeem_screen.dart').readAsStringSync();
      expect(screen, contains("widget.role == 'guardian'"));
      expect(screen, contains('PIN is kept safely on your account'));
    });
  });
}

/// Mirrors kiosk_shell_test.dart's own identical helper — the event channel
/// needs a real handler under `flutter test` or listening to it throws.
class _NoOpStreamHandler extends MockStreamHandler {
  @override
  void onListen(Object? arguments, MockStreamHandlerEventSink events) {}
  @override
  void onCancel(Object? arguments) {}
}
