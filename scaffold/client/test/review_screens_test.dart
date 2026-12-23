// OLIVE BRANCH — screen cases found in review: what a screen shows after a day or a page changed under it, a lock that
// cannot be read, a saved list that is read late, words that promise more than happens, and controls a keyboard or a
// screen reader could not use. Verified by CI, headless.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:olive_client/access_settings.dart';
import 'package:olive_client/child_home.dart';
import 'package:olive_client/child_home_live.dart';
import 'package:olive_client/colour_day_logic.dart';
import 'package:olive_client/compass_repositories.dart';
import 'package:olive_client/contact_labels.dart';
import 'package:olive_client/daily_time_gate.dart';
import 'package:olive_client/grownup_labels.dart';
import 'package:olive_client/her_colour_guardian.dart';
import 'package:olive_client/her_colour_store.dart';
import 'package:olive_client/her_suites_screen.dart';
import 'package:olive_client/jokebook_screen.dart';
import 'package:olive_client/journal_lock.dart';
import 'package:olive_client/journal_screen.dart';
import 'package:olive_client/local_pin.dart';
import 'package:olive_client/local_services.dart';
import 'package:olive_client/local_store.dart';
import 'package:olive_client/maturation_ladder.dart';
import 'package:olive_client/message_player.dart';
import 'package:olive_client/parent_learn_logic.dart';
import 'package:olive_client/parent_learn_screens.dart';
import 'package:olive_client/parent_learn_store.dart';
import 'package:olive_client/daily_time_logic.dart';
import 'package:olive_client/daily_time_store.dart';
import 'package:olive_client/growing_care_store.dart';
import 'package:olive_client/home_plan_store.dart';
import 'package:olive_client/local_repositories.dart';
import 'package:olive_client/play_window_gate.dart';
import 'package:olive_client/play_window_screen.dart';
import 'package:olive_client/read_aloud.dart';
import 'package:olive_client/rhythm_logic.dart';
import 'package:olive_client/rhythm_screens.dart';
import 'package:olive_client/rhythm_voice_repositories.dart';
import 'package:olive_client/store_cipher.dart';
import 'package:olive_client/teen_logic.dart';
import 'package:olive_client/teen_screens.dart';
import 'package:olive_client/teen_store.dart';
import 'package:olive_client/theme.dart';
import 'package:olive_client/theme_data.dart';
import 'package:olive_client/ui/olive_controls.dart';
import 'package:olive_client/ui/olive_layers.dart';
import 'package:olive_client/ui/olive_media.dart';
import 'package:olive_client/ui/olive_palette.dart';
import 'package:olive_client/voice_logic.dart';
import 'package:olive_client/voice_screens.dart';
import 'package:olive_client/wants_needs.dart';
import 'package:olive_client/weeks_screen.dart';

import 'rv_support.dart';
import 'village_support.dart' show freshVillage;

class _BrokenPin implements LocalPinRepository {
  bool broken = true;
  @override
  Future<LocalPinRecord?> load() async => broken ? throw StateError('disk') : null;
  @override
  Future<void> save(LocalPinRecord record) async {}
  @override
  Future<void> clear() async {}
}

class _Voice implements ReadAloudEngine, ReadAloudFinishes, ReadAloudVolume {
  VoidCallback? done;
  final List<double> volumes = <double>[];
  @override
  set onFinished(VoidCallback? f) => done = f;
  @override
  Future<void> setVolume(double volume) async => volumes.add(volume);
  @override
  Future<void> speak(String text) async {}
  @override
  Future<void> stop() async {}
}

/// The real cipher cannot finish under the widget tester's clock.
class _PlainCipher implements StoreCipher {
  @override
  Future<Uint8List> seal(Uint8List plain, List<int> aad) async => plain;
  @override
  Future<Uint8List> open(Uint8List box, List<int> aad) async => box;
}

LocalServices _device() => LocalServices(
    store: LocalStore(backend: MemoryStoreBackend(), cipher: _PlainCipher()), childId: 'ivy', isLive: false, demoSeeds: false);

/// A box that will not take anything.
class _FullDisk extends MemoryWorryRepository {
  bool failing = true;
  @override
  Future<void> save(List<Worry> box) async => failing ? throw StateError('disk full') : super.save(box);
}

/// A device whose lists take a while to read.
class _SlowLists extends WantsNeedsRepository {
  _SlowLists(super.ns, this.gate);
  final Completer<void> gate;
  @override
  Future<List<({String text, bool done})>?> load(String list) async {
    await gate.future;
    return super.load(list);
  }
}

class _Port implements MessagePlaybackPort {
  int plays = 0;
  @override
  final ValueNotifier<PlaybackSnapshot> state = ValueNotifier<PlaybackSnapshot>(const PlaybackSnapshot());
  @override
  Future<void> openFile(String path) async {}
  @override
  Future<void> play() async {
    plays++;
    state.value = const PlaybackSnapshot(playing: true);
  }

  @override
  Future<void> pause() async => state.value = const PlaybackSnapshot();
  @override
  Future<void> replay() async {}
  @override
  Widget? view() => null;
  @override
  Future<void> dispose() async {}
}

class _Counter extends StatefulWidget {
  const _Counter();
  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  int n = 0;
  @override
  Widget build(BuildContext context) => Scaffold(body: TextButton(onPressed: () => setState(() => n++), child: Text('n$n')));
}

void main() {
  testWidgets('a journal whose lock cannot be read stays closed, and asking again opens it', (WidgetTester t) async {
    await phone(t, w: 700, h: 2400);
    final _BrokenPin repo = _BrokenPin();
    await t.pumpWidget(app(JournalScreen(childName: 'Ivy', childAge: 13, lock: JournalLock(LocalPinService(repo)))));
    await t.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.byKey(const Key('journalUnreadable')), findsOneWidget);
    repo.broken = false;
    await t.tap(find.byKey(const Key('journalTryAgain')));
    await t.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('telling a grown-up a joke uses the name she calls them', (WidgetTester t) async {
    await phone(t, w: 390, h: 900);
    await t.pumpWidget(const MaterialApp(
        home: GrownupLabelScope(
            labels: GrownupLabels(contacts: <GrownupContact>[GrownupContact(id: 'g', guardianLabel: 'Baba', kind: GrownupKind.dad)],
                age: AgeLockState(age: 14, locked: true)),
            child: JokebookScreen(childName: 'Ivy', childAge: 14))));
    await t.tap(find.text('Tell me one!'));
    await t.pumpAndSettle();
    await t.tap(find.text('Tap for the punchline'));
    await t.pumpAndSettle();
    final BuildContext c = t.element(find.byType(JokebookScreen));
    final String name = GrownupLabelScope.read(c).nameFor();
    expect(name, isNot(GrownupLabels.none.nameFor()));
    await t.tap(find.textContaining('Tell ').last);
    await t.pumpAndSettle();
    expect(find.descendant(of: find.byType(BottomSheet), matching: find.textContaining(name)), findsWidgets);
  });

  testWidgets('a screen pushed over the kiosk shell can still ask for the grown-up', (WidgetTester t) async {
    addTearDown(() => GrownUpProofScope.shell.value = null);
    int asked = 0;
    late BuildContext c;
    await t.pumpWidget(MaterialApp(home: Builder(builder: (BuildContext x) {
      c = x;
      return const SizedBox();
    })));
    expect(GrownUpProofScope.verifierFor(c), isNull);
    GrownUpProofScope.shell.value = (BuildContext _) async {
      asked++;
      return true;
    };
    expect(await GrownUpProofScope.verifierFor(c)!(c), isTrue);
    expect(asked, 1);
  });

  testWidgets('the wind-down line does not start the games over', (WidgetTester t) async {
    DateTime now = DateTime(2026, 11, 9, 18, 50);
    final MemoryColourStore s =
        MemoryColourStore(now: () => now, window: const PlayWindow(opensMin: 930, restsMin: 1140, windDownMin: 30));
    await t.pumpWidget(MaterialApp(home: PlayWindowGate(store: s, child: const _Counter())));
    await t.pumpAndSettle();
    await t.tap(find.text('n0'));
    await t.pump();
    now = DateTime(2026, 11, 9, 19, 2);
    await t.pump(const Duration(minutes: 1));
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const Key('windDownBanner')), findsOneWidget);
    expect(find.text('n1'), findsOneWidget);
  });

  group('reading aloud', () {
    test('when a reading ends by itself nobody is speaking any more', () async {
      final _Voice v = _Voice();
      final ReadAloudController c = ReadAloudController(engine: v);
      final Object me = Object();
      await c.speak('hello', owner: me);
      expect(c.isSpeaking(me), isTrue);
      v.done!();
      expect(c.isSpeaking(me), isFalse);
    });

    testWidgets('it is never louder than the sound level her grown-up chose, while that screen is up', (WidgetTester t) async {
      final _Voice v = _Voice();
      final ReadAloudController c = ReadAloudController(engine: v);
      final RhythmVoiceService s = freshService();
      await s.saveSensory(guardian, const SensoryProfile(sound: SoundLevel.low));
      final double low = sensoryDefaults(const SensoryProfile(sound: SoundLevel.low)).volume;
      expect(low, lessThan(1));
      Widget at(Widget child) => MaterialApp(home: ReadAloudScope(controller: c, child: child));
      await t.pumpWidget(at(SensoryScope(service: s, child: const SizedBox())));
      await t.pumpAndSettle();
      await c.speak('soft', owner: 1);
      expect(v.volumes, <double>[low]);
      await t.pumpWidget(at(const SizedBox()));
      await c.speak('as before', owner: 1);
      expect(v.volumes, <double>[low, 1]);
    });
  });

  testWidgets('a sky is today\'s only: at midnight yesterday\'s is no longer shown as picked', (WidgetTester t) async {
    await phone(t);
    DateTime now = DateTime(2026, 11, 8, 23, 59);
    final RhythmVoiceService s = RhythmVoiceService.memory(childId: 'ivy', clock: () => now);
    await t.pumpWidget(app(FeelingsWeatherScreen(service: s)));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('weather_stormy')));
    await t.pumpAndSettle();
    bool? on() => t.getSemantics(find.byKey(const Key('weather_stormy'))).flagsCollection.isSelected.toBoolOrNull();
    expect(on(), isTrue);
    now = DateTime(2026, 11, 9, 0, 1);
    await t.pump(const Duration(minutes: 1));
    await t.pump();
    expect(on(), isNot(isTrue));
  });

  testWidgets('two homes with the same name are still two homes', (WidgetTester t) async {
    await phone(t, w: 800, h: 1400);
    await t.pumpWidget(app(WeeksScreen(childName: 'Ivy', guardianColors: const <String, Color>{'Mommy': Color(0xFFAD1457)}, nights: <CustodyNight>[
      for (int i = 0; i < 7; i++) CustodyNight(dateIso: '2026-11-${(9 + i).toString().padLeft(2, '0')}', withWhom: 'Mommy', home: i < 4 ? 0 : 1),
    ])));
    await t.pump();
    final Set<Color?> beads = <Color?>{
      for (final Element e in find.byType(Container).evaluate())
        if ((e.widget as Container).decoration case BoxDecoration(shape: BoxShape.circle, :final Color color)) color,
    };
    expect(beads, containsAll(const <Color>[Color(0xFFAD1457), Color(0xFF00838F)]));
  });

  testWidgets('a calendar step her grown-ups moved later is look-only until then, and says the real age', (WidgetTester t) async {
    await phone(t, w: 600, h: 1600);
    final LocalServices device = _device();
    final LadderRepository ladder = LadderRepository(device.area('ladder'));
    final TeenRepository teen = TeenRepository(device.area('teen'));
    await t.runAsync(() => ladder.save(const LadderState(agesLater: <Grant, int>{Grant.ownCalendar: 16})));
    await t.pumpWidget(app(TeenCalendarScreen(age: 15, repository: teen, clock: () => DateTime(2026, 11, 9, 9), ladder: ladder)));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pumpAndSettle();
    expect(find.textContaining('from 16'), findsOneWidget);
  });

  testWidgets('a rule kept on this phone is not said to reach the other grown-up', (WidgetTester t) async {
    await phone(t, w: 500, h: 2400);
    final LocalStoreLearnStore store = LocalStoreLearnStore(_device().area('learn', ownerId: 'g1'));
    await t.runAsync(() => store.saveSettings(const LearnSettings(rulesList: true)));
    await t.pumpWidget(app(RulesScreen(principal: const LearnPrincipal('guardian', 'g1'), store: store)));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pumpAndSettle();
    expect(t.widget<Text>(find.byKey(const Key('rulesIntro'))).data, isNot(contains('both')));
    expect(find.textContaining('this phone'), findsWidgets);
  });

  testWidgets('an age locked on her device wins over the server too', (WidgetTester t) async {
    final LocalServices before = LocalServices.current, device = _device();
    LocalServices.install(device);
    addTearDown(() => LocalServices.install(before));
    final ProfileCacheRepository profile = ProfileCacheRepository(device.area('profile', ownerId: 'ivy'));
    await t.runAsync(() => profile.lockAge(5));
    await t.pumpWidget(MaterialApp(
        home: LiveChildHomeScreen(
            baseUrl: 'http://api.test', childId: 'ivy',
            httpClient: MockClient((http.Request r) async => switch (r.url.path) {
                  '/v1/auth/dev-login' => http.Response(jsonEncode(<String, Object?>{'token': 'tok'}), 200),
                  '/v1/me' => http.Response(jsonEncode(<String, Object?>{'displayName': 'Ivy', 'yearsOld': 12}), 200),
                  final String p when p.endsWith('/now') => http.Response(
                      jsonEncode(<String, Object?>{'childLocalTime': '4:15 PM', 'zoneAbbr': 'EDT', 'zone': 'America/New_York'}), 200),
                  _ => http.Response('{}', 404),
                }))));
    for (int i = 0; i < 20 && find.byType(ChildHome).evaluate().isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 20));
    }
    expect(t.widget<ChildHome>(find.byType(ChildHome)).childAge, 5);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 30));
  });

  testWidgets('a suite switched on its own page shows as switched when the list is back', (WidgetTester t) async {
    await phone(t, w: 700, h: 3600);
    final RhythmVoiceService rv = freshService();
    final CompassService c = CompassService(childId: 'ivy', repo: MemoryCompassRepository(), access: MemoryAccessRepository(),
        ports: suitePortsFor(rhythmVoice: rv, village: freshVillage(), growingCare: GrowingCareStores.memory(), principal: guardian));
    await t.pumpWidget(app(HerSuitesScreen(childName: 'Ivy', service: c, principal: guardian, open: (String k) async {
      await rv.setVoiceSuite(guardian, true);
    })));
    await t.pumpAndSettle();
    Finder off() => find.descendant(of: find.byKey(const Key('suiteChip_voice')), matching: find.text('Off'));
    expect(off(), findsOneWidget);
    await t.tap(find.byKey(const Key('suiteOpen_voice')));
    await t.pumpAndSettle();
    expect(off(), findsNothing);
  });

  test('the pixel style follows her own age, not the store\'s', () async {
    final MemoryColourStore s = MemoryColourStore(ageYears: 7);
    expect((await s.saveArt(<String, dynamic>{'artStyle': 'pixel', 'allowedStyles': <String>['pixel']})).ok, isFalse);
    expect((await s.saveArt(<String, dynamic>{'artStyle': 'pixel', 'allowedStyles': <String>['pixel']}, ageYears: 9)).ok, isTrue);
  });

  test('two quick changes to her voice settings are both kept', () async {
    final RhythmVoiceService s = freshService();
    await Future.wait(<Future<Object?>>[
      s.putWorryPicture(ivy, 'worry-dark'),
      s.putWorryPicture(ivy, 'worry-dark'),
    ]);
    expect(await s.myWorries(ivy), hasLength(2));
  });

  testWidgets('a heads-up line reaches a screen that was already up when her profile was read', (WidgetTester t) async {
    final RhythmVoiceService s = freshService();
    await s.saveSensory(guardian, const SensoryProfile(headsUp: <String>{'loud'}));
    List<String> seen = const <String>[];
    await t.pumpWidget(MaterialApp(
        home: SensoryScope(service: s, child: Builder(builder: (BuildContext c) {
          seen = SensoryScope.of(c).headsUp;
          return const SizedBox();
        }))));
    await t.pumpAndSettle();
    expect(seen, hasLength(1));
  });

  testWidgets('a screen reader can choose a drawing style', (WidgetTester t) async {
    await phone(t, w: 700, h: 3600);
    final MemoryColourStore s = MemoryColourStore();
    await t.pumpWidget(app(HerColourGuardianScreen(childName: 'Ivy', childAge: 6, store: s)));
    await t.pumpAndSettle();
    final Finder thumbs = find.byWidgetPredicate((Widget w) =>
        w is Semantics && (w.properties.label?.endsWith(' style') ?? false) && w.properties.selected == false);
    expect(t.getSemantics(thumbs.first).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
  });

  testWidgets('a framing nothing reads yet is not offered', (WidgetTester t) async {
    await phone(t, w: 500, h: 3600);
    await t.pumpWidget(app(LearnSettingsScreen(principal: const LearnPrincipal('guardian', 'g1'), store: MemoryLearnStore())));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('framingValues')), findsNothing);
  });

  testWidgets('a long journal page is shown whole', (WidgetTester t) async {
    await phone(t, w: 600, h: 3000);
    final String page = List<String>.filled(12, 'A line of what I wrote.').join('\n');
    final JournalRepository journal = JournalRepository(_device().area('journal'));
    await t.runAsync(() => journal.add(JournalEntry(id: 'j1', childId: 'ivy', body: page, createdAt: DateTime(2026))));
    await t.pumpWidget(app(TeenJournalScreen(childName: 'Ivy', childId: 'ivy', repository: journal)));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pumpAndSettle();
    final Text shown = t.widget<Text>(find.text(page));
    expect(shown.maxLines, isNull);
  });

  testWidgets('a worry that did not go in stays in her hands', (WidgetTester t) async {
    await phone(t, w: 500, h: 1400);
    final _FullDisk disk = _FullDisk();
    final RhythmVoiceService s = RhythmVoiceService(childId: 'ivy', rhythm: MemoryRhythmRepository(), place: MemoryNewPlaceRepository(),
        voice: MemoryVoiceRepository(), feelings: MemoryFeelingsRepository(), worries: disk);
    await t.pumpWidget(app(WorryBoxScreen(service: s)));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('worryPick')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('worryPic_worry-dark')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('worryKeep')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('worryMessage')), findsOneWidget);
    disk.failing = false;
    await t.tap(find.byKey(const Key('worryKeep')));
    await t.pumpAndSettle();
    expect((await s.myWorries(ivy)).single.picture, 'worry-dark');
  });

  testWidgets('something added before her saved list was read joins it instead of replacing it', (WidgetTester t) async {
    await phone(t, w: 500, h: 2000);
    final Completer<void> gate = Completer<void>();
    final LocalNamespace ns = _device().area('lists');
    await t.runAsync(() => WantsNeedsRepository(ns).save('wants', <({String text, bool done})>[(text: 'Kite', done: false)]));
    await t.pumpWidget(app(WantsNeedsScreen(repository: _SlowLists(ns, gate), seedDemoItems: false)));
    await t.pump();
    await t.enterText(find.byType(TextField).first, 'Bike');
    await t.tap(find.widgetWithText(FilledButton, 'Add').first);
    await t.pump();
    await t.runAsync(() async {
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await t.pumpAndSettle();
    expect(find.text('Kite'), findsOneWidget);
    expect(find.text('Bike'), findsOneWidget);
    final List<({String text, bool done})>? kept = await t.runAsync(() async => (await WantsNeedsRepository(ns).load('wants'))!);
    expect(<String>[for (final ({String text, bool done}) i in kept!) i.text], <String>['Kite', 'Bike']);
  });

  testWidgets('a message that arrives while the app is away starts when she is back, not before', (WidgetTester t) async {
    final _Port port = _Port();
    final Completer<LocalMedia> file = Completer<LocalMedia>();
    await t.pumpWidget(MaterialApp(
        home: MessagePlayerScreen(
            line: 'Mommy sent a video', payloadKind: 'video_msg',
            loadTicket: () async => MediaTicket(Uri.parse('https://olive.example.test/media/x'), 'video_msg'),
            fetchMedia: (Uri _) => file.future, onOpened: () async {}, playbackFactory: () => port)));
    await t.pump();
    for (final AppLifecycleState s in <AppLifecycleState>[AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    file.complete(LocalMedia('/nowhere/file', () async {}));
    await t.pump();
    await t.pump();
    expect(port.plays, 0);
    for (final AppLifecycleState s in <AppLifecycleState>[AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    await t.pump();
    await t.pump();
    expect(port.plays, 1);
  });

  testWidgets('a download that comes in after the wait was given up is thrown away', (WidgetTester t) async {
    final Completer<LocalMedia> file = Completer<LocalMedia>();
    bool gone = false;
    await t.pumpWidget(MaterialApp(
        home: MessagePlayerScreen(
            line: 'Mommy sent a video', payloadKind: 'video_msg', resolveTimeout: const Duration(seconds: 2),
            loadTicket: () async => MediaTicket(Uri.parse('https://olive.example.test/media/x'), 'video_msg'),
            fetchMedia: (Uri _) => file.future, onOpened: () async {}, playbackFactory: _Port.new)));
    await t.pump();
    await t.pump(const Duration(minutes: 10));
    file.complete(LocalMedia('/nowhere/file', () async => gone = true));
    await t.pump();
    await t.pump();
    expect(gone, isTrue);
  });

  testWidgets('extra time allowed after midnight is for the new day', (WidgetTester t) async {
    await phone(t, w: 500, h: 4000);
    DateTime now = DateTime(2026, 11, 7, 23, 59);
    final MemoryDayUseRepository usage = MemoryDayUseRepository(DayUse(day: localDayKey(now), seconds: 60));
    await t.pumpWidget(MaterialApp(home: PlayWindowScreen(childName: 'Ivy', store: MemoryColourStore(now: () => now),
        plan: MemoryHomePlanRepository(const HomePlan(dailyHours: 1)), usage: usage, clock: () => now)));
    await t.pumpAndSettle();
    now = DateTime(2026, 11, 8, 0, 2);
    await t.tap(find.byKey(const Key('dailyAllowMoreHere')));
    await t.pumpAndSettle();
    expect((await usage.load('2026-11-08')).bonusMinutes, greaterThan(0));
  });

  testWidgets('her day shows what she just put in her calendar on another screen', (WidgetTester t) async {
    await phone(t, w: 600, h: 1600);
    final LocalNamespace ns = _device().area('teen');
    final DateTime now = DateTime(2026, 11, 9, 9);
    await t.pumpWidget(app(Scaffold(body: SingleChildScrollView(child: TeenToday(age: 15, now: now, repository: TeenRepository(ns))))));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pumpAndSettle();
    expect(find.textContaining('Drums'), findsNothing);
    await t.runAsync(() async {
      await TeenRepository(ns).addEvent(const TeenEvent(id: 'e', year: 2026, month: 11, day: 9, title: 'Drums'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await t.pumpAndSettle();
    expect(find.textContaining('Drums'), findsWidgets);
  });

  group('controls', () {
    test('a control that is off does not wear the colour of one that works', () {
      final ThemeData d = buildThemeData(defaultAppTheme);
      const Set<WidgetState> off = <WidgetState>{WidgetState.disabled, WidgetState.selected};
      expect(d.switchTheme.trackColor!.resolve(off), isNull);
      expect(d.checkboxTheme.fillColor!.resolve(off), isNull);
      expect(d.radioTheme.fillColor!.resolve(off), isNull);
      expect(d.filledButtonTheme.style!.side!.resolve(<WidgetState>{WidgetState.focused})!.strokeAlign, greaterThan(1),
          reason: 'the ring stands clear of the button');
    });

    testWidgets('a field takes a new controller and a new focus node from its parent', (WidgetTester t) async {
      final TextEditingController a = TextEditingController(text: 'one'), b = TextEditingController(text: 'two');
      final FocusNode n = FocusNode();
      Widget at(TextEditingController? c, FocusNode? f) =>
          MaterialApp(home: Scaffold(body: OliveFormField(label: 'Name', controller: c, focusNode: f)));
      await t.pumpWidget(at(a, null));
      await t.pumpWidget(at(b, n));
      expect(find.text('two'), findsOneWidget);
      n.requestFocus();
      await t.pump();
      expect(n.hasFocus, isTrue);
      await t.pumpWidget(at(null, null));
      expect(find.text('two'), findsOneWidget);
      a.dispose();
      b.dispose();
      n.dispose();
      await t.pumpWidget(const SizedBox());
      expect(t.takeException(), isNull);
    });

    testWidgets('a sheet opened from her screen keeps her target sizes and text size', (WidgetTester t) async {
      OliveAudience? seen;
      double? scale;
      await t.pumpWidget(MaterialApp(
          home: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
              child: OliveAudienceScope(
                  audience: OliveAudience.child,
                  child: Builder(
                      builder: (BuildContext c) => TextButton(
                          onPressed: () => OliveBottomSheet.show<void>(c, title: 'x', builder: (BuildContext s) {
                                seen = OliveAudienceScope.of(s);
                                scale = MediaQuery.textScalerOf(s).scale(10);
                                return const SizedBox();
                              }),
                          child: const Text('open')))))));
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      expect(seen, OliveAudience.child);
      expect(scale, 15);
    });

    testWidgets('the video scrubber moves with the arrow keys', (WidgetTester t) async {
      final List<double> to = <double>[];
      await t.pumpWidget(MaterialApp(home: Scaffold(body: PlayerChrome(progress: 0.5, onSeek: to.add))));
      for (int i = 0; i < 8 && to.isEmpty; i++) {
        await t.sendKeyEvent(LogicalKeyboardKey.tab);
        await t.pump();
        await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await t.pump();
      }
      expect(to, isNotEmpty);
      expect(to.first, greaterThan(0.5));
    });
  });
}
