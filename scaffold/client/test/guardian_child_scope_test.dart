// OLIVE BRANCH — one owner for a child's records on a grown-up's phone: the home and the More hub open the same ones, a
// second account on the same phone does not open the first one's, and nothing an earlier version wrote is lost.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:olive_client/care_local.dart';
import 'package:olive_client/care_local_screens.dart';
import 'package:olive_client/care_screens.dart';
import 'package:olive_client/contact_labels.dart';
import 'package:olive_client/family_structure_logic.dart';
import 'package:olive_client/family_structure_store.dart';
import 'package:olive_client/guardian_child_scope.dart';
import 'package:olive_client/guardian_home.dart';
import 'package:olive_client/guardian_local_scope.dart';
import 'package:olive_client/guardian_more.dart';
import 'package:olive_client/guardian_settings_hub.dart';
import 'package:olive_client/live_common.dart';
import 'package:olive_client/local_family.dart';
import 'package:olive_client/local_guardian_home.dart';
import 'package:olive_client/local_services.dart';
import 'package:olive_client/onboarding_draft.dart';

const String _a = 'aaaaaaaa-1111-4000-8000-00000000000a';
const String _b = 'bbbbbbbb-1111-4000-8000-00000000000b';
const String _herId = 'dddddddd-0000-4000-8000-00000000000d';
const FamilyPrincipal _me = FamilyPrincipal(roleName: 'guardian', userId: 'local-guardian');

void main() {
  late LocalServices phone;
  setUp(() {
    phone = LocalServices.memory(childId: kOldGuardianDeviceScope, isLive: true, demoSeeds: false);
    LocalServices.install(phone);
    CareService.resetShared();
  });
  tearDown(() {
    LocalServices.resetForTest();
    CareService.resetShared();
  });

  Future<void> addHome(String name) => localFamilyService.addChange(_me,
      actorName: 'Mom', yearsOld: 8, timing: Timing.now.toJson(),
      op: <String, Object?>{'op': 'put_home', 'home': <String, Object?>{'id': 'h1', 'name': name, 'childSleeps': true}});
  Future<List<String>> homes() async =>
      <String>[for (final Home h in (await localFamilyService.overview(_me, yearsOld: 8)).intended.homes) h.name];

  // A restart: the same storage, opened the way the boot opens it.
  void reopen() => LocalServices.install(phone);

  group('accounts on one phone', () {
    test('the second account does not open the first one\'s family structure; the first finds it again', () async {
      await useConnectedChildScope(guardianId: _a, childId: kLiveChildId);
      await addHome('The yellow house');
      reopen();
      await useConnectedChildScope(guardianId: _b, childId: kLiveChildId);
      expect(await homes(), isEmpty);
      // Asked for by the id the shell carries (the More hub does), it is still the second account's own.
      expect(LocalServices.current.scopeChild(kLiveChildId), LocalServices.current.scopeChild());
      await addHome('Another family');
      reopen();
      await useConnectedChildScope(guardianId: _a, childId: kLiveChildId);
      expect(await homes(), <String>['The yellow house']);
    });

    test('the first account and the offline home are one: nothing vanishes on connecting or signing out', () async {
      await useOfflineChildScope();
      await addHome('The yellow house');
      reopen();
      await useConnectedChildScope(guardianId: _a, childId: kLiveChildId);
      expect(await homes(), <String>['The yellow house']);
      reopen();
      await useOfflineChildScope();
      expect(await homes(), <String>['The yellow house']);
    });

    test('a child the account named has her own records', () async {
      await useConnectedChildScope(guardianId: _a, childId: _herId);
      expect(LocalServices.current.childId, _herId);
    });
  });

  group('what an earlier version wrote', () {
    test('is moved to the one place, once, and only for the account the phone belongs to', () async {
      await addHome('The yellow house'); // under guardian-device
      await useConnectedChildScope(guardianId: _a, childId: _herId);
      expect(await homes(), <String>['The yellow house']);
      expect(await phone.area('family', ownerId: kOldGuardianDeviceScope).list(), isEmpty);
      reopen();
      await addHome('Left behind');
      await useConnectedChildScope(guardianId: _b, childId: kLiveChildId);
      expect(await homes(), isEmpty);
      expect(await phone.area('family', ownerId: kOldGuardianDeviceScope).list(), isNotEmpty);
    });

    test('is never overwritten and never thrown away when both places hold it', () async {
      await phone.area('coordination', ownerId: kOldGuardianDeviceScope).put('doc', 'from the home');
      await phone.area('coordination', ownerId: kLiveChildId).put('doc', 'from More');
      await useOfflineChildScope();
      expect(await LocalServices.current.area('coordination').get('doc'), 'from More');
      expect(await phone.area('coordination', ownerId: kOldGuardianDeviceScope).get('doc'), 'from the home');
    });

    test('the answers of a tablet being set up stay where the set-up looks for them', () async {
      await phone.area('onboarding', ownerId: kPendingDeviceScope).put('draft', <String, Object?>{'x': 1});
      await phone.area('emergencycard', ownerId: kPendingDeviceScope).put('doc', <String, Object?>{'x': 1});
      await useOfflineChildScope();
      expect(await phone.area('onboarding', ownerId: kPendingDeviceScope).list(), <String>['draft']);
      expect(await LocalServices.current.area('emergencycard').list(), <String>['doc']);
    });
  });

  group('the offline shell', () {
    const LocalFamily family = LocalFamily(
        guardianName: 'Sam', guardianLabel: 'Mom', guardianKind: GrownupKind.mom, childName: 'Ivy', age: 8);

    testWidgets('the home and the More hub it opens use one child id', (WidgetTester t) async {
      await t.binding.setSurfaceSize(const Size(900, 3000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      LocalServices.install(phone.lookingAt('kid-7'));
      await t.pumpWidget(const MaterialApp(home: LocalGuardianHome(family: family, nowHhmm: '14:05')));
      await t.pumpAndSettle();
      expect(t.widget<GuardianHome>(find.byType(GuardianHome)).childId, 'kid-7');
      await t.tap(find.text('More'));
      await t.pumpAndSettle();
      expect(t.widget<GuardianMoreScreen>(find.byType(GuardianMoreScreen)).childId, 'kid-7');
    });

    testWidgets('the care hub opens the binder, hospital mode and appointments of the same child', (WidgetTester t) async {
      await t.binding.setSurfaceSize(const Size(900, 6000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final GuardianLocalController local =
          GuardianLocalController(GuardianLocalServices.memory(pinIterations: 500, family: family), family: family);
      await t.pumpWidget(MaterialApp(
          builder: (BuildContext _, Widget? child) => GuardianLocalScope(controller: local, child: child!),
          home: const GuardianMoreScreen(childName: 'Ivy', childAge: 8, childId: _herId)));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('moreCareHub')));
      await t.pumpAndSettle();
      final BuildContext c = t.element(find.byType(CareHubScreen));
      final CareHubLinks links = t.widget<CareHubScreen>(find.byType(CareHubScreen)).links;
      expect((links.binder!(c) as CareBinderScreen).stores, isNotNull);
      expect((links.hospital!(c) as HospitalModeScreen).stores, isNotNull);
      expect((links.appointments!(c) as AppointmentPrepScreen).stores, isNotNull);
    });

    testWidgets('Growing and Care keep their records under the child the hub is about', (WidgetTester t) async {
      await t.binding.setSurfaceSize(const Size(900, 6000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      for (final String row in <String>['growing', 'care']) {
        await t.pumpWidget(MaterialApp(
            key: ValueKey<String>(row), home: const GuardianMoreScreen(childName: 'Ivy', childAge: 8, childId: _herId)));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('moreSettings')));
        await t.pumpAndSettle();
        final List<SettingsGroup> groups = t.widget<GuardianSettingsHubScreen>(find.byType(GuardianSettingsHubScreen)).groups;
        <SettingsRow>[for (final SettingsGroup g in groups) ...g.rows].firstWhere((SettingsRow r) => r.id == row).onTap();
        await t.pumpAndSettle();
        final GrowingCareHubScreen hub = t.widget(find.byType(GrowingCareHubScreen));
        expect(hub.stores, isNotNull, reason: '$row would fall back to the phone\'s own child');
      }
    });
  });
}
