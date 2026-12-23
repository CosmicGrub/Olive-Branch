// OLIVE BRANCH — both screens of the on-device connect flow, wired together in-process (no sockets, no mDNS).
// Verified by CI, headless. The crypto is real; time is real (tester.runAsync) because the key exchange awaits.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:olive_client/child_connect_screen.dart';
import 'package:olive_client/connect_child_screen.dart';
import 'package:olive_client/device_keys.dart';
import 'package:olive_client/lan_pairing_transport.dart';
import 'package:olive_client/local_pin.dart';
import 'package:olive_client/pairing_protocol.dart';
import 'package:olive_client/pairing_records.dart';

Future<LocalPinRecord> _cheap(String pin) async => LocalPinRecord(iterations: 1, salt: Uint8List(16), hash: Uint8List(32));

class _FakeHost implements WindowHost {
  @override
  int? get port => 4242;
  @override
  Future<void> stop() async {}
  @override
  Future<void> readvertise() async {}
}

/// A PIN check that answers only when the test lets it.
class _SlowPin extends LocalPinService {
  _SlowPin(super.repo) : super(iterations: 1);
  final Completer<void> gate = Completer<void>();
  @override
  Future<PinCheck> verify(String pin) async {
    await gate.future;
    return super.verify(pin);
  }
}

class _FakeFinder implements NearbyFinder {
  final StreamController<NearbyWindow> _f = StreamController<NearbyWindow>.broadcast();
  final StreamController<String> _g = StreamController<String>.broadcast();
  @override
  Stream<NearbyWindow> get found => _f.stream;
  @override
  Stream<String> get gone => _g.stream;
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {}
  void emit(NearbyWindow w) => _f.add(w);
}

/// Runs a gesture inside runAsync (so the futures it starts live in the real zone, as local_pin_screens_test
/// does), waits for the async crypto, then pumps.
Future<void> _act(WidgetTester t, Future<void> Function() gesture) async {
  await t.runAsync(() async {
    await gesture();
    await Future<void>.delayed(const Duration(milliseconds: 400));
  });
  await t.pump();
}



Future<void> _settle(WidgetTester t) async {
  for (int i = 0; i < 40; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    // Advances the fake clock too: the client's poll delay is a fake-zone timer.
    await t.pump(const Duration(milliseconds: 60));
  }
}

void main() {
  testWidgets('adult screen: wrong PIN is refused; right PIN opens a window; approval names the device; done only after delivery', (t) async {
    final LocalPinService pin = LocalPinService(MemoryLocalPinRepository(), iterations: 1);
    await t.runAsync(() => pin.setPin('4829'));
    AdultWindow? opened;
    final MemoryPairedKidsRepository kids = MemoryPairedKidsRepository();
    await t.pumpWidget(MaterialApp(
        home: ConnectChildScreen(
      pin: pin,
      deviceKeys: MemoryDeviceKeyRepository(),
      kids: kids,
      adultName: 'Mom',
      childName: 'Ivy',
      makeUnlockVerifier: _cheap,
      localAddress: () async => '192.168.1.5',
      startHost: (AdultWindow w) async {
        opened = w;
        return _FakeHost();
      },
    )));

    // The instructions describe what actually happens: a nameless picture to tap, not letters to read out.
    expect(find.textContaining('This phone will then show a picture'), findsOneWidget);
    expect(find.textContaining('tap the same picture'), findsOneWidget);
    expect(find.textContaining('letters'), findsNothing);
    await t.enterText(find.byKey(const Key('connectPinField')), '1111');
    await _act(t, () => t.tap(find.byKey(const Key('connectOpen'))));
    expect(find.byKey(const Key('connectMessage')), findsOneWidget);
    expect(opened, isNull, reason: 'a wrong PIN opens nothing');

    await t.enterText(find.byKey(const Key('connectPinField')), '4829');
    await t.tap(find.byKey(const Key('connectOfferQr')));
    await _act(t, () => t.tap(find.byKey(const Key('connectOpen'))));
    expect(find.byKey(const Key('connectWaiting')), findsOneWidget);
    expect(find.byKey(const Key('connectQr')), findsOneWidget, reason: 'the optional picture is offered');
    expect(find.byKey(const Key('connectLabel')), findsNothing, reason: 'no letters to read out: the child picks a picture');
    expect(find.textContaining('tap the picture shown here'), findsOneWidget);
    expect(find.textContaining('letters'), findsNothing);
    expect(opened!.label, isIn(<String>['Player one', 'Player two']));
    expect(opened!.qrPayload(), isNotNull);

    final DeviceKey ck = await t.runAsync(() => DeviceKey.loadOrCreate(MemoryDeviceKeyRepository())) as DeviceKey;
    final Future<PairingResult> childRun = ChildPairingClient(
            childKey: ck, transport: LoopbackPairingTransport(opened!), deviceName: 'Tablet', pollEvery: const Duration(milliseconds: 20))
        .pair(sid: opened!.sid, password: '4829');
    await _settle(t);
    // Match first: four sets, the grown-up picks the one on the child's device. Approve is not even offered yet.
    expect(find.byKey(const Key('connectMatchStep')), findsOneWidget);
    expect(find.textContaining('three pictures and a colour'), findsOneWidget);
    expect(find.byKey(const Key('connectApprove')), findsNothing);
    await t.tap(find.byKey(Key('connectMatch_${opened!.matchChoices!.correct}')));
    await t.pump();
    expect(find.byKey(const Key('connectApproveTitle')), findsOneWidget);
    expect(find.textContaining("Is this Ivy's Tablet?"), findsOneWidget);
    expect(find.byKey(const Key('connectRoleChild')), findsOneWidget);

    await _act(t, () => t.tap(find.byKey(const Key('connectApprove'))));
    await _settle(t);
    final PairingResult r = await childRun;
    await _settle(t);
    expect(r.ok, isTrue);
    expect(find.byKey(const Key('connectDone')), findsOneWidget);
    expect((await kids.load()).single.deviceName, 'Tablet');
  });

  testWidgets('adult screen: the PIN that was checked is the one the window uses, though the box was cleared meanwhile', (t) async {
    final _SlowPin pin = _SlowPin(MemoryLocalPinRepository());
    await t.runAsync(() => pin.setPin('4829'));
    AdultWindow? opened;
    await t.pumpWidget(MaterialApp(
        home: ConnectChildScreen(
      pin: pin, deviceKeys: MemoryDeviceKeyRepository(), kids: MemoryPairedKidsRepository(), adultName: 'Mom', childName: 'Ivy',
      makeUnlockVerifier: _cheap, localAddress: () async => '192.168.1.5', // privacy-gate: allow ip
      startHost: (AdultWindow w) async {
        opened = w;
        return _FakeHost();
      },
    )));
    await t.enterText(find.byKey(const Key('connectPinField')), '4829');
    await t.tap(find.byKey(const Key('connectOpen')));
    await t.enterText(find.byKey(const Key('connectPinField')), '');
    await _act(t, () async => pin.gate.complete());
    expect(opened, isNotNull);
    final DeviceKey ck = await t.runAsync(() => DeviceKey.loadOrCreate(MemoryDeviceKeyRepository())) as DeviceKey;
    unawaited(ChildPairingClient(
            childKey: ck, transport: LoopbackPairingTransport(opened!), deviceName: 'Tablet', pollEvery: const Duration(milliseconds: 20))
        .pair(sid: opened!.sid, password: '4829'));
    await _settle(t);
    expect(find.byKey(const Key('connectMatchStep')), findsOneWidget, reason: 'the right PIN on the tablet gets through');
    opened!.close();
    await _settle(t);
  });

  testWidgets('adult screen: a window that runs out before the device collected its credential is not called connected', (t) async {
    final LocalPinService pin = LocalPinService(MemoryLocalPinRepository(), iterations: 1);
    await t.runAsync(() => pin.setPin('4829'));
    late AdultWindow opened;
    await t.pumpWidget(MaterialApp(
        home: ConnectChildScreen(
      pin: pin, deviceKeys: MemoryDeviceKeyRepository(), kids: MemoryPairedKidsRepository(), adultName: 'Mom', childName: 'Ivy',
      makeUnlockVerifier: _cheap, localAddress: () async => null,
      startHost: (AdultWindow w) async {
        opened = w;
        return _FakeHost();
      },
    )));
    await t.enterText(find.byKey(const Key('connectPinField')), '4829');
    await _act(t, () => t.tap(find.byKey(const Key('connectOpen'))));
    final DeviceKey ck = await t.runAsync(() => DeviceKey.loadOrCreate(MemoryDeviceKeyRepository())) as DeviceKey;
    unawaited(ChildPairingClient(
            childKey: ck, transport: LoopbackPairingTransport(opened), deviceName: 'Tablet', pollEvery: const Duration(milliseconds: 20))
        .pair(sid: opened.sid, password: '4829'));
    await _settle(t);
    await t.tap(find.byKey(Key('connectMatch_${opened.matchChoices!.correct}')));
    await t.pump();
    await t.runAsync(() async {
      await opened.approve();
      opened.close(); // its ten minutes ended before the tablet asked again
    });
    await t.pump();
    expect(find.byKey(const Key('connectDone')), findsNothing);
    expect(find.textContaining('It is not connected'), findsOneWidget);
    await _settle(t); // the tablet's last ask finds the window gone
  });

  testWidgets('child screen: only a card until the grown-up taps; no keypad, digits or error words', (t) async {
    await t.pumpWidget(MaterialApp(
        home: ChildConnectScreen(deviceKeys: MemoryDeviceKeyRepository(), onPaired: (_) async {}, finderFactory: _FakeFinder.new)));
    expect(find.byKey(const Key('adultGateCard')), findsOneWidget);
    for (int d = 0; d <= 9; d++) {
      expect(find.text('$d'), findsNothing);
    }
    expect(find.byType(TextField), findsNothing);
    expect(find.textContaining('error'), findsNothing);
  });

  testWidgets('child screen: camera denied while scanning shows only the calm card, never raw error text', (t) async {
    await t.pumpWidget(MaterialApp(
        home: ChildConnectScreen(
            deviceKeys: MemoryDeviceKeyRepository(), onPaired: (_) async {}, finderFactory: _FakeFinder.new)));
    await t.tap(find.byKey(const Key('adultGateGrownUp')));
    await _settle(t);
    await t.tap(find.byKey(const Key('childConnectScan')));
    await t.pump();
    final MobileScanner scanner = t.widget<MobileScanner>(find.byKey(const Key('pictureScanner')));
    expect(scanner.errorBuilder, isNotNull, reason: 'without one the plugin shows raw English error text');
    await t.pumpWidget(MaterialApp(
        home: Builder(builder: (BuildContext c) => scanner.errorBuilder!(
            c, const MobileScannerException(errorCode: MobileScannerErrorCode.permissionDenied, errorDetails: MobileScannerErrorDetails(message: 'CAMERA_PERMISSION_DENIED raw text'))))));
    expect(find.byKey(const Key('childConnectTryAgain')), findsOneWidget);
    expect(find.textContaining('PERMISSION'), findsNothing);
    expect(find.textContaining('denied'), findsNothing);
    expect(find.textContaining('rror'), findsNothing);
  });

  testWidgets('child screen end to end: pick the nameless window, type the PIN, match shown, paired', (t) async {
    final DeviceKey ak = await t.runAsync(() => DeviceKey.loadOrCreate(MemoryDeviceKeyRepository())) as DeviceKey;
    final AdultWindow w = await t.runAsync(() => AdultWindow.open(requireMatch: false,
        adultKey: ak, adultName: 'Mom', familyId: 'fam', childId: 'kid', childName: 'Ivy', pin: '4829', makeUnlockVerifier: _cheap)) as AdultWindow;
    w.addListener(() async {
      if (w.state == WindowState.awaitingApproval) await w.approve();
    });
    final _FakeFinder finder = _FakeFinder();
    ChildPairing? got;
    await t.pumpWidget(MaterialApp(
        home: ChildConnectScreen(
      deviceKeys: MemoryDeviceKeyRepository(),
      finderFactory: () => finder,
      transportFor: (String h, int p) => LoopbackPairingTransport(w),
      pollEvery: const Duration(milliseconds: 20),
      onPaired: (ChildPairing p) async => got = p,
    )));
    await t.tap(find.byKey(const Key('adultGateGrownUp')));
    await _settle(t);
    expect(find.byKey(const Key('childConnectWhich')), findsOneWidget);
    expect(find.textContaining('then tap the same picture here'), findsOneWidget, reason: 'the first-run instruction matches the nameless picture tile');
    finder.emit(NearbyWindow(label: w.label, handle: w.discoveryHandle, host: 'x', port: 1));
    await _settle(t);
    // Nothing identifying is listed: a nameless picture tile, never a name, a label or a session id.
    expect(find.text('Mom'), findsNothing);
    expect(find.text(w.label), findsNothing);
    await t.tap(find.byKey(Key('childConnectPick_${b64(w.discoveryHandle)}')));
    await t.pumpAndSettle();
    for (final String d in <String>['4', '8', '2', '9']) {
      await t.tap(find.text(d));
      await t.pump();
    }
    await _act(t, () => t.tap(find.byKey(const Key('pinGateConfirm'))));
    expect(got, isNotNull);
    expect(got!.adultName, 'Mom');
    expect(got!.cert.familyId, 'fam');
  });

  testWidgets('child screen: a wrong PIN ends on a calm try-again, with no error words and no counts', (t) async {
    final DeviceKey ak = await t.runAsync(() => DeviceKey.loadOrCreate(MemoryDeviceKeyRepository())) as DeviceKey;
    final AdultWindow w = await t.runAsync(() => AdultWindow.open(requireMatch: false,
        adultKey: ak, adultName: 'Mom', familyId: 'fam', childId: 'kid', childName: 'Ivy', pin: '4829', makeUnlockVerifier: _cheap)) as AdultWindow;
    final _FakeFinder finder = _FakeFinder();
    bool paired = false;
    await t.pumpWidget(MaterialApp(
        home: ChildConnectScreen(
      deviceKeys: MemoryDeviceKeyRepository(),
      finderFactory: () => finder,
      transportFor: (String h, int p) => LoopbackPairingTransport(w),
      onPaired: (_) async => paired = true,
    )));
    await t.tap(find.byKey(const Key('adultGateGrownUp')));
    await _settle(t);
    finder.emit(NearbyWindow(label: w.label, handle: w.discoveryHandle, host: 'x', port: 1));
    await _settle(t);
    expect(find.text('Mom'), findsNothing);
    expect(find.text(w.label), findsNothing);
    await t.tap(find.byKey(Key('childConnectPick_${b64(w.discoveryHandle)}')));
    await t.pumpAndSettle();
    for (final String d in <String>['1', '1', '1', '1']) {
      await t.tap(find.text(d));
      await t.pump();
    }
    await _act(t, () => t.tap(find.byKey(const Key('pinGateConfirm'))));
    expect(paired, isFalse);
    expect(find.byKey(const Key('childConnectTryAgain')), findsOneWidget);
    for (final String bad in <String>['wrong', 'Incorrect', 'error', 'failed', 'left', 'attempt']) {
      expect(find.textContaining(bad), findsNothing, reason: bad);
    }
    expect(w.attemptsLeft, 4, reason: 'the count lives on the adult device');
  });
}
