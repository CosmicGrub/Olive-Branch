// UNVERIFIED on a real device and against Google: covered by flutter test only (MASTERFILE 7.20).
// OLIVE BRANCH — push and calls for a CONNECTED child device, owned above her home. MASTERFILE §11, §5.20, §7.18.
//
// WHY THIS IS NOT INSIDE HER HOME. The kiosk shell REPLACES her home with the PIN gate or the locked-out screen
// whenever the app is sent to the background, and that disposes it. A ring that opens the app then, or arrives while
// one of those screens shows, still has to knock. So the app's root (main_live.dart) owns one [ChildCalls] for the
// whole run and lends it to her home, which only tells it the names it learned and hands it a session for push.
// Ringing never changes or unlocks the kiosk: the knock is an ordinary route on top (incoming_call.dart's rules).
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'api_client.dart';
import 'auth_session.dart';
import 'call_knock.dart' show KnockEnd;
import 'call_knock_screen.dart' show CallKnockScreen;
import 'game_logic.dart' show neutralGrownUp;
import 'incoming_call.dart';
import 'incoming_call_channel.dart';
import 'push_config.dart';
import 'push_service.dart';

class ChildCalls {
  ChildCalls({
    required this.baseUrl,
    required this.childId,
    this.navigatorKey,
    this.httpClient,
    this.pushService,
    this.channel,
  });

  final String baseUrl;
  final String childId;

  /// Where a knock is shown. Null = this build has nowhere to knock: push still registers, rings are not shown.
  final GlobalKey<NavigatorState>? navigatorKey;
  final http.Client? httpClient;

  /// Injectable for tests. Null = the real one, which does nothing unless the build has Firebase settings.
  final PushService? pushService;
  final IncomingCallChannel? channel;

  /// Who is free to call and what she is called, once her home has learned them; neutral words until then.
  String? callerName;
  String? childName;

  IncomingCallController? _controller;
  PushService? _running;
  bool _disposed = false;

  bool get _off => pushService == null && FcmConfig.fromEnvironment() == null; // push is off in this build

  // The knock, wired as soon as the app opens and NOT behind any server load. A ring that opened the app from a
  // closed state (the phone posted it natively) is waiting in IncomingCallBridge for exactly one "attach"; if that
  // waited for a load to succeed, a slow or unreachable server would lose the ring (it ages past the knock's ninety
  // seconds, or the load fails and attach never runs). Only the push-token registration needs a session.
  void attach() {
    final GlobalKey<NavigatorState>? navKey = navigatorKey;
    if (_controller != null || navKey == null || _off) return;
    Future<OliveApi> freshApi() => apiFor(baseUrl, childId: childId, client: httpClient);
    final IncomingCallController calls = IncomingCallController(
      navigatorKey: navKey,
      channel: channel ?? IncomingCallChannel(),
      childId: childId,
      apiProvider: freshApi,
      // The caller's name is not in the push (it is content-free); a neutral phrase until the home knows who is free.
      buildKnock: (String ref, void Function(KnockEnd) ended, Future<void> Function() callEnded) =>
          CallKnockScreen(
            from: callerName ?? neutralGrownUp, who: 'ivy',
            displayName: (childName ?? '').isEmpty ? 'there' : childName!,
            sessionId: ref, childId: childId,
            apiProvider: freshApi, onEnded: ended, onCallEnded: callEnded),
    );
    _controller = calls;
    unawaited(calls.attach());
  }

  /// Registers for push with a real session. Never throws and shows nothing.
  Future<void> startPush(String token) async {
    if (_disposed || _off) return;
    final PushService service = pushService ?? PushService();
    // A reload of her home starts push again: put the earlier listener away first. The knock controller is NOT
    // recreated: it was attached when the app opened, so a reload cannot knock twice.
    _running?.dispose();
    _running = service;
    final IncomingCallController? calls = _controller;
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
    _running?.dispose();
    _controller?.dispose();
  }
}
