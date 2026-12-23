// OLIVE BRANCH — who may unlock a tablet that a grown-up paired on the same network, as it stands RIGHT NOW.
// UNVERIFIED until CI runs it (client/test/).
//
// Two things change while the gate is already on the screen, and both have to count at once, not after a restart:
//  * the grown-up's phone says "only my phone unlocks this" ([makePhoneOnly]): the old code stops working that moment,
//    and the copy of its verifier held in memory goes with the one on disk, so nothing can write it back;
//  * the pairing passes its signed end date ("lapsed"): no typed code until the phone renews it ([renew]).
library;

import 'device_keys.dart' show PairingCert;
import 'local_pin.dart';
import 'pairing_protocol.dart';
import 'pairing_records.dart';

class PairedTabletGate {
  PairedTabletGate({required ChildPairing pairing, required this._pin, required this._records, DateTime Function()? now})
      : _live = pairing,
        _phoneOnly = pairing.phoneOnly,
        _now = now ?? DateTime.now;

  final LocalPinService _pin;
  final LocalStoreChildPairingRepository _records;
  final DateTime Function() _now;
  ChildPairing _live;
  bool _phoneOnly;

  bool get _lapsed => _live.isLapsed(_now().millisecondsSinceEpoch);

  /// Read each time the gate looks: true means there is no typed code, only the phone.
  bool get phoneOnly => _phoneOnly || _lapsed;

  Future<bool> verifyPin(String pin) async {
    if (phoneOnly) return false;
    final bool ok = await _pin.verifyBool(pin);
    return ok && !phoneOnly; // the phone may have said so while the code was being checked
  }

  /// A verified phone-only grant.
  Future<void> makePhoneOnly() async {
    _phoneOnly = true;
    await _records.makePhoneOnly();
    await _pin.clear();
  }

  /// A verified renewal: the keypad choice comes back at once, unless this tablet is phone-only.
  Future<void> renew(PairingCert renewed) async {
    await _records.replaceCert(renewed);
    _live = _live.withCert(renewed);
  }
}
