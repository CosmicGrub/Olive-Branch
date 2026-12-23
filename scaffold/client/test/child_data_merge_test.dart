// OLIVE BRANCH — two halves of one child's data put back together (lib/child_data_merge.dart), and the child a
// grown-up's phone shows before, during and after a connection (lib/guardian_boot.dart).
import 'package:flutter_test/flutter_test.dart';
import 'package:olive_client/care_local.dart';
import 'package:olive_client/child_data_merge.dart';
import 'package:olive_client/contact_labels.dart' show GrownupKind;
import 'package:olive_client/emergency_card_local.dart';
import 'package:olive_client/guardian_boot.dart';
import 'package:olive_client/guardian_local_scope.dart';
import 'package:olive_client/local_family.dart';
import 'package:olive_client/local_pin.dart' show kLocalGuardianScope;
import 'package:olive_client/local_services.dart';

final DateTime _now = DateTime.utc(2026, 12, 23);

Map<String, Object?> _med(String id, String name) => <String, Object?>{'id': id, 'name': name};
Map<String, Object?> _note(int seq) => <String, Object?>{
      'seq': seq, 'childId': 'c', 'authorId': 'g', 'at': '2026-12-0${seq + 1}T00:00:00.000Z', 'body': 'note $seq', 'prev': 'p$seq', 'hash': 'h$seq', 'by': 'Dad'};
Map<String, Object?> _care({List<Object?> meds = const <Object?>[], List<Object?> notes = const <Object?>[], int seq = 0}) =>
    <String, Object?>{'doc': <String, Object?>{'meds': meds, 'notes': notes, 'seq': seq}};
Map<String, Object?> _card(String like, String at) => <String, Object?>{
      'doc': EmergencyCardDoc(
              version: 1, card: LocalEmergencyCard.fromJson(<String, Object?>{'allergies': <String>[like]}),
              history: <EcChange>[EcChange(version: 1, at: at, byId: 'g', byName: 'Dad')])
          .toJson()};

void main() {
  group('the care records', () {
    CareDoc doc(ChildDataMerge m) => CareDoc.fromJson(m.doc['doc']);

    test('medicines from both sides are kept, renumbered where both used the same number', () {
      final ChildDataMerge m = mergeChildData('coordination', _care(meds: <Object?>[_med('m1', 'Inhaler')], seq: 1),
          _care(meds: <Object?>[_med('m1', 'Antihistamine'), _med('m2', 'Cream')], seq: 2), now: _now);
      expect(doc(m).meds.map((CareMedication x) => x.name), <String>['Inhaler', 'Antihistamine', 'Cream']);
      expect(doc(m).meds.map((CareMedication x) => x.id).toSet(), hasLength(3));
      expect(doc(m).seq, greaterThanOrEqualTo(3), reason: 'the next new one gets a number nobody has');
      expect(m.aside, isNull);
    });

    test('the same medicine on both sides is not doubled', () {
      final Map<String, Object?> one = _care(meds: <Object?>[_med('m1', 'Inhaler')], seq: 1);
      expect(doc(mergeChildData('coordination', one, _care(meds: <Object?>[_med('m1', 'Inhaler')], seq: 4), now: _now)).meds, hasLength(1));
    });

    test('one handover log comes along; two are never spliced, the shorter is set aside whole', () {
      final Map<String, Object?> two = _care(notes: <Object?>[_note(0), _note(1)]);
      expect(doc(mergeChildData('coordination', _care(), two, now: _now)).notes, hasLength(2));
      final Map<String, Object?> one = _care(notes: <Object?>[<String, Object?>{..._note(0), 'body': 'another'}]);
      final ChildDataMerge m = mergeChildData('coordination', one, two, now: _now);
      expect(doc(m).notes.map((n) => n.body), <String>['note 0', 'note 1']);
      expect(m.aside, one);
    });
  });

  test('of two emergency cards the later one is the card, and the other can be read in its history', () {
    final Map<String, Object?> older = _card('older', '2026-01-01T00:00:00.000Z'), newer = _card('newer', '2026-06-01T00:00:00.000Z');
    for (final (Map<String, Object?> a, Map<String, Object?> b) in <(Map<String, Object?>, Map<String, Object?>)>[(older, newer), (newer, older)]) {
      final ChildDataMerge m = mergeChildData('emergencycard', a, b, now: _now);
      final EmergencyCardDoc d = EmergencyCardDoc.fromJson(m.doc['doc']);
      expect(d.card!.toJson(), EmergencyCardDoc.fromJson(newer['doc']).card!.toJson());
      expect(d.history.last.previous!.toJson(), EmergencyCardDoc.fromJson(older['doc']).card!.toJson());
      expect(d.version, 2);
      expect(m.aside, older);
    }
  });

  test('separate items join; the same item changed twice keeps hers and sets the other aside; anything else is not guessed at', () {
    final ChildDataMerge a = mergeChildData('care', <String, Object?>{'c.1': 1}, <String, Object?>{'c.2': 2}, now: _now);
    expect(a.doc, <String, Object?>{'c.1': 1, 'c.2': 2});
    expect(a.aside, isNull);
    final ChildDataMerge b = mergeChildData('care', <String, Object?>{'c.1': 1}, <String, Object?>{'c.1': 9, 'c.2': 2}, now: _now);
    expect(b.doc, <String, Object?>{'c.1': 1, 'c.2': 2});
    expect(b.aside, <String, Object?>{'c.1': 9, 'c.2': 2});
    final ChildDataMerge c = mergeChildData('family', <String, Object?>{'x': 1}, <String, Object?>{'y': 2}, now: _now);
    expect(c.doc, <String, Object?>{'x': 1});
    expect(c.aside, <String, Object?>{'y': 2});
  });

  group('which child a grown-up\'s phone shows', () {
    const String a = '11111111-0000-4000-8000-000000000001', b = '22222222-0000-4000-8000-000000000002';
    setUp(() => LocalServices.install(LocalServices.memory(childId: kUnknownChildScope, isLive: true, demoSeeds: false)));
    tearDown(LocalServices.resetForTest);
    Future<void> family() => LocalStoreLocalFamilyRepository(
            LocalServices.current.area('localfamily', ownerId: kLocalGuardianScope))
        .save(LocalFamily.fromAnswers(
            guardianName: 'Sam', guardianLabel: 'Dad', guardianKind: GrownupKind.dad, childName: 'Ivy', age: 7));
    Future<Object?> read() => LocalServices.current.area('emergencycard').get('k');
    Future<void> write(Object v) => LocalServices.current.area('emergencycard').put('k', v);

    test('what a family wrote before connecting is there after, and still there when the connection ends', () async {
      await family();
      await showLocalChild();
      expect(LocalServices.current.childId, kLocalChildScope);
      await write('peanuts');
      await showConnectedChild(a);
      expect(LocalServices.current.childId, a);
      expect(await read(), 'peanuts');
      await write('peanuts and wasps');
      await showLocalChild();
      expect(await read(), 'peanuts and wasps');
    });

    test('another account connecting next sees none of it', () async {
      await family();
      await showLocalChild();
      await write('peanuts');
      await showConnectedChild(a);
      await showConnectedChild(b);
      expect(await read(), isNull);
    });

    test('while she cannot be named, earlier data is shown where it is and moved only once she is known', () async {
      await write('peanuts');
      await showLocalChild(adopt: false);
      expect(await read(), 'peanuts');
      await showConnectedChild(a);
      expect(await read(), 'peanuts');
      expect((await LocalServices.current.store.namespaces()).where((String n) => n.contains('guardian-device')), isEmpty);
    });
  });
}
