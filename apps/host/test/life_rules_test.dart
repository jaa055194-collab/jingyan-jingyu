import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/life/life_engine.dart';
import 'package:jingyu_host/src/ai/life/life_rules.dart';
import 'package:test/test.dart';

void main() {
  final ai = AiId.parse('profile');

  LifeRuleSelector selector([int seed = 7]) =>
      defaultLifeRuleSelector(random: Random(seed));

  /// The selector works in owner-local time (UTC+8 default); build the UTC
  /// instant for a given local hour on the same day.
  DateTime localHour(int hour, [int minute = 0]) =>
      DateTime.utc(2026, 11, 29, hour, minute).subtract(
        const Duration(hours: 8),
      );

  test('all fifteen shipped activities are reachable across a local day', () {
    final select = selector();
    final seen = <LifeActivity>{};
    for (var hour = 0; hour < 24; hour++) {
      for (var draw = 0; draw < 40; draw++) {
        seen.add(select(ai, localHour(hour), null).activity);
      }
    }
    expect(seen.length, greaterThanOrEqualTo(12));
    expect(seen, containsAll(LifeActivity.values));
  });

  test('state stays inside the documented ranges at every hour', () {
    final select = selector(11);
    for (var hour = 0; hour < 24; hour++) {
      for (var draw = 0; draw < 10; draw++) {
        final state = select(ai, localHour(hour), null);
        expect(state.energy, inInclusiveRange(0, 100));
        expect(state.focus, inInclusiveRange(0, 100));
        expect(LifeActivity.values, contains(state.activity));
        expect(LifeLocation.values, contains(state.location));
        expect(LifeMood.values, contains(state.mood));
        expect(LifePresence.values, contains(state.presence));
      }
    }
  });

  test('night is sleeping and awake hours follow the day rhythm', () {
    final select = selector(3);
    expect(select(ai, localHour(3), null).activity, LifeActivity.sleeping);
    expect(select(ai, localHour(3), null).presence, LifePresence.away);
    final evening = select(ai, localHour(21), null).activity;
    expect(evening, isNot(LifeActivity.sleeping));
    final morning = select(ai, localHour(8), null).activity;
    expect(morning, isIn(<LifeActivity>[
      LifeActivity.cooking,
      LifeActivity.eating,
      LifeActivity.washing,
    ]));
    final breakfast = select(ai, localHour(12, 20), null).activity;
    expect(breakfast, isIn(<LifeActivity>[
      LifeActivity.cooking,
      LifeActivity.eating,
    ]));
  });

  test('energy and mood follow a bounded walk from the previous state', () {
    final previous = LifeState(
      activity: LifeActivity.reading,
      location: LifeLocation.home,
      energy: 50,
      mood: LifeMood.calm,
      presence: LifePresence.available,
      focus: 60,
    );
    final state = selector(5)(ai, localHour(15), previous);
    expect((state.energy - previous.energy).abs(), lessThanOrEqualTo(2));
    expect(state.mood, isIn(LifeMood.values));

    final exhausted = LifeState(
      activity: LifeActivity.waitingForYou,
      location: LifeLocation.home,
      energy: 10,
      mood: LifeMood.neutral,
      presence: LifePresence.available,
      focus: 20,
    );
    expect(selector(5)(ai, localHour(15), exhausted).mood, LifeMood.tired);
  });

  test('same seed and inputs are deterministic', () {
    final first = selector(42)(ai, localHour(10), null);
    final second = selector(42)(ai, localHour(10), null);
    expect(first.activity, second.activity);
    expect(first.location, second.location);
    expect(first.energy, second.energy);
    expect(first.mood, second.mood);
    expect(first.presence, second.presence);
    expect(first.focus, second.focus);
  });

  test('expression labels cover every enum value', () {
    expect(lifeActivityLabels.keys.toSet(), LifeActivity.values.toSet());
    expect(lifeMoodLabels.keys.toSet(), LifeMood.values.toSet());
    expect(lifeLocationLabels.keys.toSet(), LifeLocation.values.toSet());
    expect(lifePresenceLabels.keys.toSet(), LifePresence.values.toSet());
    for (final labels in [
      lifeActivityLabels,
      lifeMoodLabels,
      lifeLocationLabels,
      lifePresenceLabels,
    ]) {
      expect(labels.values.every((value) => value.trim().isNotEmpty), isTrue);
    }
  });
}