// OLIVE BRANCH — family, pairing and first-run cases found in review: a claim that outlives the adult's choice, a request
// for more that a smaller yes made look agreed, votes the family record does not count, a draft that belongs to another
// child, and pictures between grown-ups that must stop going, stay gone, or go while they are being looked at.
// Verified by CI, headless.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:olive_client/cpace.dart';
import 'package:olive_client/device_keys.dart';
import 'package:olive_client/family_ledger.dart';
import 'package:olive_client/family_ledger_state.dart';
import 'package:olive_client/family_profiles.dart';
import 'package:olive_client/onboarding_draft.dart';
import 'package:olive_client/pairing_protocol.dart';
import 'package:olive_client/pairing_trust.dart';
import 'package:olive_client/screen_share.dart';
import 'package:olive_client/screen_share_ui.dart';
import 'package:olive_client/unlock_challenge.dart';
import 'package:olive_client/welcome_logic.dart';
import 'package:olive_client/welcome_screens.dart';

import 'family_test_support.dart';
import 'welcome_test_support.dart';

Future<DeviceKey> _key() => DeviceKey.loadOrCreate(MemoryDeviceKeyRepository());

class _Road implements ShareTransport {
  bool open = false;
  final List<Uint8List> seen = <Uint8List>[];
  Future<ShareReceiveOutcome> Function(Uint8List)? to;
  @override
  Future<bool> deliver(String recipientKeyHex, Uint8List bytes) async {
    if (!open) return false;
    seen.add(bytes);
    if (to != null) await to!(bytes);
    return true;
  }
}

final Uint8List _png = base64.decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

void main() {
  group('pairing', () {
    test('choosing a scanned child drops a claim that was let in before', () async {
      final DeviceKey ak = await _key(), stranger = await _key(), ck = await _key();
      final AdultWindow w = await AdultWindow.open(adultKey: ak, adultName: 'Dad', familyId: 'fam', childId: 'kid', childName: 'Ivy', pin: '4829');
      Future<Map<String, dynamic>> claim(DeviceKey k) async {
        final PakeParty p = await PakeParty.start(isChild: true, password: '4829'.codeUnits, sid: w.sid, ci: Uint8List(0));
        return <String, dynamic>{
          't': 'pake1', 'pv': kPairingProtocolVersion, 'sid': b64(w.sid), 'cpk': b64(k.publicKey), 'dn': 'x', 'm': 'pin', 'Yc': b64(p.share),
        };
      }

      expect((await w.handle(await claim(stranger)))?['t'], 'pake2', reason: 'nobody was chosen yet');
      w.allowChild(childKey: ck.publicKey, childSalt: Uint8List(16));
      expect(await w.handle(<String, dynamic>{'t': 'confirm', 'pv': kPairingProtocolVersion, 'sid': b64(w.sid), 'tagC': b64(Uint8List(32))}), isNull,
          reason: 'the earlier claim is gone: its confirmation is not even weighed');
    });
  });

  group('the unlock picture', () {
    test('a date no clock can hold is a picture we cannot read, not a crash', () async {
      final DeviceKey ak = await _key(), ck = await _key();
      final ChildUnlockHost host = ChildUnlockHost(childKey: ck, adultKey: ak.publicKey, now: () => DateTime(2026, 11, 8));
      final Uri good = Uri.parse(host.issue(UnlockPurpose.unlock).toQr());
      for (final String bad in <String>['8640000000000001', '-1']) {
        final String raw = good.replace(queryParameters: <String, String>{...good.queryParameters, 'e': bad}).toString();
        expect(UnlockChallenge.parse(raw), isNull, reason: bad);
      }
    });

    test('a paused tablet stays paused when it leaves its proof out', () async {
      final DeviceKey ak = await _key(), ck = await _key(), other = await _key();
      DateTime now() => DateTime(2026, 11, 8, 10);
      final TrustBook book = TrustBook(MemoryTrustRepository(), now: now);
      await book.add(certId: 'c1', deviceKey: ck.publicKey, deviceName: 'Tablet', role: PairedRole.child, addedBy: 'Dad');
      expect(await book.observe('c1', other.publicKey), TrustStatus.paused);
      final PairedKid kid = PairedKid(certId: 'c1', childDeviceKey: ck.publicKey, childId: 'kid', deviceName: 'Tablet', issuedAtMs: 1);
      final ChildUnlockHost host = ChildUnlockHost(childKey: ck, adultKey: ak.publicKey, now: now);
      final UnlockResponder phone = UnlockResponder(adultKey: ak, kids: () async => <PairedKid>[kid], trust: book, now: now);
      final ChallengeView? v = await phone.inspect(host.issue(UnlockPurpose.unlock).toQr());
      expect(v?.verdict, UnlockVerdict.paused);
    });
  });

  group('welcoming', () {
    test('a smaller yes does not make the bigger request, which got a no, look agreed', () async {
      final World w = await World.make();
      final LedgerEntry big = await w.svc(w.mom).propose(w.draft(trusted()));
      final LedgerEntry small = await w.svc(w.dad!).yesToSmaller(big.hashHex, lookOnly());
      await w.svc(w.mom).answer(small.hashHex, WelcomeAnswer.yes);
      await w.candidateAccepts(small);
      expect((await w.state()).members.any((LedgerMember m) => m.name == 'Jo'), isTrue);
      final WelcomeRequest first = (await w.svc(w.mom).overview()).jo;
      expect(first.hashHex, big.hashHex);
      expect(first.status, 'declined');
      expect((await w.svc(w.dad!).overview()).sent.firstWhere((WelcomeRequest r) => r.hashHex == small.hashHex).status, 'welcomed');
    });

    test('a phone that joined after the question can not answer it, and does not take it off the first phone', () async {
      final World w = await World.make();
      final LedgerEntry e = await w.svc(w.mom).propose(w.draft(trusted()));
      final P late = await P.make(7);
      w.fam.clock = w.now + 1000;
      await w.fam.add(w.dad!, EntryType.deviceAdd, <String, Object?>{
        'gid': w.dad!.gid, 'kind': 'guardian', 'childId': null, 'name': 'Tablet', 'dev': late.recValue, 'legacy': false, 'orig': null,
      }, at: w.now + 1000);
      w.now += 3 * day; // the new phone has settled in; the question is still open
      final LedgerState s = await w.state();
      expect(s.deviceFor(late.key.publicKey), isNull, reason: 'its own yes is still missing');
      await w.fam.vote(late, w.fam.entries.last, 'yes', at: w.now - 2 * day);
      expect((await w.state()).deviceFor(late.key.publicKey), isNotNull);
      expect((await w.svc(late).overview()).forMe, isEmpty, reason: 'the record would not count it');
      await w.fam.vote(late, e, 'yes', at: w.now);
      expect((await w.svc(w.dad!).overview()).forMe.single.hashHex, e.hashHex, reason: 'still theirs to answer, on the phone they had');
    });

    test('a no the family record does not count starts no week of waiting', () async {
      final World w = await World.make();
      final WelcomeService mom = w.svc(w.mom);
      final LedgerEntry e = await mom.propose(w.draft(trusted()));
      final P stranger = await P.make(9);
      await w.fam.vote(stranger, e, 'no', at: w.now);
      await mom.cancel((await mom.overview()).jo);
      await mom.propose(w.draft(trusted()));
    });

    test('the children a request covers are named', () {
      final MemberProfile p = MemberProfile.defaults(Preset.trustedCarer, children: <String>['a', 'b']);
      expect(childrenWords(p, const <String, String>{'a': 'Ivy', 'b': 'Max'}), 'Ivy, Max');
      expect(childrenWords(p, const <String, String>{'a': 'Ivy'}), 'Ivy, one child this phone has no name for');
      expect(childrenWords(trusted(), const <String, String>{}), 'All the children');
    });
  });

  group('the answers from before the tablet was connected', () {
    const OnboardingDraft done = OnboardingDraft(age: 7, gender: 'girl', complete: true, ageLocked: true);

    test('belong to the first child it is connected to, never to the next one', () async {
      final MemoryOnboardingDraftRepository disk = MemoryOnboardingDraftRepository(done);
      final DraftForChild a = DraftForChild(disk, 'a'), b = DraftForChild(disk, 'b');
      Future<DraftSyncOutcome> sync(DraftForChild r, List<String?> sent, {bool offline = false}) => syncOnboardingDraft(
          repo: r,
          fetchHasOnboarded: () async => offline ? throw StateError('offline') : false,
          putGender: (String? g) async => sent.add(g));
      final List<String?> toA = <String?>[], toB = <String?>[];
      expect(await sync(a, toA, offline: true), DraftSyncOutcome.deferred);
      expect(await sync(b, toB), DraftSyncOutcome.nothingPending, reason: 'she gets her own welcome');
      expect(toB, isEmpty);
      await b.clear();
      expect(await sync(a, toA), DraftSyncOutcome.uploaded);
      expect(toA, <String?>['girl']);
      expect(await disk.load(), isNull);
    });

    test('whose they are survives a restart', () {
      final OnboardingDraft back = OnboardingDraft.fromJson(done.boundTo('a').toJson());
      expect(back.forChild, 'a');
      expect(back.ageLocked, isTrue);
    });
  });

  group('a picture between grown-ups', () {
    late P mom, dad;
    late Fam fam;
    late int now;
    late LedgerState state;
    late _Road road;

    setUp(() async {
      mom = await P.make(1);
      dad = await P.make(2);
      fam = await Fam.found(mom);
      await fam.welcomeParent(mom, dad, others: <P>[]);
      now = t0 + 3 * day;
      state = await fam.state(now);
      road = _Road();
    });

    ScreenShareService svc(P who, {ShareBoxRepository? box, ShareTransport? over}) => ScreenShareService(
        box: box ?? MemoryShareBoxRepository(),
        identity: () async => ShareIdentity(device: who.key, agreement: who.agree, state: state),
        transport: over ?? const NoShareTransport(),
        nowMs: () => now);

    ShareRecipient toDad() => eligibleShareRecipients(state, mom.key.publicKey, now).single;

    test('is not sent to a phone that has left the family since it was sealed; a take-back still goes', () async {
      final ScreenShareService s = svc(mom, over: road);
      await s.send(png: _png, to: toDad(), namesHidden: false);
      await fam.add(mom, EntryType.deviceRevoke, <String, Object?>{'key': dad.key.publicKey, 'eff': now + 3 * day, 'reason': 'lost'}, at: now);
      now += 4 * day;
      state = await fam.state(now);
      expect(eligibleShareRecipients(state, mom.key.publicKey, now), isEmpty);
      road.open = true;
      expect(await s.flush(), 0);
      expect(road.seen, isEmpty);
      await s.takeBack((await s.sent()).single.idHex);
      expect(road.seen, hasLength(1));
    });

    test('stays taken back however many other notices come after it', () async {
      final MemoryShareBoxRepository box = MemoryShareBoxRepository();
      final ScreenShareService d = svc(dad, box: box);
      final Uint8List sealed = await sealShare(sender: mom.key, state: state, to: toDad(), png: _png, namesHidden: false, nowMs: now, expiryDays: 7);
      expect(await d.receive(sealed), ShareReceiveOutcome.kept);
      await d.putAway((await d.inbox()).single.idHex);
      for (int i = 0; i < 201; i++) {
        final Uint8List id = Uint8List(16)..buffer.asByteData().setUint32(0, i + 1);
        await d.receive(await sealRetract(sender: mom.key, id: id, toDeviceKey: dad.key.publicKey, nowMs: now));
      }
      expect(await d.receive(sealed), ShareReceiveOutcome.putAway);
      now += 40 * day;
      await d.inbox();
      expect((await box.load()).gone, isEmpty, reason: 'and the marks go once no copy could be opened');
    });

    testWidgets('goes from the screen when its time is up', (WidgetTester t) async {
      late ReceivedShare r;
      late ScreenShareService d;
      await t.runAsync(() async {
        d = svc(dad);
        await d.receive(await sealShare(sender: mom.key, state: state, to: toDad(), png: _png, namesHidden: false, nowMs: now, expiryDays: 1));
        r = (await d.inbox()).single;
      });
      await t.pumpWidget(MaterialApp(home: ScreenShareViewer(service: d, share: r)));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump();
      expect(find.byKey(const Key('viewerImage')), findsOneWidget);
      now += day;
      await t.pump(const Duration(days: 1));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump();
      expect(find.byKey(const Key('viewerImage')), findsNothing);
      expect(find.byKey(const Key('viewerGone')), findsOneWidget);
    });
  });
}
