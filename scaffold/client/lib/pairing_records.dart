// OLIVE BRANCH — what each side keeps after an on-device pairing. UNVERIFIED on a device; headless in CI.
// Spec 2026-11-08-adult-gate-and-simple-pairing-design.md sections 3, 7.3, 8.
//
// CHILD device: the adult-signed certificate, the adult device's public key and names ('childpairing'), and
// the unlock verifier ('adultunlock', a salted slow hash of the adult's PIN, held in the same record shape and
// with the same 5-tries/15-minutes lockout as local_pin.dart). The child device never holds a PIN, never lets
// a child create or change one, and shows nothing of this to her.
//
// ADULT device: the list of child devices it certified ('pairedkids'), so "Forget this tablet" can revoke one.
import 'dart:typed_data';

import 'device_keys.dart';
import 'local_pin.dart';
import 'local_store.dart';
import 'pairing_protocol.dart';

abstract class ChildPairingRepository {
  Future<ChildPairing?> load();
  Future<void> save(ChildPairing pairing);
  Future<void> clear();
}

class MemoryChildPairingRepository implements ChildPairingRepository {
  ChildPairing? _p;
  @override
  Future<ChildPairing?> load() async => _p;
  @override
  Future<void> save(ChildPairing pairing) async => _p = pairing;
  @override
  Future<void> clear() async => _p = null;
}

class LocalStoreChildPairingRepository implements ChildPairingRepository {
  LocalStoreChildPairingRepository(this._ns, this._unlock, {DateTime Function()? now}) : _now = now ?? DateTime.now;
  final LocalNamespace _ns;
  final DateTime Function() _now;

  /// Where the unlock verifier (and its lockout counters) live.
  final LocalPinRepository _unlock;
  static const String _key = 'pairing';

  @override
  Future<ChildPairing?> load() async {
    final Object? raw = await _ns.get(_key);
    if (raw is! Map) return null;
    final PairingCert? cert = PairingCert.fromJson(raw['cert']);
    final Object? apk = raw['apk'], an = raw['an'], cn = raw['cn'];
    final bool phoneOnly = raw['po'] == true;
    // Phone-only wins over a verifier a check still in flight may have written back.
    final LocalPinRecord? v = phoneOnly ? null : await _unlock.load();
    if (cert == null || apk is! String || an is! String || cn is! String || (v == null && !phoneOnly)) return null;
    try {
      final Uint8List key = unb64(apk);
      // Fail closed: a certificate that does not verify under the stored adult key is "not paired".
      if (!await cert.verifiedBy(key)) return null;
      final Object? fk = raw['fk'];
      Uint8List? familyKey;
      if (fk is String) {
        final Uint8List f = unb64(fk);
        if (f.length == 16) familyKey = f;
      }
      // MIGRATION of a pairing made before certificates expired: it has no signed end date, so the first time this
      // build looks at it the tablet is given a fixed grace (kLegacyCertGrace) to meet the grown-up's phone once,
      // which renews it. The grace is remembered, so it cannot be extended by restarting the app.
      int? grace = raw['lg'] is int ? raw['lg'] as int : null;
      if (cert.expiresAtMs == null && grace == null) {
        grace = _now().add(kLegacyCertGrace).millisecondsSinceEpoch;
        try {
          await _ns.put(_key, <String, Object?>{...raw.cast<String, Object?>(), 'lg': grace});
        } catch (_) {
          // Held for this run only; the next run starts the grace again (a failed write must not strand the tablet).
        }
      }
      final Object? ca = raw['ca'];
      final int? childAge = (ca is int && ca >= 3 && ca <= 17) ? ca : null;
      return ChildPairing(
          cert: cert, adultKey: key, adultName: an, childName: cn, unlockVerifier: v, familyKey: familyKey, graceUntilMs: grace, childAge: childAge);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> save(ChildPairing p) async {
    if (p.unlockVerifier != null) {
      await _unlock.save(p.unlockVerifier!);
    } else {
      await _unlock.clear();
    }
    await _ns.put(_key, <String, Object?>{
      'cert': p.cert.toJson(), 'apk': b64(p.adultKey), 'an': p.adultName, 'cn': p.childName,
      if (p.childAge != null) 'ca': p.childAge,
      if (p.unlockVerifier == null) 'po': true,
      if (p.familyKey != null) 'fk': b64(p.familyKey!),
      if (p.graceUntilMs != null && p.cert.expiresAtMs == null) 'lg': p.graceUntilMs,
    });
  }

  /// A verified renewal: keep the pairing, swap in the certificate the grown-up's phone re-signed. The caller has
  /// already checked it verifies under the pinned adult key. The legacy grace ends, because the certificate now has
  /// a signed end date of its own.
  Future<void> replaceCert(PairingCert renewed) async {
    final Object? raw = await _ns.get(_key);
    if (raw is! Map) return;
    final Map<String, Object?> next = <String, Object?>{...raw.cast<String, Object?>(), 'cert': renewed.toJson()}..remove('lg');
    await _ns.put(_key, next);
  }

  /// A verified phone-only grant: keep the pairing, delete the PIN verifier. A typed code can never work again.
  Future<void> makePhoneOnly() async {
    final Object? raw = await _ns.get(_key);
    if (raw is! Map) return;
    await _unlock.clear();
    await _ns.put(_key, <String, Object?>{...raw.cast<String, Object?>(), 'po': true});
  }

  @override
  Future<void> clear() async {
    await _ns.delete(_key);
    await _unlock.clear();
  }
}

/// How a paired tablet's gate stands RIGHT NOW: a meeting with the grown-up's phone can turn it phone-only, or renew its
/// certificate, while the app runs. The gate and the PIN check read this at each use, so neither waits for a restart.
class PairedGate {
  PairedGate({required this.pairing, required this._repo, required this._pin, DateTime Function()? now})
      : _phoneOnly = pairing.phoneOnly,
        _now = now ?? DateTime.now;

  ChildPairing pairing;
  final LocalStoreChildPairingRepository _repo;
  final LocalPinService _pin;
  final DateTime Function() _now;
  bool _phoneOnly;

  bool get lapsed => pairing.isLapsed(_now().millisecondsSinceEpoch);

  /// No keypad: the grown-up made it phone-only, or the pairing is past its end date until a meeting renews it.
  bool get phoneOnly => _phoneOnly || lapsed;

  Future<bool> verifyPin(String pin) async {
    if (phoneOnly) return false;
    final bool ok = await _pin.verifyBool(pin);
    return ok && !phoneOnly;
  }

  /// A verified phone-only grant. The typed code stops working at once, even if the store cannot be written.
  Future<void> makePhoneOnly() async {
    _phoneOnly = true;
    await _repo.makePhoneOnly();
    await _pin.clear();
  }

  Future<void> renewed(PairingCert cert) async {
    await _repo.replaceCert(cert);
    pairing = pairing.withCert(cert);
  }
}

abstract class PairedKidsRepository {
  Future<List<PairedKid>> load();
  Future<void> add(PairedKid kid);
  Future<void> forget(String certId);
  Future<void> setPhoneOnly(String certId, bool value);
}

class MemoryPairedKidsRepository implements PairedKidsRepository {
  final List<PairedKid> _l = <PairedKid>[];
  @override
  Future<List<PairedKid>> load() async => List<PairedKid>.of(_l);
  @override
  Future<void> add(PairedKid kid) async => _l.add(kid);
  @override
  Future<void> forget(String certId) async => _l.removeWhere((PairedKid k) => k.certId == certId);
  @override
  Future<void> setPhoneOnly(String certId, bool value) async {
    for (int i = 0; i < _l.length; i++) {
      if (_l[i].certId == certId) _l[i] = _withPhoneOnly(_l[i], value);
    }
  }
}

PairedKid _withPhoneOnly(PairedKid k, bool v) => PairedKid(
    certId: k.certId, childDeviceKey: k.childDeviceKey, childId: k.childId, deviceName: k.deviceName,
    issuedAtMs: k.issuedAtMs, phoneOnly: v);

class LocalStorePairedKidsRepository implements PairedKidsRepository {
  LocalStorePairedKidsRepository(this._ns);
  final LocalNamespace _ns;
  static const String _key = 'kids';

  @override
  Future<List<PairedKid>> load() async {
    final Object? raw = await _ns.get(_key);
    if (raw is! List) return <PairedKid>[];
    final List<PairedKid> out = <PairedKid>[];
    for (final Object? e in raw) {
      if (e is! Map) continue;
      try {
        out.add(PairedKid(
            certId: e['certId'] as String, childDeviceKey: unb64(e['cpk'] as String), childId: e['cid'] as String,
            deviceName: e['dn'] as String, issuedAtMs: e['iat'] as int, phoneOnly: e['po'] == true));
      } catch (_) {}
    }
    return out;
  }

  Future<void> _write(List<PairedKid> l) => _ns.put(_key, <Object?>[
        for (final PairedKid k in l)
          <String, Object?>{'certId': k.certId, 'cpk': b64(k.childDeviceKey), 'cid': k.childId, 'dn': k.deviceName, 'iat': k.issuedAtMs, if (k.phoneOnly) 'po': true},
      ]);

  @override
  Future<void> add(PairedKid kid) async => _write(<PairedKid>[...await load(), kid]);

  @override
  Future<void> forget(String certId) async =>
      _write((await load()).where((PairedKid k) => k.certId != certId).toList());

  @override
  Future<void> setPhoneOnly(String certId, bool value) async => _write(<PairedKid>[
        for (final PairedKid k in await load()) k.certId == certId ? _withPhoneOnly(k, value) : k,
      ]);
}
