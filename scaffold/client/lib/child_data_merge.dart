// OLIVE BRANCH — putting two halves of one child's data back together.
// UNVERIFIED until CI runs it (client/test/).
//
// Earlier builds kept some of a grown-up's records about the child under two different names on the same phone: the
// home screen wrote to one and More to the other. LocalServices.adoptChildData gives both to the child; where both
// hold something, this file says how they become one. Pure: maps in, maps out.
//
// Rules: nothing is dropped. What can be joined without guessing is joined. What cannot be ([ChildDataMerge.aside]) is
// kept whole, sealed on the device under its own name.
import 'dart:convert';

import 'care_local.dart';
import 'emergency_card_local.dart';

typedef Doc = Map<String, Object?>;

class ChildDataMerge {
  const ChildDataMerge(this.doc, {this.aside});

  /// What the child's area holds from now on.
  final Doc doc;

  /// A whole document that is not (entirely) in [doc], or null when everything is.
  final Doc? aside;
}

/// [there] is what the child already has in [area]; [found] is what an earlier build kept elsewhere.
ChildDataMerge mergeChildData(String area, Doc there, Doc found, {required DateTime now}) => switch (area) {
      'coordination' => _care(there, found),
      'emergencycard' => _emergency(there, found, now),
      // One key per item, each item standing on its own.
      'growing' || 'memorybox' || 'care' || 'explainers' => _byItem(there, found),
      _ => ChildDataMerge(there, aside: found),
    };

bool _same(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);

ChildDataMerge _byItem(Doc there, Doc found) => ChildDataMerge(
      <String, Object?>{...found, ...there},
      aside: found.keys.any((String k) => there.containsKey(k) && !_same(there[k], found[k])) ? found : null,
    );

/// Medicines and expenses join, renumbered where both sides had used the same number. The handover log is a chain in
/// which each note carries the one before it, so two of them can never be joined: the longer one stays.
ChildDataMerge _care(Doc there, Doc found) {
  if (there.length != 1 || found.length != 1 || there.keys.single != found.keys.single) {
    return ChildDataMerge(there, aside: found);
  }
  final CareDoc a = CareDoc.fromJson(there.values.single), b = CareDoc.fromJson(found.values.single);
  int seq = a.seq > b.seq ? a.seq : b.seq;
  final List<Object?> meds = <Object?>[for (final CareMedication m in a.meds) m.toJson()];
  final List<Object?> expenses = <Object?>[for (final CareExpense e in a.expenses) e.toJson()];
  void join(List<Object?> into, Doc item) {
    if (into.any((Object? x) => _same(x, item))) return;
    final bool taken = into.any((Object? x) => (x! as Map<String, Object?>)['id'] == item['id']);
    into.add(taken
        ? <String, Object?>{...item, 'id': '${(item['id']! as String).replaceAll(RegExp(r'[0-9]+$'), '')}${++seq}'}
        : item);
  }

  for (final CareMedication m in b.meds) {
    join(meds, m.toJson());
  }
  for (final CareExpense e in b.expenses) {
    join(expenses, e.toJson());
  }
  final CareDoc notes = b.notes.length > a.notes.length ? b : a;
  final Object? noteJson = notes.toJson()['notes'];
  final CareDoc out = CareDoc.fromJson(<String, Object?>{
    'meds': meds, 'expenses': expenses, 'notes': noteJson,
    'names': <String, String>{...b.names, ...a.names}, 'seq': seq,
  });
  final CareDoc other = identical(notes, a) ? b : a;
  final bool allNotes = other.notes.isEmpty || _same(other.toJson()['notes'], noteJson);
  return ChildDataMerge(<String, Object?>{there.keys.single: out.toJson()},
      aside: allNotes ? null : (identical(other, b) ? found : there));
}

/// Two emergency cards: the one changed last is the card, and the other is the newest entry in its history, where a
/// grown-up can read it in full. Joining their lines would show helpers a card nobody wrote.
ChildDataMerge _emergency(Doc there, Doc found, DateTime now) {
  if (there.length != 1 || found.length != 1 || there.keys.single != found.keys.single) {
    return ChildDataMerge(there, aside: found);
  }
  final EmergencyCardDoc a = EmergencyCardDoc.fromJson(there.values.single), b = EmergencyCardDoc.fromJson(found.values.single);
  String last(EmergencyCardDoc d) => d.history.fold('', (String m, EcChange c) => c.at.compareTo(m) > 0 ? c.at : m);
  final bool bWins = a.card == null || (b.card != null && last(b).compareTo(last(a)) > 0);
  final EmergencyCardDoc keep = bWins ? b : a, other = bWins ? a : b;
  if (other.card == null || _same(other.card!.toJson(), keep.card?.toJson())) {
    return ChildDataMerge(<String, Object?>{there.keys.single: keep.toJson()});
  }
  final EmergencyCardDoc out = EmergencyCardDoc(
    version: keep.version + 1, card: keep.card, names: <String, String>{...other.names, ...keep.names},
    history: <EcChange>[...keep.history, EcChange(
        version: keep.version + 1, at: now.toUtc().toIso8601String(), byId: 'this-phone',
        byName: 'this phone, which held two cards', previous: other.card)],
  );
  return ChildDataMerge(<String, Object?>{there.keys.single: out.toJson()}, aside: bWins ? there : found);
}
