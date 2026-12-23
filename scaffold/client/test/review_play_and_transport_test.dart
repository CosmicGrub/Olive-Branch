// OLIVE BRANCH — play, transport and updater cases found in review: a frame that is still being opened when its copy
// arrives, a goodbye that was lost, a line longer than the other device takes, a server that is only half open, a
// credential that would follow a redirect, and an update that belongs to a channel nobody chose any more.
// Verified by CI, headless (loopback sockets, no mDNS).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:olive_client/annotation_canvas.dart';
import 'package:olive_client/child_receive.dart';
import 'package:olive_client/connect4_play.dart';
import 'package:olive_client/device_keys.dart';
import 'package:olive_client/local_discovery.dart';
import 'package:olive_client/local_session.dart';
import 'package:olive_client/offline_outbox.dart';
import 'package:olive_client/pairing_protocol.dart' show PairedKid;
import 'package:olive_client/pictionary_play.dart';
import 'package:olive_client/play_admission.dart';
import 'package:olive_client/server_transport_policy.dart';
import 'package:olive_client/update_controller.dart';
import 'package:olive_client/update_platform.dart';

import 'play_harness.dart';
import 'update_support.dart';

Future<DeviceKey> _key() => DeviceKey.loadOrCreate(MemoryDeviceKeyRepository());

class _Broadcast implements BonsoirBroadcast {
  _Broadcast(this.gate);
  final Completer<void> gate;
  int starts = 0, stops = 0;
  @override
  Future<void> get ready => gate.future;
  @override
  Future<void> start() async => starts++;
  @override
  Future<void> stop() async => stops++;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Discovery extends LocalDiscovery {
  _Discovery(this.b) : super(role: 'ivy', displayName: 'x', servePort: 4242);
  final _Broadcast b;
  @override
  BonsoirBroadcast makeBroadcast(BonsoirService service) => b;
}

void main() {
  group('play', () {
    test('two copies of one frame that arrive together are one turn', () async {
      final DeviceKey adult = await _key(), child = await _key();
      final PlayAdmission adm = PlayAdmission(
          own: adult, peerKeys: PlayAdmission.forAdult(adult, <PairedKid>[
            PairedKid(certId: 'c', childDeviceKey: child.publicKey, childId: 'k', deviceName: 'Tablet', issuedAtMs: 1),
          ]).peerKeys, requireConfirm: false);
      await adm.openWindow();
      final PlaySession s = (await PlaySession.hello(
          own: child, peerKey: adult.publicKey, lobbyToken: adm.lobbyToken!, post: (Map<String, dynamic> b) => adm.handleHello(b, '127.0.0.1')))!;
      final Uint8List frame = await s.sealTurn(utf8.encode('{"col":3}'));
      final List<Uint8List?> got = await Future.wait(<Future<Uint8List?>>[adm.openTurn(frame, '127.0.0.1'), adm.openTurn(frame, '127.0.0.1')]);
      expect(got.whereType<Uint8List>(), hasLength(1));
      // Different frames that arrive together all get through, in order.
      final List<Uint8List> two = <Uint8List>[await s.sealTurn(List<int>.filled(7000, 32)), await s.sealTurn(utf8.encode('{}'))];
      expect((await Future.wait(two.map((Uint8List f) => adm.openTurn(f, '127.0.0.1')))).whereType<Uint8List>(), hasLength(2));
    });

    test('a goodbye the other device never heard is said again when it is heard of', () async {
      final TwoDevices<Connect4PlayGame> t = TwoDevices<Connect4PlayGame>(connect4Spec);
      addTearDown(t.dispose);
      await t.start();
      t.guestT.setLinked(false);
      await pumpEventQueue();
      t.dealerGame.tapColumn(3);
      await pumpEventQueue();
      await t.dealer.finishForNow();
      await pumpEventQueue();
      expect(t.guest.endedForGood, isFalse);
      t.guestT.setLinked(true);
      await pumpEventQueue();
      expect(t.guest.endedForGood, isTrue, reason: 'it was not left waiting for a move that never comes');
    });

    test('a very long line is thinned until the other device takes it', () {
      final Stroke s = Stroke(id: 's', actorId: 'a', actorKind: ActorKind.child, seq: 0, color: '#112233', widthPx: 4, points: <StrokePoint>[
        for (int i = 0; i < 5000; i++) StrokePoint((i % 300).toDouble(), 1),
      ]);
      final Stroke? back = decodeStrokeCompact(encodeStrokeCompact(s), 0);
      expect(back, isNotNull);
      expect(back!.points.first.x, 0);
      expect(back.points.last.x, 4999 % 300);
    });

    test('a server that can open only some of its addresses leaves nothing open', () async {
      final LocalSessionServer server = LocalSessionServer(
          onTurnReceived: (_) {},
          bindAddresses: <InternetAddress>[InternetAddress.loopbackIPv4, InternetAddress('203.0.113.9')], // not ours
          allowLoopback: true);
      await expectLater(server.start(), throwsA(isA<LocalSessionException>()));
      expect(server.port, isNull);
    });

    test('leaving while the advert is still starting advertises nothing', () async {
      final _Broadcast b = _Broadcast(Completer<void>());
      final _Discovery d = _Discovery(b);
      final Future<void> starting = d.start();
      await pumpEventQueue();
      final Future<void> stopping = d.stop();
      b.gate.complete();
      await starting;
      await stopping;
      expect(b.starts, 0);
    });
  });

  group('the network', () {
    test('a receipt nobody answers does not hold up the rest', () async {
      List<OutboxItem> kept = <OutboxItem>[];
      final ReceiptQueue q = ReceiptQueue.over(load: () async => kept, save: (List<OutboxItem> i) async => kept = List<OutboxItem>.of(i));
      final Stopwatch clock = Stopwatch()..start();
      await q.record('m1', (_) => Completer<void>().future);
      expect(clock.elapsed, lessThan(const Duration(seconds: 12)));
      expect(kept, hasLength(1), reason: 'it is tried again later');
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a redirect is never followed with the bearer token', () async {
      final List<String> hit = <String>[];
      final HttpServer s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => s.close(force: true));
      s.listen((HttpRequest r) {
        hit.add(r.uri.path);
        if (r.uri.path == '/v1/me') {
          r.response.statusCode = 302;
          r.response.headers.set('location', '/elsewhere');
        }
        r.response.close();
      });
      OliveTransport.policy = const OliveTransportPolicy(release: false);
      addTearDown(OliveTransport.resetForTesting);
      final String base = 'http://127.0.0.1:${s.port}';
      final c = OliveTransport.clientFor(base);
      addTearDown(c.close);
      final r = await c.get(Uri.parse('$base/v1/me'), headers: <String, String>{'authorization': 'Bearer x'});
      expect(r.statusCode, 302);
      expect(hit, <String>['/v1/me']);
    });
  });

  group('updates', () {
    late Rig rig;
    late Uint8List apk;
    setUp(() async {
      rig = await Rig.create();
      apk = fakeApk(65536 * 2 + 4321);
    });
    tearDown(() async => rig.dispose());

    test('another channel drops the offer that came from the old one', () async {
      await rig.publish(apk);
      final AppUpdater u = rig.updater();
      await u.start();
      await u.checkNow();
      expect(u.phase, UpdatePhase.available);
      await u.setChannel('beta');
      expect(u.phase, UpdatePhase.idle);
      expect(u.manifest, isNull);
    });

    test('an update restored after a restart can still be downloaded and handed on', () async {
      await rig.publish(apk);
      final AppUpdater u = rig.updater();
      await u.start();
      await u.checkNow();
      await u.downloadNow();
      expect(await u.stagedForHandover(), isNotNull);
      final AppUpdater again = rig.updater();
      await again.start();
      await again.downloadNow();
      expect(await again.stagedForHandover(), isNotNull);
    });

    test('an update Google Play already downloaded only needs the restart', () async {
      rig.env.value = wifiPhone(flavor: 'play');
      final AppUpdater u = rig.updater(play: true);
      rig.play.info = const PlayUpdateInfo(available: true, versionCode: 5200, flexibleAllowed: true, downloaded: true);
      await u.start();
      await u.checkNow();
      expect(u.phase, UpdatePhase.ready);
      expect(rig.play.starts, isEmpty);
    });
  });
}
