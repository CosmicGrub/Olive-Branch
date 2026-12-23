// OLIVE BRANCH — what a grown-up's phone kept with no server is all in one place, and goes where the child goes.
// Runs the real boots (guardian_boot.dart) over a real on-device store. Verified by CI (this file).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:olive_client/app_lock.dart';
import 'package:olive_client/auth_session.dart';
import 'package:olive_client/contact_labels.dart';
import 'package:olive_client/device_role.dart';
import 'package:olive_client/family_account_store.dart';
import 'package:olive_client/guardian_boot.dart';
import 'package:olive_client/guardian_home.dart';
import 'package:olive_client/guardian_home_live.dart';
import 'package:olive_client/guardian_local_scope.dart';
import 'package:olive_client/guardian_more.dart';
import 'package:olive_client/live_common.dart' show kLiveBaseUrl, kLiveChildId;
import 'package:olive_client/local_family.dart';
import 'package:olive_client/local_services.dart';
import 'package:olive_client/onboarding_draft.dart' show kPendingDeviceScope;

const MethodChannel _paths = MethodChannel('plugins.flutter.io/path_provider');
const String _ivy = 'cccccccc-0000-4000-8000-000000000007';
const Map<String, Object?> _old = <String, Object?>{'allergies': 'none'};
const Map<String, Object?> _peanut = <String, Object?>{'allergies': 'peanut'};

void main() {
  late Directory docs;

  setUp(() {
    docs = Directory.systemTemp.createTempSync('olive_scope');
    FlutterSecureStorage.setMockInitialValues(<String, String>{});
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger
        .setMockMethodCallHandler(_paths, (MethodCall _) async => docs.path);
  });
  tearDown(() {
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.setMockMethodCallHandler(_paths, null);
    AuthSession.use(null);
    LocalServices.resetForTest();
    docs.deleteSync(recursive: true);
  });

  File file(String owner, String area) => File('${docs.path}/olive_store/child.$owner.$area.json');

  /// A phone as [runLive] leaves it: storage open under the pending-device owner, a family and a PIN.
  Future<LocalServices> phone() async {
    final LocalServices s = await LocalServices.boot(childId: kPendingDeviceScope, isLive: true);
    final GuardianLocalServices g = GuardianLocalServices.from(s, pinIterations: 500);
    await g.families.save(LocalFamily.fromAnswers(
        guardianName: 'Sam', guardianLabel: 'Dad', guardianKind: GrownupKind.dad, childName: 'Ivy', age: 7));
    await g.pin.setPin('1234');
    await g.lockPrefs.save(const AppLockPrefs(lockOnLeave: false)); // straight to the home, no PIN to type
    return s;
  }

  /// Writes a document as if it was last saved on [day], or at a time nobody can tell apart from another's.
  Future<void> wrote(LocalServices s, String owner, String area, String key, Object? value, int day) async {
    await s.area(area, ownerId: owner).put(key, value);
    file(owner, area).setLastModifiedSync(DateTime(2026, 11, day));
  }

  Future<void> offline(WidgetTester t) async {
    await t.runAsync(() async {
      await bootGuardianFlow(DeviceRole.dad, reuseStorage: true);
      await Future<void>.delayed(const Duration(milliseconds: 20)); // runApp attaches on the next turn
    });
    await t.pump();
  }

  Future<void> connect(WidgetTester t, {String who = 'mom-1'}) async {
    await t.runAsync(() async {
      await bootLiveGuardian(guardianId: who,
          session: AuthSession.dev(baseUrl: kLiveBaseUrl, userId: who, refreshable: false));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await t.pump();
  }

  Future<Object?> now(WidgetTester t, String area, String key, {String? owner}) async =>
      await t.runAsync<Object?>(() => LocalServices.current.area(area, ownerId: owner).get(key));

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  }

  testWidgets('everything an unconnected phone kept before the update is there after it', (WidgetTester t) async {
    await t.runAsync(() async {
      final LocalServices s = await phone();
      await s.area('family').put('doc', 'who is in her life');
      await s.area('plan').put('plan', 'two hours');
      await s.area('colour').put('window', 'after school');
      await s.area('emergencycard').put('doc', _peanut);
      await s.area('coordination').put('doc', 'her medicines');
      await s.area('onboarding').put('draft', 'hers');
      await s.area('outbox').put('waiting', 1);
    });
    await offline(t);
    expect(LocalServices.current.childId, kOfflineChildScope);
    expect(await now(t, 'family', 'doc'), 'who is in her life');
    expect(await now(t, 'plan', 'plan'), 'two hours');
    expect(await now(t, 'colour', 'window'), 'after school');
    expect(await now(t, 'emergencycard', 'doc'), _peanut);
    expect(await now(t, 'coordination', 'doc'), 'her medicines');
    expect(await now(t, 'onboarding', 'draft', owner: kPendingDeviceScope), 'hers');
    expect(await now(t, 'onboarding', 'draft'), isNull);
    expect(await now(t, 'outbox', 'waiting'), isNull);
    await close(t);
  });

  testWidgets('a phone that is already connected gets them too, for the child on its account', (WidgetTester t) async {
    await t.runAsync(() async {
      final LocalServices s = await phone();
      await s.area('family').put('doc', 'who is in her life');
      await s.area('emergencycard', ownerId: kLiveChildId).put('doc', _peanut);
      await accountRecordStoreFor(s).save(AccountRecord(stage: AccountStage.childAdded, childId: _ivy, at: DateTime.utc(2026, 11)));
    });
    await connect(t);
    expect(LocalServices.current.childId, _ivy);
    expect(await now(t, 'family', 'doc'), 'who is in her life');
    expect(await now(t, 'emergencycard', 'doc'), _peanut);
    await close(t);
  });

  testWidgets('an account made and left before a child was added opens the phone\'s own home, with the account page in reach',
      (WidgetTester t) async {
    await t.runAsync(() async {
      final LocalServices s = await phone();
      await s.area('emergencycard').put('doc', _peanut);
      await accountRecordStoreFor(s).save(AccountRecord(stage: AccountStage.signedUp, at: DateTime.utc(2026, 11)));
    });
    await connect(t);
    expect(find.byType(LiveGuardianHomeScreen), findsNothing);
    expect(find.byType(GuardianHome), findsOneWidget);
    expect(GuardianLocalScope.maybeOf(t.element(find.byType(GuardianHome)))?.onAccount, isNotNull);
    expect(await now(t, 'emergencycard', 'doc'), _peanut);
    await close(t);
  });

  testWidgets('the offline home, More and this phone\'s storage are about the same child', (WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(800, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.runAsync(phone);
    await offline(t);
    expect(t.widget<GuardianHome>(find.byType(GuardianHome)).childId, LocalServices.current.childId);
    await t.ensureVisible(find.text('More'));
    await t.tap(find.text('More'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(t.widget<GuardianMoreScreen>(find.byType(GuardianMoreScreen)).childId, LocalServices.current.childId);
    await close(t);
  });

  testWidgets('an allergy added offline is on the card after connecting, and after signing out again',
      (WidgetTester t) async {
    await t.runAsync(() async {
      final LocalServices s = await phone();
      await wrote(s, kLiveChildId, 'emergencycard', 'doc', _old, 1);
    });
    await offline(t);
    expect(await now(t, 'emergencycard', 'doc'), _old);
    await t.runAsync(() => LocalServices.current
        .area('emergencycard', ownerId: t.widget<GuardianHome>(find.byType(GuardianHome)).childId).put('doc', _peanut));
    await connect(t);
    expect(LocalServices.current.childId, kLiveChildId);
    expect(await now(t, 'emergencycard', 'doc'), _peanut);
    await t.runAsync(() => LocalServices.current.area('emergencycard').put('doc', 'edited while connected'));
    await offline(t);
    expect(await now(t, 'emergencycard', 'doc'), 'edited while connected');
    await close(t);
  });

  testWidgets('an allergy added on the offline home goes to the child added to the account', (WidgetTester t) async {
    await t.runAsync(() async {
      final LocalServices s = await phone();
      await wrote(s, kOfflineChildScope, 'emergencycard', 'doc', _old, 1);
    });
    await offline(t);
    await t.runAsync(() async {
      final String? child = t.widget<GuardianHome>(find.byType(GuardianHome)).childId;
      await LocalServices.current.area('emergencycard', ownerId: child).put('doc', _peanut);
      await accountRecordStoreFor(LocalServices.current)
          .save(AccountRecord(stage: AccountStage.childAdded, childId: _ivy, at: DateTime.utc(2026, 11)));
    });
    await connect(t);
    expect(LocalServices.current.childId, _ivy);
    expect(await now(t, 'emergencycard', 'doc'), _peanut);
    await close(t);
  });

  testWidgets('another account on the same phone never opens the first one\'s notes, and the first finds them again',
      (WidgetTester t) async {
    await t.runAsync(() async {
      final LocalServices s = await phone();
      await wrote(s, kOfflineChildScope, 'emergencycard', 'doc', _peanut, 1);
    });
    await connect(t);
    expect(await now(t, 'emergencycard', 'doc', owner: kLiveChildId), _peanut);

    await connect(t, who: 'someone-else');
    expect(await now(t, 'emergencycard', 'doc'), isNull);
    expect(await now(t, 'emergencycard', 'doc', owner: kLiveChildId), isNull, reason: 'More asks by the id it carries');
    await t.runAsync(() => LocalServices.current.area('emergencycard', ownerId: kLiveChildId).put('doc', _old));
    expect(await now(t, 'emergencycard', 'doc'), _old);

    // Nor when the account names its child: the first family's notes are not carried over to her.
    await t.runAsync(() => accountRecordStoreFor(LocalServices.current)
        .save(AccountRecord(stage: AccountStage.childAdded, childId: _ivy, at: DateTime.utc(2026, 11))));
    await connect(t, who: 'someone-else');
    expect(LocalServices.current.childId, _ivy);
    expect(await now(t, 'emergencycard', 'doc'), isNull);

    await t.runAsync(() => accountRecordStoreFor(LocalServices.current).clear());
    await connect(t);
    expect(await now(t, 'emergencycard', 'doc'), _peanut);
    await close(t);
  });

  testWidgets('of two older copies the newest is shown, the other is set aside, and it happens once',
      (WidgetTester t) async {
    await t.runAsync(() async {
      final LocalServices s = await phone();
      await wrote(s, kLiveChildId, 'emergencycard', 'doc', _peanut, 9);
      await wrote(s, kOfflineChildScope, 'emergencycard', 'doc', _old, 5);
      await wrote(s, kPendingDeviceScope, 'coordination', 'doc', 'newer', 9);
      await wrote(s, kOfflineChildScope, 'coordination', 'doc', 'older', 5);
      // Different things in the same area are both kept.
      await wrote(s, kPendingDeviceScope, 'growing', 'capsule', 'hello', 3);
      await wrote(s, kLiveChildId, 'growing', 'height', 'a mark', 4);
    });
    await offline(t);
    expect(await now(t, 'emergencycard', 'doc'), _peanut);
    expect(await now(t, 'coordination', 'doc'), 'newer');
    expect(await now(t, 'growing', 'capsule'), 'hello');
    expect(await now(t, 'growing', 'height'), 'a mark');
    expect(await t.runAsync(() => LocalServices.current.store.quarantined()), 2);
    await t.runAsync(() => LocalServices.current.area('emergencycard').clear());
    await offline(t);
    expect(await now(t, 'emergencycard', 'doc'), isNull, reason: 'what a grown-up cleared does not come back');
    expect(await t.runAsync(() => LocalServices.current.store.quarantined()), 2);
    await close(t);
  });

  testWidgets('when nobody can tell which copy is newer, the one not shown is kept aside', (WidgetTester t) async {
    await t.runAsync(() async {
      final LocalServices s = await phone();
      await wrote(s, kOfflineChildScope, 'emergencycard', 'doc', _peanut, 5);
      await wrote(s, kLiveChildId, 'emergencycard', 'doc', _old, 5);
    });
    await offline(t);
    expect(await now(t, 'emergencycard', 'doc'), _peanut);
    final List<String> kept = <String>[
      for (final FileSystemEntity e in Directory('${docs.path}/olive_store/quarantine').listSync()) e.uri.pathSegments.last,
    ];
    expect(kept.single, startsWith('child.$kLiveChildId.emergencycard.'));
    expect(kept.single, endsWith('.conflict'));
    await close(t);
  });
}
