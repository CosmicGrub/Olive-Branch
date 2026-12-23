// UNVERIFIED on a real device and against Google: covered by flutter test only (MASTERFILE 7.20).
// OLIVE BRANCH — who answers the door on her tablet: the knock controller and the push listener, in one object that
// can outlive her home screen. MASTERFILE §5.25.2, §7.18.
//
// The kiosk shell REPLACES her home with the PIN pad or the locked-out screen, which disposes the home. While these two
// belonged to the home, a tablet that had been put down once (every trip to the background lands on the PIN pad) stopped
// listening, and a call never knocked until a grown-up typed the PIN. incoming_call.dart's rule is the opposite: every
// surface but Guardian mode lets a knock sit on top, because calling never changes the lock. So the app root owns the
// desk (main_live.dart) and the home only lends it what it knows: her name, who is calling, and a session.
//
// A home that is given no desk makes and disposes its own (child_home_live.dart).
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'api_client.dart';
import 'auth_session.dart';
import 'call_knock.dart' show KnockEnd;
import 'call_knock_screen.dart' show CallKnockScreen;
import 'call_presence.dart';
import 'call_screen.dart' show CallScreen;
import 'game_logic.dart' show neutralGrownUp;
import 'incoming_call.dart';
import 'incoming_call_channel.dart';
import 'lock_controller.dart' show Surface;
import 'push_config.dart';
import 'push_service.dart';
import 'wear_sync_channel.dart';

class ChildCallDesk {
  ChildCallDesk({
    required this.baseUrl,
    required this.childId,
    required this.navigatorKey,
    this.httpClient,
    this.incomingCallChannel,
    this.pushService,
    this.wearSync,
  });

  final String baseUrl;
  final String childId;
  final GlobalKey<NavigatorState> navigatorKey;
  final http.Client? httpClient;

  /// Injectable for tests: the phone's own ring surface. Null = the real bridge.
  final IncomingCallChannel? incomingCallChannel;

  /// Injectable for tests: the guarded door to push. Null = the real one, which does nothing at all unless the build was
  /// given Firebase settings and this device has a signed-in session.
  final PushService? pushService;

  /// Injectable for tests: the watch bridge. Null = the real one (Android only).
  final WearSyncChannel? wearSync;

  /// What her home last knew. The push itself carries no name (it is content-free), so until the home knows who is
  /// free the knock says a neutral phrase.
  String childName = '';
  String? callerName;

  IncomingCallController? _calls;
  PushService? _push;
  bool _disposed = false;

  bool get _pushIsOff => pushService == null && FcmConfig.fromEnvironment() == null;

  Future<OliveApi> _freshApi() => apiFor(baseUrl, childId: childId, client: httpClient);

  // The knock, wired as soon as the app opens and NOT behind the server load. A ring that opened the app from
  // a closed state (the phone posted it natively) is waiting in IncomingCallBridge for exactly one "attach"; if
  // that waited for fetchMe/inbox/presence to succeed, a slow or unreachable server would lose the ring (it ages
  // past the knock's ninety seconds, or the load fails and attach never runs). Only the push-token registration
  // ([startPush]) needs a session. A second call does nothing, so a home that comes back cannot knock twice.
  void attach() {
    if (_disposed) return;
    _listenToWatch();
    if (_calls != null || _pushIsOff) return;
    final IncomingCallController calls = IncomingCallController(
      navigatorKey: navigatorKey,
      channel: incomingCallChannel ?? IncomingCallChannel(),
      childId: childId,
      apiProvider: _freshApi,
      buildKnock: (String ref, void Function(KnockEnd) ended, Future<void> Function() callEnded) => CallKnockScreen(
          from: callerName ?? neutralGrownUp, who: 'ivy',
          displayName: childName.isEmpty ? 'there' : childName,
          sessionId: ref, childId: childId,
          apiProvider: _freshApi, onEnded: ended, onCallEnded: callEnded),
    );
    _calls = calls;
    unawaited(calls.attach());
  }

  bool _watching = false;

  // "Call Dad" on her watch (§21.5). Needs no push, and like a knock it may sit on top of the PIN pad: calling never
  // changes the lock. It never covers a grown-up in Guardian mode, and a second tap opens no second call.
  void _listenToWatch() {
    if (_watching) return;
    _watching = true;
    (wearSync ?? WearSyncChannel()).listenForCallDad(() {
      if (_disposed || CallPresence.inCall) return;
      if (KioskSurfaceSignal.current.value == Surface.guardianEscalation) return;
      unawaited(navigatorKey.currentState?.push(MaterialPageRoute<void>(
          builder: (_) => CallScreen(who: 'ivy', displayName: childName.isEmpty ? 'there' : childName))));
    });
  }

  /// Registers this device for push with the session her home just opened. Each load of the home starts it again: the
  /// earlier listener is put away first, and the knock controller is kept.
  Future<void> startPush(String token) async {
    if (_disposed || _pushIsOff) return;
    final PushService service = pushService ?? PushService();
    _push?.dispose();
    _push = service;
    final IncomingCallController? calls = _calls;
    final PushDispatcher dispatcher = PushDispatcher(
      onCallIncoming: calls == null ? null : (String ref) => calls.onRing(ref),
      onCallCancelled: calls == null ? null : (String ref) => calls.onCancel(ref),
      // message_ready is deliberately not wired here (MASTERFILE 7.19 and 7.20): her home carries no dot or count,
      // so there is nothing for it to refresh. The Messages screen reads her inbox itself, on open, on return to
      // the app and every minute, and the system banner has already told a closed app that something is waiting.
    );
    final OliveApi api = OliveApi(baseUrl, token, client: httpClient, session: AuthSession.current);
    await service.start(api: api, onPointer: dispatcher.handle);
  }

  void dispose() {
    _disposed = true;
    _push?.dispose();
    _calls?.dispose();
  }
}
