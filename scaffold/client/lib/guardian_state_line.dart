// OLIVE BRANCH — the one sentence under the guardian home's hero (the
// prototype's stateLine). No longer UNVERIFIED — verified by CI
// (client/test/guardian_hub_parity_test.dart). MASTERFILE §8.2.
//
// A pure function. When a caller has a real sentence about her ("Ivy is just home
// from school") that wins. Otherwise the home falls back to one honest line, in the
// prototype's priority: the tablet is not connected, else we are offline, else the
// part of her day, else (the server names no part in reachable time) that none is marked. It never invents a mood, a place or a status it was not given
// (P3, and the "never fake success" rule): with nothing known it says what it does
// not know.
import 'calendar_day_logic.dart' show dayPartLabel;

/// [sentence] is a caller-supplied sentence, if any. [connected] is whether this
/// home has a live family behind it; [dayPart] is `/now`'s day-part kind, null when
/// it named none (she is in ordinary, reachable time, or it was never read). [offline] is
/// said only by a caller that KNOWS its last read failed: a missing day part is not an outage.
String guardianStateLine({
  required String childName,
  String? sentence,
  required bool connected,
  String? dayPart,
  bool offline = false,
}) {
  final String? given = sentence?.trim();
  if (given != null && given.isNotEmpty) return given;
  if (!connected) {
    return '$childName’s tablet isn’t connected yet. What you set up here stays on this phone.';
  }
  if (offline) {
    return 'You are offline, so $childName’s time is not showing. It will when you reconnect.';
  }
  if (dayPart == null || dayPart.isEmpty) {
    return 'That is $childName’s own time. Her day has nothing marked for right now.';
  }
  return 'It is ${dayPartLabel(dayPart).toLowerCase()} for $childName.';
}
