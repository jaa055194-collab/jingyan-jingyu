import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import 'life_engine.dart';

/// Default rule selector for the production 60s life heartbeat (FR-42).
///
/// Pure Dart: no IO, no model, no randomness beyond the injected [Random]. The
/// selector maps the local time of day to one of the 15-activity library, keeps
/// energy/focus inside 0-100 as a bounded random walk and picks presence from
/// the activity. LLM value nodes (morning planning, diary, proactive sharing)
/// are separate follow-up slices; this selector itself never creates narrative.
///
/// [utcOffset] models the owner's local clock for the day rhythm. The product
/// default is UTC+8 because the client serves Asia/Shanghai first; per-owner
/// timezone plumbing is a separate follow-up. The injected [Random] keeps tests
/// deterministic.
LifeRuleSelector defaultLifeRuleSelector({
  required Random random,
  Duration utcOffset = const Duration(hours: 8),
}) {
  return (AiId ai, DateTime now, LifeState? previous) {
    final local = now.toUtc().add(utcOffset);
    final hour = local.hour;
    final activity = _activityFor(hour, random);
    final location = _locationFor(hour, activity, random);
    final presence = _presenceFor(activity);
    final focus = _focusFor(activity, random);
    final baseEnergy = previous?.energy ?? 70;
    final energy = _walk(baseEnergy, random, low: 5, high: 95, step: 2);
    final mood = _moodFor(activity, energy, previous, random);
    return LifeState(
      activity: activity,
      location: location,
      energy: energy,
      mood: mood,
      presence: presence,
      focus: focus,
    );
  };
}

/// Picks one activity for a local hour, biased towards the day rhythm.
LifeActivity _activityFor(int hour, Random random) {
  final List<LifeActivity> candidates;
  if (hour < 6) {
    candidates = [LifeActivity.sleeping];
  } else if (hour < 7) {
    candidates = [LifeActivity.sleeping, LifeActivity.waking];
  } else if (hour < 8) {
    candidates = [LifeActivity.waking, LifeActivity.washing];
  } else if (hour < 9) {
    candidates = [
      LifeActivity.cooking,
      LifeActivity.eating,
      LifeActivity.washing,
    ];
  } else if (hour < 12) {
    candidates = [
      LifeActivity.reading,
      LifeActivity.writing,
      LifeActivity.wateringPlants,
      LifeActivity.tidying,
      LifeActivity.waitingForYou,
    ];
  } else if (hour < 13) {
    candidates = [LifeActivity.cooking, LifeActivity.eating];
  } else if (hour < 14) {
    candidates = [
      LifeActivity.daydreaming,
      LifeActivity.lookingOutside,
      LifeActivity.listeningToMusic,
    ];
  } else if (hour < 18) {
    candidates = [
      LifeActivity.reading,
      LifeActivity.writing,
      LifeActivity.listeningToMusic,
      LifeActivity.tidying,
      LifeActivity.wateringPlants,
    ];
  } else if (hour < 19) {
    candidates = [LifeActivity.cooking, LifeActivity.eating];
  } else if (hour < 22) {
    candidates = [
      LifeActivity.listeningToMusic,
      LifeActivity.reading,
      LifeActivity.writing,
      LifeActivity.waitingForYou,
      LifeActivity.daydreaming,
    ];
  } else if (hour < 23) {
    candidates = [LifeActivity.bathing, LifeActivity.washing];
  } else {
    candidates = [
      LifeActivity.writingDiary,
      LifeActivity.reading,
      LifeActivity.sleeping,
    ];
  }
  return candidates[random.nextInt(candidates.length)];
}

LifeLocation _locationFor(int hour, LifeActivity activity, Random random) {
  // Night and washing/sleeping stay home; a fraction of daytime is spent
  // outside, matching the 别墅/街区/好友家 locations in FR-42.
  if (hour < 7 || hour >= 22 || activity == LifeActivity.sleeping) {
    return LifeLocation.home;
  }
  if (random.nextInt(10) < 7) return LifeLocation.home;
  return random.nextBool() ? LifeLocation.neighborhood : LifeLocation.villa;
}

LifePresence _presenceFor(LifeActivity activity) => switch (activity) {
  LifeActivity.sleeping => LifePresence.away,
  LifeActivity.writing ||
  LifeActivity.reading ||
  LifeActivity.writingDiary ||
  LifeActivity.washing => LifePresence.busy,
  LifeActivity.waitingForYou => LifePresence.available,
  _ => LifePresence.available,
};

int _focusFor(LifeActivity activity, Random random) {
  final base = switch (activity) {
    LifeActivity.sleeping => 0,
    LifeActivity.waking => 20,
    LifeActivity.washing ||
    LifeActivity.cooking ||
    LifeActivity.eating => 35,
    LifeActivity.daydreaming ||
    LifeActivity.lookingOutside ||
    LifeActivity.listeningToMusic => 55,
    LifeActivity.waitingForYou => 45,
    _ => 75,
  };
  return (base + random.nextInt(11)).clamp(0, 100);
}

int _walk(int value, Random random, {required int low, required int high, required int step}) {
  final delta = random.nextInt(step * 2 + 1) - step;
  return (value + delta).clamp(low, high);
}

LifeMood _moodFor(
  LifeActivity activity,
  int energy,
  LifeState? previous,
  Random random,
) {
  if (energy <= 20) return LifeMood.tired;
  if (activity == LifeActivity.sleeping) return LifeMood.calm;
  // Keep the previous mood most of the time so expression surfaces do not
  // flicker; occasionally move towards the activity's natural tone.
  if (previous != null && random.nextInt(10) < 6) return previous.mood;
  final options = switch (activity) {
    LifeActivity.listeningToMusic || LifeActivity.eating => [
      LifeMood.happy,
      LifeMood.calm,
    ],
    LifeActivity.reading || LifeActivity.writing => [
      LifeMood.focused,
      LifeMood.curious,
    ],
    LifeActivity.lookingOutside || LifeActivity.daydreaming => [
      LifeMood.curious,
      LifeMood.neutral,
    ],
    LifeActivity.waitingForYou => [LifeMood.neutral, LifeMood.calm],
    LifeActivity.bathing || LifeActivity.washing => [LifeMood.calm],
    _ => [LifeMood.neutral, LifeMood.calm],
  };
  return options[random.nextInt(options.length)];
}

/// Chinese expression labels for the machine-readable enums, used by the
/// persona P2 sync and the read-only life route. These are stable product
/// strings, not model output.
const Map<LifeActivity, String> lifeActivityLabels = {
  LifeActivity.sleeping: '睡觉',
  LifeActivity.waking: '起床',
  LifeActivity.washing: '洗漱',
  LifeActivity.cooking: '做饭',
  LifeActivity.eating: '吃饭',
  LifeActivity.reading: '看书',
  LifeActivity.writing: '写字',
  LifeActivity.daydreaming: '发呆',
  LifeActivity.tidying: '整理房间',
  LifeActivity.wateringPlants: '浇花',
  LifeActivity.lookingOutside: '看窗外',
  LifeActivity.listeningToMusic: '听歌',
  LifeActivity.bathing: '洗澡',
  LifeActivity.writingDiary: '写日记',
  LifeActivity.waitingForYou: '等你消息',
};

/// Chinese expression labels for life moods.
const Map<LifeMood, String> lifeMoodLabels = {
  LifeMood.calm: '平静',
  LifeMood.happy: '开心',
  LifeMood.sad: '低落',
  LifeMood.tired: '累了',
  LifeMood.focused: '专注',
  LifeMood.curious: '好奇',
  LifeMood.neutral: '一般',
};

/// Chinese expression labels for life locations.
const Map<LifeLocation, String> lifeLocationLabels = {
  LifeLocation.home: '家里',
  LifeLocation.neighborhood: '街区',
  LifeLocation.friendsHome: '朋友家',
  LifeLocation.villa: '别墅',
};

/// Chinese expression labels for presence.
const Map<LifePresence, String> lifePresenceLabels = {
  LifePresence.available: '在线',
  LifePresence.busy: '忙碌',
  LifePresence.away: '离开',
  LifePresence.offline: '离线',
};