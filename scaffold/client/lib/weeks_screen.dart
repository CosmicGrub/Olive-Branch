// OLIVE BRANCH — child shell, weeks. No longer UNVERIFIED — verified by CI (a Flutter toolchain
// now runs for real in tools/verify.sh's automated pipeline — CHANGELOG
// v0.49.61). MASTERFILE §8.2, §8.2.5, P3. Renders MARKUP screen 'weeks':
// "Custody rhythm as she experiences it; countdowns in sleeps."
//
// Two invariants this widget tree enforces:
//   - Every date this screen touches (`CustodyNight.dateIso`, the ISO strings
//     `sleepsBetween` is computed from) is used ONLY as arithmetic input. Not
//     one of them is ever formatted to text and put in front of her — the
//     rhythm renders as sleeps and relative words ("Tonight", "in 3 sleeps"),
//     never as a calendar date. §8.2.5.
//   - This is a rhythm, not a place: it names who each night is with, never
//     where. No address, no city, no coordinates appears anywhere near a
//     night — that would smuggle location back in through a side door P3
//     was written to close.
import 'package:flutter/material.dart';
import 'calendar_day_logic.dart';
import 'form_factors.dart' as ff;
import 'grownup_labels.dart' show kNeutralHomeNames;

class CustodyNight {
  const CustodyNight({required this.dateIso, required this.withWhom, this.home});
  /// yyyy-MM-dd. Internal arithmetic input ONLY — see file header.
  final String dateIso;
  /// The name she says. For showing only: two grown-ups can both be "Mommy".
  final String withWhom;

  /// Which of her two homes (0 or 1), when it is known: what tells the nights apart when the names cannot.
  final int? home;

  bool sameHomeAs(CustodyNight o) => home != null && o.home != null ? home == o.home : withWhom == o.withWhom;
}

/// The two homes' bead colours, by [CustodyNight.home].
const List<Color> _homeColors = <Color>[Color(0xFFAD1457), Color(0xFF00838F)];

/// A simple, warm two-guardian palette. Any name present in a `CustodyNight`
/// but missing here falls back to `_fallbackBeadColor` rather than throwing —
/// a third or renamed guardian must never crash this screen.
const Map<String, Color> demoGuardianColors = <String, Color>{
  'Grown-up one': Color(0xFFAD1457),
  'Grown-up two': Color(0xFF00838F),
};

/// The same two-colour palette keyed by whatever two names a family's rhythm
/// uses (her own words for her grown-ups, via [GrownupLabels.twoNames]).
Map<String, Color> demoGuardianColorsFor(List<String> names) => <String, Color>{
      names[0]: const Color(0xFFAD1457),
      if (names[1] != names[0]) names[1]: const Color(0xFF00838F),
    };

const Color _fallbackBeadColor = Color(0xFF6D4C41);

/// Demo-only custody rhythm: a 4-nights/3-nights repeating pattern, 14 nights
/// (two full cycles) starting tonight. No live scheduling backend exists yet
/// (see api_client.dart) — this stands in for it, honestly, in one place.
///
/// [names] are the two grown-ups' names as SHE says them (default: the neutral
/// 'Grown-up one' / 'Grown-up two', never a guessed Mom and Dad).
List<CustodyNight> demoCustodyNights({DateTime? today, List<String> names = kNeutralHomeNames}) {
  final DateTime now = today ?? DateTime.now();
  final DateTime startUtc = DateTime.utc(now.year, now.month, now.day);
  const List<int> pattern = <int>[0, 0, 0, 0, 1, 1, 1];
  return <CustodyNight>[
    for (int i = 0; i < 14; i++)
      CustodyNight(
        dateIso: isoDateOnly(startUtc.add(Duration(days: i))),
        withWhom: names[pattern[i % pattern.length]],
        home: pattern[i % pattern.length],
      ),
  ];
}

String _relativeNightLabel(int sleepsFromToday) {
  if (sleepsFromToday <= 0) return 'Tonight';
  if (sleepsFromToday == 1) return 'Tomorrow night';
  return 'In $sleepsFromToday sleeps';
}

class WeeksScreen extends StatelessWidget {
  const WeeksScreen({
    super.key,
    required this.childName,
    required this.nights,
    required this.guardianColors,
  });

  final String childName;
  /// Chronological, starting with tonight. `nights.first` is treated as
  /// "who she's with right now" — see the class-level note on §8.2.5.
  final List<CustodyNight> nights;
  final Map<String, Color> guardianColors;

  /// Two homes under one name: the names' own colours cannot tell them apart, so the homes' colours do.
  bool get _sameName => nights.any((CustodyNight n) => nights.any((CustodyNight o) => n.withWhom == o.withWhom && !n.sameHomeAs(o)));

  Color _colorFor(CustodyNight n) {
    final int? h = n.home;
    if (h != null && h >= 0 && h < _homeColors.length && _sameName) return _homeColors[h];
    return guardianColors[n.withWhom] ?? _fallbackBeadColor;
  }

  /// What the colours mean, one line per home.
  List<MapEntry<String, Color>> get _legend => !_sameName
      ? guardianColors.entries.toList()
      : <MapEntry<String, Color>>[
          for (int i = 0; i < nights.length; i++)
            if (!nights.take(i).any(nights[i].sameHomeAs)) MapEntry<String, Color>(nights[i].withWhom, _colorFor(nights[i])),
        ];

  @override
  Widget build(BuildContext context) {
    if (nights.isEmpty) {
      final scheme = Theme.of(context).colorScheme;
      return Scaffold(
        appBar: AppBar(title: const Text('My weeks')),
        body: SafeArea(child: LayoutBuilder(builder: (BuildContext context, BoxConstraints constraints) {
          final double textScale = MediaQuery.textScalerOf(context).scale(1);
          final bool capWidth = ff.columnsAt(
              ff.Viewport(w: constraints.maxWidth, h: constraints.maxHeight), textScale) >= 2;
          final Widget content = Center(
            child: Padding(padding: const EdgeInsets.all(24),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.nights_stay_outlined, size: 40, color: scheme.onSurfaceVariant),
                const SizedBox(height: 12),
                Text('Nothing to show yet.',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant)),
              ])));
          return capWidth
              ? Center(
                  child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: ff.comfortableReadingWidth),
                      child: content))
              : content;
        })),
      );
    }
    final CustodyNight tonight = nights.first;
    final String currentWith = tonight.withWhom;
    final int changeIdx = nights.indexWhere((CustodyNight n) => !n.sameHomeAs(tonight));
    final int? sleepsUntilChange = changeIdx == -1
        ? null
        : sleepsBetween(nights.first.dateIso, nights[changeIdx].dateIso);

    return Scaffold(
      appBar: AppBar(title: const Text('My weeks')),
      body: SafeArea(child: LayoutBuilder(builder: (BuildContext context, BoxConstraints constraints) {
        // This is a rhythm visualization, not a list+detail screen (see file
        // header) — no second pane, ever. On a wide tablet/desktop viewport
        // the single column is only ever capped to a comfortable reading
        // width and centered; the Wrap above already reflows more beads per
        // row on its own as the available width grows. Same real
        // columnsAt() gate every other width decision in the app uses.
        final double textScale = MediaQuery.textScalerOf(context).scale(1);
        final bool capWidth = ff.columnsAt(
            ff.Viewport(w: constraints.maxWidth, h: constraints.maxHeight), textScale) >= 2;
        final Widget content = ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            Text("$childName's weeks", style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 12),
            _RhythmHeader(
              currentWith: currentWith,
              currentColor: _colorFor(tonight),
              nextWith: changeIdx == -1 ? null : nights[changeIdx].withWhom,
              nextColor: changeIdx == -1 ? null : _colorFor(nights[changeIdx]),
              sleeps: sleepsUntilChange,
            ),
            const SizedBox(height: 24),
            Text('Every circle is one sleep. Today is the bright one.',
              style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
            const SizedBox(height: 12),
            Wrap(spacing: 10, runSpacing: 14, children: <Widget>[
              for (int i = 0; i < nights.length; i++)
                _NightBead(
                  night: nights[i],
                  color: _colorFor(nights[i]),
                  isToday: i == 0,
                  relativeLabel: _relativeNightLabel(
                    sleepsBetween(nights.first.dateIso, nights[i].dateIso)),
                ),
            ]),
            const SizedBox(height: 24),
            Wrap(spacing: 16, runSpacing: 8, children: <Widget>[
              for (final MapEntry<String, Color> e in _legend)
                _LegendChip(name: e.key, color: e.value),
            ]),
          ],
        );
        return capWidth
            ? Center(
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: ff.comfortableReadingWidth),
                    child: content))
            : content;
      })),
    );
  }
}

class _RhythmHeader extends StatelessWidget {
  const _RhythmHeader({
    required this.currentWith,
    required this.currentColor,
    required this.nextWith,
    required this.nextColor,
    required this.sleeps,
  });
  final String currentWith;
  final Color currentColor;
  final String? nextWith;
  final Color? nextColor;
  final int? sleeps;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const Key('rhythmHeaderCard'),
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        // Real dark-mode bug, found by review: lerping toward a literal
        // Colors.white left this card pale/near-white regardless of theme
        // brightness, while the text on it (below) uses the theme's own
        // default (light-colored in dark mode) — light text on a near-
        // white card. Lerping toward scheme.surface instead keeps light
        // mode looking exactly as before (surface is already near-white
        // there) while producing a dark-toned card in dark mode, where
        // theme-default light text has real contrast again.
        color: Color.lerp(currentColor, scheme.surface, 0.85),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: currentColor, width: 2),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: <Widget>[
        Row(children: <Widget>[
          CircleAvatar(radius: 8, backgroundColor: currentColor),
          const SizedBox(width: 8),
          Expanded(child: Text("You're with $currentWith right now",
            style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700))),
        ]),
        if (sleeps != null && nextWith != null) ...<Widget>[
          const SizedBox(height: 12),
          // The sleeps numeral is a documented hero-number exception (§8.2.5)
          // — hand-set large/bold, not a themed text role. See child_home.dart's
          // _Sleeps for the same discipline applied to the same kind of number.
          Row(crossAxisAlignment: CrossAxisAlignment.center, children: <Widget>[
            Text('$sleeps', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: nextColor)),
            const SizedBox(width: 8),
            Expanded(child: Text(
              sleeps == 1
                ? 'sleep until you\'re with $nextWith'
                : 'sleeps until you\'re with $nextWith',
              style: Theme.of(context).textTheme.bodyMedium)),
          ]),
        ] else
          Padding(padding: const EdgeInsets.only(top: 12),
            child: Text('No change coming up in the nights shown here.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant))),
      ]),
    );
  }
}

class _NightBead extends StatelessWidget {
  const _NightBead({
    required this.night,
    required this.color,
    required this.isToday,
    required this.relativeLabel,
  });
  final CustodyNight night;
  final Color color;
  final bool isToday;
  final String relativeLabel;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: '$relativeLabel · with ${night.withWhom}',
    triggerMode: TooltipTriggerMode.tap,
    child: Container(
      width: 48,
      height: 48,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color,
        border: isToday ? Border.all(color: Colors.white, width: 3) : null,
        // Soft, tinted toward the bead's own guardian colour rather than a
        // flat black shadow — the highlight should read as a glow, not a drop
        // shadow. See journal etc.'s Finding #5 sibling fix in my_day.dart.
        boxShadow: isToday
          ? <BoxShadow>[BoxShadow(color: color.withAlpha(90), blurRadius: 8, spreadRadius: 1)]
          : null,
      ),
      child: const Text('🌙', style: TextStyle(fontSize: 18)),
    ),
  );
}

class _LegendChip extends StatelessWidget {
  const _LegendChip({required this.name, required this.color});
  final String name;
  final Color color;
  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: <Widget>[
    CircleAvatar(radius: 6, backgroundColor: color),
    const SizedBox(width: 8),
    // Flexible, not a bare Text: `guardianColors` is caller-supplied (see
    // WeeksScreen's constructor) and a real family's guardian label ("Step-mum
    // Jennifer", say) is not bounded the way the demo's "Mom"/"Dad" are. On
    // the Fold5 cover width (344px) an unprotected Text here overflows this
    // Row — found by actually rendering at that width, not by inspection.
    Flexible(child: Text(name, overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.bodySmall)),
  ]);
}
