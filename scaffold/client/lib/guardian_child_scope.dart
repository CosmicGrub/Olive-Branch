// OLIVE BRANCH — whose folder a grown-up's phone keeps a child's on-device records in. MASTERFILE §8.16.
// UNVERIFIED on a device; pure Dart, runs headless in CI.
//
// Everything about a child on this phone (her family structure, medicines, emergency card, capsules) lives under one owner
// id in the on-device store. It used to be three: the home screen used whatever the store was opened with, the More hub
// used the id it was given, and every account that signed in on the phone shared the literal 'guardian-device'. So a
// medicine written from the home screen was missing under More, and a second grown-up signing in on the same phone could
// open the first one's records. This picks ONE owner id per child and account:
//
//   * no account on this phone, or the first account ever to connect here: the phone's own id ([kLiveChildId]), so what
//     was written before connecting is still there afterwards;
//   * a child the account named: her own id;
//   * another account later signing in on the same phone, whose child the build does not know: an id of its own.
//
// Records an earlier version left under the old ids are moved over once. Nothing is ever overwritten: where both places
// hold the same document, the old one stays where it is.
import 'package:flutter/foundation.dart' show debugPrint;

import 'live_common.dart' show kLiveChildId;
import 'local_services.dart';
import 'local_store.dart';
import 'onboarding_draft.dart' show kPendingDeviceScope;

/// Where versions before this one kept a child's records on a grown-up's phone.
const String kOldGuardianDeviceScope = 'guardian-device';

/// Areas under [kPendingDeviceScope] that belong to setting up a child's tablet, not to a grown-up's phone.
const Set<String> _setupAreas = <String>{'onboarding', 'nicknames', 'profile'};

const String _ownerKey = 'phoneOwner';

/// Installs the offline grown-up's view of the store that is already open. Never throws.
Future<void> useOfflineChildScope() async {
  final LocalServices s = LocalServices.current.lookingAt(kLiveChildId, standIn: kLiveChildId);
  LocalServices.install(s);
  await _moveHere(s, kOldGuardianDeviceScope);
  await _moveHere(s, kPendingDeviceScope, except: _setupAreas);
}

/// Installs the connected grown-up's view of the store that is already open. [childId] is the child the shell looks at;
/// [kLiveChildId] is the stand-in for one the phone was never told about. Never throws.
Future<void> useConnectedChildScope({required String guardianId, required String childId}) async {
  final LocalServices open = LocalServices.current;
  bool first = false; // unknown is "no": a stranger's records are never shown on a guess
  try {
    final LocalNamespace ns = open.area('account');
    final Object? owner = await ns.get(_ownerKey);
    if (owner == null) await ns.put(_ownerKey, guardianId);
    first = owner == null || owner == guardianId;
  } catch (e) {
    debugPrint('[olive.scope] could not read who this phone belongs to: ${e.runtimeType}');
  }
  final String scope = childId != kLiveChildId || first ? childId : 'account-$guardianId';
  final LocalServices s = open.lookingAt(scope, standIn: kLiveChildId);
  LocalServices.install(s);
  if (first) await _moveHere(s, kOldGuardianDeviceScope);
}

Future<void> _moveHere(LocalServices s, String from, {Set<String> except = const <String>{}}) async {
  for (final LocalDataEntry e in localDataCatalogue) {
    if (e.scope != LocalScope.child || except.contains(e.area)) continue;
    try {
      final LocalNamespace old = s.area(e.area, ownerId: from), here = s.area(e.area);
      final List<String> keys = await old.list();
      if (keys.isEmpty) continue;
      final Set<String> have = (await here.list()).toSet();
      for (final String k in keys) {
        if (have.contains(k)) continue; // both hold one: neither is thrown away
        await here.put(k, await old.get(k)); // throws unless it is really on disk
        await old.delete(k);
      }
    } catch (err) {
      debugPrint('[olive.scope] ${e.area} was left where it was: ${err.runtimeType}');
    }
  }
}
