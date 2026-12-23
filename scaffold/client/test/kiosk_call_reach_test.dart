// OLIVE BRANCH — a call reaches her tablet while the kiosk shows the PIN pad. MASTERFILE §5.20, §5.25.2, §7.18.
//
// The real root (OliveLive), its real KioskShell and the real knock controller; only Google, the network and the
// phone's native side are faked. Putting the tablet down lands it on the PIN pad, which replaces her home: the call
// must still knock on top of it, and the lock must be exactly where it was afterwards.
import 'dart:async';
import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:olive_client/adult_gate.dart';
import 'package:olive_client/call_presence.dart';
import 'package:olive_client/call_screen.dart';
import 'package:olive_client/child_call_desk.dart';
import 'package:olive_client/child_home_live.dart';
import 'package:olive_client/incoming_call_channel.dart';
import 'package:olive_client/kiosk_channel.dart';
import 'package:olive_client/lock_controller.dart' show Surface;
import 'package:olive_client/main_live.dart';
import 'package:olive_client/push_channel.dart';
import 'package:olive_client/push_config.dart';
import 'package:olive_client/push_service.dart';
import 'package:olive_client/wear_sync_channel.dart';

const String _session = '3f2c1a9e-7d4b-4c1e-9a55-0b1c2d3e4f50';

class _NoStream extends MockStreamHandler {
  @override
  void onListen(Object? arguments, MockStreamHandlerEventSink events) {}
  @override
  void onCancel(Object? arguments) {}
}

class _Watch extends WearSyncChannel {
  void Function()? tapped;
  @override
  void listenForCallDad(void Function() onCallDadRequested) => tapped = onCallDadRequested;
}

void main() {
  late _Watch watch;
  const MethodChannel phone = MethodChannel('test/kiosk_call_phone');
  late List<String> phoneCalls;
  late StreamController<RemoteMessage> messages;
  late int desks;

  setUp(() {
    CallPresence.reset();
    phoneCalls = <String>[];
    messages = StreamController<RemoteMessage>.broadcast();
    desks = 0;
    watch = _Watch();
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockStreamHandler(KioskChannel.eventChannel, _NoStream());
    m.setMockMethodCallHandler(phone, (MethodCall c) async {
      phoneCalls.add(c.method);
      return null;
    });
  });
  tearDown(() {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockStreamHandler(KioskChannel.eventChannel, null);
    m.setMockMethodCallHandler(phone, null);
  });

  http.Client server() => MockClient((http.Request r) async {
        final String p = r.url.path;
        if (p == '/v1/auth/dev-login') return http.Response(jsonEncode(<String, Object?>{'token': 'tok'}), 200);
        if (p == '/v1/me') return http.Response(jsonEncode(<String, Object?>{'displayName': 'Ivy', 'yearsOld': 6}), 200);
        if (p.endsWith('/now')) return http.Response(jsonEncode(<String, Object?>{'sleepsUntilHandover': null}), 200);
        if (p == '/v1/me/device-tokens') return http.Response(jsonEncode(<String, Object?>{'id': 'row-1'}), 200);
        return http.Response('{}', 404);
      });

  ChildCallDesk desk(String childId, GlobalKey<NavigatorState> nav) {
    desks++;
    return ChildCallDesk(
      baseUrl: 'http://api.test',
      childId: childId,
      navigatorKey: nav,
      httpClient: server(),
      incomingCallChannel: IncomingCallChannel(channel: phone),
      wearSync: watch,
      pushService: PushService(
        config: FcmConfig.tryParse(
            projectId: 'olive-test-project', appId: '1:123456789012:android:0123456789abcdef',
            apiKey: 'test-only-key-not-real-0123456789', senderId: '123456789012'),
        platformSupported: true,
        channelFactory: (api, onPointer) => PushChannel(api,
            onForegroundPointer: onPointer,
            deps: PushChannelDeps(
                initializeFirebase: () async {},
                getToken: () async => 'device-token-1',
                onTokenRefresh: const Stream<String>.empty(),
                onMessage: messages.stream)),
      ),
    );
  }

  Future<void> start(WidgetTester t, {String childId = 'child-a', bool localHome = false}) async {
    await http.runWithClient(() async {
      await t.pumpWidget(OliveLive(
          childId: childId, session: null, localHome: localHome, localName: localHome ? 'Ivy' : null, makeCallDesk: desk));
      await t.pump(const Duration(milliseconds: 100));
      await t.pump(const Duration(milliseconds: 100));
    }, server);
  }

  Future<void> putDown(WidgetTester t) async {
    for (final s in <AppLifecycleState>[AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byType(AdultGate), findsOneWidget);
    expect(find.byType(LiveChildHomeScreen), findsNothing);
  }

  Future<void> native(WidgetTester t, String method, Map<String, Object?> args) async {
    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
        phone.name, const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)), (_) {});
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
  }

  testWidgets('the phone rings while the PIN pad is up: she sees the knock, and the PIN pad is still there after it', (t) async {
    await start(t);
    await putDown(t);
    await native(t, IncomingCallChannel.eRing, <String, Object?>{'ref': _session});
    expect(find.text('Answer'), findsOneWidget);
    await native(t, IncomingCallChannel.eCancel, <String, Object?>{'ref': _session});
    expect(find.text('Answer'), findsNothing);
    expect(find.byType(AdultGate), findsOneWidget, reason: 'a call never changes the lock');
    expect(find.byType(LiveChildHomeScreen), findsNothing);
  });

  testWidgets('a push that arrives while the PIN pad is up knocks too', (t) async {
    await start(t);
    expect(messages.hasListener, isTrue);
    await putDown(t);
    expect(messages.hasListener, isTrue);
    messages.add(const RemoteMessage(data: <String, dynamic>{'kind': 'call_incoming', 'ref': _session}));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.text('Answer'), findsOneWidget);
    messages.add(const RemoteMessage(data: <String, dynamic>{'kind': 'call_cancelled', 'ref': _session}));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(AdultGate), findsOneWidget);
  });

  testWidgets('one listener for the life of the app; another child gets another; it stops with the app', (t) async {
    await start(t);
    await putDown(t);
    expect(phoneCalls.where((c) => c == IncomingCallChannel.mAttach), hasLength(1));
    expect(desks, 1);
    await start(t, childId: 'child-b');
    expect(desks, 2);
    await t.pumpWidget(const SizedBox());
    expect(messages.hasListener, isFalse);
  });

  testWidgets('a locally paired tablet has no session, so it listens for nothing', (t) async {
    await start(t, localHome: true);
    expect(desks, 0);
    expect(phoneCalls, isEmpty);
  });

  testWidgets('"Call Dad" on her watch opens the call while the PIN pad is up, but never over a grown-up', (t) async {
    await start(t);
    await putDown(t);
    final Surface? surface = KioskSurfaceSignal.current.value;
    KioskSurfaceSignal.current.value = Surface.guardianEscalation;
    watch.tapped!();
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(CallScreen), findsNothing);
    KioskSurfaceSignal.current.value = surface;
    watch.tapped!();
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(CallScreen), findsOneWidget);
    expect(t.widget<CallScreen>(find.byType(CallScreen)).displayName, 'Ivy');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 30));
  });
}
