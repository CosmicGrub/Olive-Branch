// OLIVE BRANCH — the live boot run for real, up to the root widget it installs: a device cut off DURING the boot stays on
// the pairing screen, and an account with no child yet comes back to a home that can finish it. Storage is a real
// directory (path_provider and secure storage answered by the test); the network refuses everything, as flutter_test does.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:olive_client/auth_session.dart';
import 'package:olive_client/contact_labels.dart';
import 'package:olive_client/device_identity.dart';
import 'package:olive_client/family_account_store.dart';
import 'package:olive_client/guardian_boot.dart';
import 'package:olive_client/guardian_home_live.dart';
import 'package:olive_client/guardian_local_scope.dart';
import 'package:olive_client/kiosk_channel.dart';
import 'package:olive_client/live_common.dart';
import 'package:olive_client/local_family.dart';
import 'package:olive_client/local_repositories.dart';
import 'package:olive_client/local_services.dart';
import 'package:olive_client/local_store.dart';
import 'package:olive_client/main_live.dart';
import 'package:olive_client/onboarding_draft.dart';
import 'package:olive_client/onboarding_flow.dart';

const String _child = 'bbbbbbbb-0000-4000-8000-000000000002';
const String _guardian = 'cccccccc-0000-4000-8000-000000000003';

class _Pairing extends StatelessWidget {
  const _Pairing();
  @override
  Widget build(BuildContext context) => const MaterialApp(home: Text('pairing', key: Key('pairing')));
}

class _NoEvents extends MockStreamHandler {
  @override
  void onListen(Object? arguments, MockStreamHandlerEventSink events) {}
  @override
  void onCancel(Object? arguments) {}
}

/// A stored identity whose token has lapsed, on a server that says this device was cut off.
AuthSession _revoked(String role, String id) => AuthSession.device(
      baseUrl: kLiveBaseUrl,
      identity: DeviceIdentity(sessionToken: 'lapsed', deviceId: 'd1', role: role, targetId: id, deviceCredential: 'cred'),
      client: MockClient((http.Request _) async => http.Response(jsonEncode(<String, String>{'error': 'device_revoked'}), 401)),
      onSignedOut: () => runApp(const _Pairing()),
    );

/// The same device with no signal.
AuthSession _offline(String role, String id) => AuthSession.device(
      baseUrl: kLiveBaseUrl,
      identity: DeviceIdentity(sessionToken: 'lapsed', deviceId: 'd1', role: role, targetId: id, deviceCredential: 'cred'),
      client: MockClient((http.Request _) async => throw http.ClientException('no signal')),
      onSignedOut: () => runApp(const _Pairing()),
    );

void main() {
  late Directory docs;
  const MethodChannel paths = MethodChannel('plugins.flutter.io/path_provider');

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    docs = Directory.systemTemp.createTempSync('olive_live_boot_');
    FlutterSecureStorage.setMockInitialValues(<String, String>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(paths, (MethodCall _) async => docs.path)
      ..setMockStreamHandler(KioskChannel.eventChannel, _NoEvents());
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(paths, null)
      ..setMockStreamHandler(KioskChannel.eventChannel, null);
    AuthSession.use(null);
    LocalServices.resetForTest();
    try {
      docs.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<void> boot(WidgetTester t, Future<void> Function() f) async {
    await t.runAsync(f);
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
  }

  group('cut off during the boot: the pairing screen stays', () {
    testWidgets('a guardian phone', (WidgetTester t) async {
      final AuthSession s = _revoked('guardian', _guardian);
      await boot(t, () => bootLiveGuardian(guardianId: _guardian, session: s));
      expect(s.hasEnded, isTrue);
      expect(find.byType(OliveLiveGuardian), findsNothing);
      expect(find.byKey(const Key('pairing')), findsOneWidget);
    });

    testWidgets('a child tablet that had finished the tour: the remembered yes does not open her home', (WidgetTester t) async {
      await t.runAsync(() async {
        await LocalServices.boot(childId: _child, isLive: true);
        await ProfileCacheRepository(LocalServices.current.area('profile', ownerId: _child)).markOnboarded();
      });
      await boot(t, () => bootChildForTest(childId: _child, session: _revoked('child', _child)));
      expect(find.byType(OliveLive), findsNothing);
      expect(find.byKey(const Key('pairing')), findsOneWidget);
    });

    testWidgets('a child tablet that had not: the tour does not open either', (WidgetTester t) async {
      await boot(t, () => bootChildForTest(childId: _child, session: _revoked('child', _child)));
      expect(find.byType(OnboardingFlowScreen), findsNothing);
      expect(find.byKey(const Key('pairing')), findsOneWidget);
    });

    testWidgets('a child tablet with her answers still waiting to be sent', (WidgetTester t) async {
      await t.runAsync(() async {
        await LocalServices.boot(childId: _child, isLive: true);
        await LocalOnboardingDraftRepository(LocalServices.current.area('onboarding', ownerId: kPendingDeviceScope))
            .save(const OnboardingDraft(name: 'Ivy', age: 8, gender: 'girl', complete: true));
      });
      await boot(t, () => bootChildForTest(childId: _child, session: _revoked('child', _child)));
      expect(find.byType(OliveLive), findsNothing);
      expect(find.byKey(const Key('pairing')), findsOneWidget);
      await t.pump(const Duration(hours: 1)); // the bounded retries run out
    });
  });

  testWidgets('no signal is not "cut off": her home still opens on the remembered yes', (WidgetTester t) async {
    await t.runAsync(() async {
      await LocalServices.boot(childId: _child, isLive: true);
      await ProfileCacheRepository(LocalServices.current.area('profile', ownerId: _child)).markOnboarded();
    });
    await boot(t, () => bootChildForTest(childId: _child, session: _offline('child', _child)));
    // runApp drew its first frame in real time and the test's clock starts behind it: a spinner on that frame complains.
    expect(t.takeException(), anyOf(isNull, isAssertionError));
    expect(find.byType(OliveLive), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  group('signed up, then closed before adding a child', () {
    Future<void> setUpPhone(WidgetTester t, {AccountRecord? record}) => t.runAsync(() async {
          await LocalServices.boot(childId: 'guardian-device', guardianId: 'local-guardian', isLive: true);
          final GuardianLocalServices local = GuardianLocalServices.from(LocalServices.current, pinIterations: 1000);
          await local.families.save(const LocalFamily(
              guardianName: 'Sam', guardianLabel: 'Mom', guardianKind: GrownupKind.mom, childName: 'Ivy', age: 8));
          await local.pin.setPin('4829');
          if (record != null) await accountRecordStoreFor(LocalServices.current).save(record);
        });

    testWidgets('the next start opens the local home, where the account can be finished', (WidgetTester t) async {
      await setUpPhone(t, record: AccountRecord(stage: AccountStage.signedUp, at: DateTime.utc(2026, 11, 15)));
      await boot(t, () => bootLiveGuardian(guardianId: _guardian, session: _offline('guardian', _guardian)));
      expect(find.byType(LiveGuardianHomeScreen), findsNothing);
      expect(find.byType(OliveLocalGuardian), findsOneWidget);
      final GuardianLocalController c = t.widget<OliveLocalGuardian>(find.byType(OliveLocalGuardian)).controller;
      expect(c.onAccount, isNotNull, reason: 'the way back to adding the child');
      await t.pumpWidget(const SizedBox());
    });
  });

  testWidgets('another account on a phone that already belongs to one does not open its child records', (WidgetTester t) async {
    const String other = 'eeeeeeee-0000-4000-8000-000000000005';
    for (final (String who, bool sees) in <(String, bool)>[(_guardian, true), (other, false), (_guardian, true)]) {
      await boot(t, () => bootLiveGuardian(guardianId: who, session: _offline('guardian', who)));
      expect(t.takeException(), anyOf(isNull, isAssertionError)); // see above: the first frame's clock
      await t.runAsync(() async {
        final LocalNamespace family = LocalServices.current.area('family');
        if (await LocalServices.current.area('account').get('test') == null) {
          await LocalServices.current.area('account').put('test', true);
          await family.put('snapshot', <String, Object?>{'of': _guardian});
        }
        expect(await family.get('snapshot'), sees ? isNotNull : isNull, reason: who);
        // The More hub asks by the id it carries.
        expect(await LocalServices.current.area('emergencycard', ownerId: kLiveChildId).list(), isEmpty);
        expect(LocalServices.current.scopeChild(kLiveChildId), LocalServices.current.scopeChild());
      });
      await t.pumpWidget(const SizedBox());
    }
  });

  test('an account waits for a child only when it was made here and has none', () async {
    final MemoryAccountRecordStore r = MemoryAccountRecordStore();
    Future<bool> waits({bool names = false}) => accountWaitsForChild(buildNamesChild: names, record: r);
    expect(await waits(), isFalse, reason: 'a phone paired with a code has no record');
    await r.save(AccountRecord(stage: AccountStage.signedUp, at: DateTime.utc(2026)));
    expect(await waits(), isTrue);
    expect(await waits(names: true), isFalse);
    await r.save(AccountRecord(stage: AccountStage.childAdded, childId: _child, at: DateTime.utc(2026)));
    expect(await waits(), isFalse);
  });
}
