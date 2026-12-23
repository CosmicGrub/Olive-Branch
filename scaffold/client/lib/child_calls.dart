// OLIVE BRANCH — who listens for a call on her device. MASTERFILE §5.20, §5.25.2, §7.18, §11.
// UNVERIFIED until CI runs it (client/test/).
//
// The knock and the push that brings it used to belong to her home screen. The kiosk shell takes her home off the
// screen whenever it shows something else (the PIN gate, the "take a little break" screen, Guardian mode), so a tablet
// that opened on the PIN gate, or had been locked by wrong codes, had nobody listening and a grown-up's call was lost.
// Now [ChildCallsHost] sits ABOVE the kiosk shell and listens for as long as the app is open. Whether a ring is SHOWN
// is still incoming_call.dart's decision alone (Guardian mode is never covered; every other surface may be, because a
// call never changes the lock).
//
// Her home still knows two things this does not, and hands them over as it learns them: the names to put on the knock,
// and the signed-in session push registration needs.
//
// A connected device only: a locally paired tablet has no session and no push, and gets no host.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'api_client.dart';
import 'auth_session.dart';
import 'call_knock.dart' show KnockEnd;
import 'call_knock_screen.dart' show CallKnockScreen;
import 'call_presence.dart' show CallPresence, KioskSurfaceSignal;
import 'call_screen.dart' show CallScreen;
import 'game_logic.dart' show neutralGrownUp;
import 'incoming_call.dart';
import 'incoming_call_channel.dart';
import 'lock_controller.dart' show Surface;
import 'push_config.dart';
import 'push_service.dart';
import 'wear_sync_channel.dart';

/// The knock controller and the push listener for one child device, whoever owns them.
class ChildCalls {
  ChildCalls({
    required this.baseUrl,
    required this.childId,
    this.navigatorKey,
    this.httpClient,
    this.pushService,
    this.incomingCallChannel,
  });

  final String baseUrl;
  final String childId;
  final GlobalKey<NavigatorState>? navigatorKey;
  final http.Client? httpClient;

  /// Injectable for tests. Null = the real one, and nothing at all in a build with no push settings.
  final PushService? pushService;
  final IncomingCallChannel? incomingCallChannel;

  /// What the knock says until her home has loaded: neutral words, never a guess.
  String childName = '';
  String? callerName;

  PushService? _push;
  IncomingCallController? _calls;
  bool _disposed = false;

  bool get _pushIsOff => pushService == null && FcmConfig.fromEnvironment() == null;

  /// Starts listening for the phone's own ring. Called at once, never behind a server load: a ring that opened the app
  /// is waiting for exactly one attach, and a slow server would lose it.
  void attach() {
    final GlobalKey<NavigatorState>? navKey = navigatorKey;
    if (_calls != null || navKey == null || _pushIsOff) return;
    Future<OliveApi> freshApi() => apiFor(baseUrl, childId: childId, client: httpClient);
    final IncomingCallController calls = IncomingCallController(
      navigatorKey: navKey,
      channel: incomingCallChannel ?? IncomingCallChannel(),
      childId: childId,
      apiProvider: freshApi,
      // The caller's name is not in the push (it is content-free); a neutral phrase until her home knows who is free.
      buildKnock: (String ref, void Function(KnockEnd) ended, Future<void> Function() callEnded) => CallKnockScreen(
          from: callerName ?? neutralGrownUp, who: 'ivy',
          displayName: childName.isEmpty ? 'there' : childName,
          sessionId: ref, childId: childId,
          apiProvider: freshApi, onEnded: ended, onCallEnded: callEnded),
    );
    _calls = calls;
    unawaited(calls.attach());
  }

  /// "Call Dad" on her watch (§21.5). Only the host above the kiosk asks for this: without one her home listens itself.
  /// Needs no push, and like a knock it may sit on top of the PIN pad: calling never changes the lock. It never covers
  /// a grown-up in Guardian mode, and a second tap opens no second call.
  void listenToWatch(WearSyncChannel watch) {
    watch.listenForCallDad(() {
      if (_disposed || CallPresence.inCall) return;
      if (KioskSurfaceSignal.current.value == Surface.guardianEscalation) return;
      unawaited(navigatorKey?.currentState?.push(MaterialPageRoute<void>(
          builder: (_) => CallScreen(who: 'ivy', displayName: childName.isEmpty ? 'there' : childName))));
    });
  }

  /// Registers for push with her session. Called again on every reload: the earlier listener is put away first, and
  /// the knock controller is NOT recreated, so a reload cannot knock twice.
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

/// What a [ChildCallsHost] is made of. Null = the real one; a test passes its own.
class ChildCallParts {
  const ChildCallParts({this.httpClient, this.pushService, this.incomingCallChannel, this.wearSync});
  final http.Client? httpClient;
  final PushService? pushService;
  final IncomingCallChannel? incomingCallChannel;
  final WearSyncChannel? wearSync;
}

/// Keeps a [ChildCalls] alive above the kiosk shell. See the file header.
class ChildCallsHost extends StatefulWidget {
  const ChildCallsHost({
    super.key,
    required this.baseUrl,
    required this.childId,
    required this.navigatorKey,
    required this.child,
    this.parts = const ChildCallParts(),
  });

  final String baseUrl;
  final String childId;
  final GlobalKey<NavigatorState> navigatorKey;
  final ChildCallParts parts;
  final Widget child;

  /// The calls kept above this screen, or null when nothing keeps them (her home then keeps its own).
  static ChildCalls? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_ChildCallsScope>()?.calls;

  @override
  State<ChildCallsHost> createState() => _ChildCallsHostState();
}

class _ChildCallsHostState extends State<ChildCallsHost> {
  late ChildCalls _calls;

  void _open() {
    final ChildCallParts p = widget.parts;
    _calls = ChildCalls(
      baseUrl: widget.baseUrl,
      childId: widget.childId,
      navigatorKey: widget.navigatorKey,
      httpClient: p.httpClient,
      pushService: p.pushService,
      incomingCallChannel: p.incomingCallChannel,
    )
      ..attach()
      ..listenToWatch(p.wearSync ?? WearSyncChannel());
  }

  @override
  void initState() {
    super.initState();
    _open();
  }

  /// The app started again with this same widget keeps this State: another child is listened for as herself.
  @override
  void didUpdateWidget(ChildCallsHost old) {
    super.didUpdateWidget(old);
    if (old.childId == widget.childId) return;
    _calls.dispose();
    _open();
  }

  @override
  void dispose() {
    _calls.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _ChildCallsScope(calls: _calls, child: widget.child);
}

class _ChildCallsScope extends InheritedWidget {
  const _ChildCallsScope({required this.calls, required super.child});
  final ChildCalls calls;
  @override
  bool updateShouldNotify(_ChildCallsScope old) => !identical(old.calls, calls);
}
