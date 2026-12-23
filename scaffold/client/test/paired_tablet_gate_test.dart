// OLIVE BRANCH — paired_tablet_gate.dart: what may unlock a paired tablet, as it changes while the gate is on screen.
import 'package:flutter_test/flutter_test.dart';
import 'package:olive_client/device_keys.dart';
import 'package:olive_client/local_pin.dart';
import 'package:olive_client/local_services.dart';
import 'package:olive_client/paired_tablet_gate.dart';
import 'package:olive_client/pairing_protocol.dart';
import 'package:olive_client/pairing_records.dart';

void main() {
  late LocalServices s;
  late LocalStoreChildPairingRepository records;
  late LocalPinService pin;
  late DeviceKey ak, ck;
  DateTime now = DateTime(2026, 12, 1);

  Future<PairingCert> cert({int? expiresAtMs}) => PairingCert.issue(ak,
      childDeviceKey: ck.publicKey, familyId: 'fam', childId: 'kid', certId: 'x', issuedAtMs: 1, expiresAtMs: expiresAtMs);

  Future<PairedTabletGate> gate({int? expiresAtMs}) async {
    final MemoryLocalPinRepository made = MemoryLocalPinRepository();
    await LocalPinService(made, iterations: 5).setPin('4829');
    await records.save(ChildPairing(
        cert: await cert(expiresAtMs: expiresAtMs), adultKey: ak.publicKey, adultName: 'Mom', childName: 'Ivy',
        unlockVerifier: await made.load()));
    return PairedTabletGate(pairing: (await records.load())!, pin: pin, records: records, now: () => now);
  }

  setUp(() async {
    now = DateTime(2026, 12, 1);
    s = LocalServices.memory(isLive: true, demoSeeds: false, childId: 'c1');
    records = LocalStoreChildPairingRepository(s.area('childpairing'), LocalStoreLocalPinRepository(s.area('adultunlock')));
    pin = LocalPinService(LocalStoreLocalPinRepository(s.area('adultunlock')));
    ak = await DeviceKey.loadOrCreate(MemoryDeviceKeyRepository());
    ck = await DeviceKey.loadOrCreate(MemoryDeviceKeyRepository());
  });

  test('phone-only counts at once: the code that worked a moment ago is refused, and nothing writes it back', () async {
    final PairedTabletGate g = await gate();
    expect(await g.verifyPin('4829'), isTrue);
    expect(g.phoneOnly, isFalse);
    await g.makePhoneOnly();
    expect(g.phoneOnly, isTrue);
    expect(await g.verifyPin('4829'), isFalse);
    expect(await g.verifyPin('0000'), isFalse);
    expect(await pin.verifyBool('4829'), isFalse, reason: 'the verifier in memory is gone too');
    expect(await s.area('adultunlock').get('pin'), isNull);
    expect((await records.load())!.phoneOnly, isTrue, reason: 'and it is still phone-only after a restart');
  });

  test('a wrong code still being checked when the phone says so cannot put the verifier back', () async {
    final PairedTabletGate g = await gate();
    final Future<bool> wrong = g.verifyPin('1111');
    await g.makePhoneOnly();
    expect(await wrong, isFalse);
    expect(await s.area('adultunlock').get('pin'), isNull);
  });

  test('a lapsed pairing takes no code until the phone renews it', () async {
    final PairedTabletGate g = await gate(expiresAtMs: now.add(const Duration(days: 1)).millisecondsSinceEpoch);
    expect(await g.verifyPin('4829'), isTrue);
    now = now.add(const Duration(days: 2));
    expect(g.phoneOnly, isTrue);
    expect(await g.verifyPin('4829'), isFalse);
    await g.renew(await cert(expiresAtMs: now.add(const Duration(days: 90)).millisecondsSinceEpoch));
    expect(g.phoneOnly, isFalse);
    expect(await g.verifyPin('4829'), isTrue);
  });
}
