import 'dart:convert';

import 'life_engine.dart';

/// One validated segment of the daily life plan.
///
/// [start] and [end] are minutes of the local civil day (`0..1440`). Values are
/// stored as machine-readable enums only; narrative is limited to [note].
final class LifePlanItem {
  const LifePlanItem({
    required this.id,
    required this.start,
    required this.end,
    required this.activity,
    required this.place,
    this.note = '',
  });

  final String id;
  final int start;
  final int end;
  final LifeActivity activity;
  final LifeLocation place;
  final String note;

  bool covers(int minuteOfDay) => minuteOfDay >= start && minuteOfDay < end;

  Map<String, Object?> toJson() => <String, Object?>{
    'start': lifeMinuteLabel(start),
    'end': lifeMinuteLabel(end),
    'activity': activity.name,
    'place': place.name,
    'note': note,
  };

  Map<String, Object?> toStorageJson() => <String, Object?>{
    'id': id,
    'start': start,
    'end': end,
    'activity': activity.name,
    'place': place.name,
    'note': note,
  };
}

/// A long-running hobby and its progress after today's planned advance.
final class LifePlanHobby {
  const LifePlanHobby({
    required this.name,
    required this.unit,
    required this.progress,
    required this.todayProgress,
  });

  final String name;
  final String unit;
  final int progress;
  final int todayProgress;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'unit': unit,
    'progress': progress,
  };
}

/// The durable daily plan snapshot used internally and by the read routes.
final class LifePlan {
  LifePlan({
    required this.day,
    required this.generatedAt,
    required this.revision,
    required this.generatedBy,
    required List<LifePlanItem> items,
    required List<String> smallThings,
    required List<LifePlanHobby> hobbies,
  }) : items = List<LifePlanItem>.unmodifiable(items),
       smallThings = List<String>.unmodifiable(smallThings),
       hobbies = List<LifePlanHobby>.unmodifiable(hobbies);

  final String day;
  final DateTime generatedAt;
  final int revision;

  /// `model` when the chat binding produced the segments; `rule` when the pure
  /// rule engine fell back (model failure, budget exhaustion or invalid output).
  final String generatedBy;
  final List<LifePlanItem> items;
  final List<String> smallThings;
  final List<LifePlanHobby> hobbies;

  LifePlanItem? itemAt(int minuteOfDay) {
    for (final item in items) {
      if (item.covers(minuteOfDay)) return item;
    }
    return null;
  }

  LifePlanItem? itemById(String id) {
    for (final item in items) {
      if (item.id == id) return item;
    }
    return null;
  }

  Map<String, Object?> toJson({
    List<Map<String, Object?>> followups = const [],
  }) => <String, Object?>{
    'day': day,
    'generatedAt': generatedAt.toUtc().toIso8601String(),
    'items': [for (final item in items) item.toJson()],
    'smallThings': smallThings,
    'hobbies': [for (final hobby in hobbies) hobby.toJson()],
    'followups': followups,
  };

  Map<String, Object?> toStorageJson() => <String, Object?>{
    'day': day,
    'generatedAt': generatedAt.toUtc().toIso8601String(),
    'revision': revision,
    'generatedBy': generatedBy,
    'items': [for (final item in items) item.toStorageJson()],
    'smallThings': smallThings,
    'hobbies': [
      for (final hobby in hobbies)
        <String, Object?>{
          'name': hobby.name,
          'unit': hobby.unit,
          'progress': hobby.progress,
          'todayProgress': hobby.todayProgress,
        },
    ],
  };

  static LifePlan? fromStorageJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    try {
      final day = raw['day'];
      final generatedAt = raw['generatedAt'];
      final revision = raw['revision'];
      final generatedBy = raw['generatedBy'];
      if (day is! String ||
          generatedAt is! String ||
          revision is! int ||
          generatedBy is! String) {
        return null;
      }
      final items = <LifePlanItem>[];
      for (final entry in (raw['items'] as List? ?? const [])) {
        if (entry is! Map<String, dynamic>) return null;
        final id = entry['id'];
        final start = entry['start'];
        final end = entry['end'];
        final activity = entry['activity'];
        final place = entry['place'];
        final note = entry['note'] ?? '';
        if (id is! String ||
            start is! int ||
            end is! int ||
            activity is! String ||
            place is! String ||
            note is! String) {
          return null;
        }
        items.add(
          LifePlanItem(
            id: id,
            start: start,
            end: end,
            activity: LifeActivity.values.byName(activity),
            place: LifeLocation.values.byName(place),
            note: note,
          ),
        );
      }
      final smallThings = <String>[
        for (final value in (raw['smallThings'] as List? ?? const []))
          if (value is String) value,
      ];
      final hobbies = <LifePlanHobby>[];
      for (final entry in (raw['hobbies'] as List? ?? const [])) {
        if (entry is! Map<String, dynamic>) return null;
        final name = entry['name'];
        final unit = entry['unit'];
        final progress = entry['progress'];
        final todayProgress = entry['todayProgress'];
        if (name is! String ||
            unit is! String ||
            progress is! int ||
            todayProgress is! int) {
          return null;
        }
        hobbies.add(
          LifePlanHobby(
            name: name,
            unit: unit,
            progress: progress,
            todayProgress: todayProgress,
          ),
        );
      }
      return LifePlan(
        day: day,
        generatedAt: DateTime.parse(generatedAt),
        revision: revision,
        generatedBy: generatedBy,
        items: items,
        smallThings: smallThings,
        hobbies: hobbies,
      );
    } catch (_) {
      return null;
    }
  }
}

/// A follow-up about the owner ("考试之后问一句结果").
final class LifeFollowup {
  const LifeFollowup({
    required this.id,
    required this.what,
    required this.dueAt,
    required this.createdAt,
    this.askedAt,
  });

  final String id;
  final String what;
  final DateTime dueAt;
  final DateTime createdAt;
  final DateTime? askedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'what': what,
    'dueAt': dueAt.toUtc().toIso8601String(),
    if (askedAt != null) 'askedAt': askedAt!.toUtc().toIso8601String(),
  };
}

/// Formats minutes of day as `HH:mm` (1440 becomes `24:00`).
String lifeMinuteLabel(int minute) {
  final clamped = minute.clamp(0, 1440);
  final hour = clamped ~/ 60;
  final rest = clamped % 60;
  return '${hour.toString().padLeft(2, '0')}:${rest.toString().padLeft(2, '0')}';
}

/// Parses a model-provided `HH:mm` or integer minute-of-day value.
int? lifeParseMinute(Object? raw) {
  if (raw is int) return raw >= 0 && raw <= 1440 ? raw : null;
  if (raw is! String) return null;
  final value = raw.trim();
  final match = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(value);
  if (match == null) return null;
  final hour = int.parse(match.group(1)!);
  final minute = int.parse(match.group(2)!);
  if (hour == 24 && minute == 0) return 1440;
  if (hour < 0 || hour > 23 || minute > 59) return null;
  return hour * 60 + minute;
}

/// Decodes the model's JSON object from a code fence or plain text.
Map<String, dynamic>? lifeDecodeModelJson(String text) {
  var value = text.trim();
  if (value.startsWith('```')) {
    final first = value.indexOf('\n');
    final last = value.lastIndexOf('```');
    if (first >= 0 && last > first) value = value.substring(first + 1, last);
  }
  final start = value.indexOf('{');
  final end = value.lastIndexOf('}');
  if (start < 0 || end <= start) return null;
  try {
    final decoded = jsonDecode(value.substring(start, end + 1));
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  }
}

/// Validates model-provided plan segments. Invalid segments are dropped, never
/// repaired: activity/place must be one of the existing `life_rules` values.
List<LifePlanItem> lifeParsePlanItems(
  Object? raw, {
  required String day,
  required int fromMinute,
}) {
  if (raw is! List) return const [];
  final result = <LifePlanItem>[];
  var index = 0;
  for (final entry in raw.take(24)) {
    if (entry is! Map) continue;
    final start = lifeParseMinute(entry['start']);
    final end = lifeParseMinute(entry['end']);
    final activityRaw = entry['activity'];
    final placeRaw = entry['place'];
    if (start == null ||
        end == null ||
        end <= start ||
        end > 1440 ||
        start < fromMinute ||
        activityRaw is! String ||
        placeRaw is! String) {
      continue;
    }
    final LifeActivity activity;
    final LifeLocation place;
    try {
      activity = LifeActivity.values.byName(activityRaw);
      place = LifeLocation.values.byName(placeRaw);
    } catch (_) {
      continue;
    }
    final noteRaw = entry['note'];
    final note = noteRaw is String ? noteRaw.trim() : '';
    result.add(
      LifePlanItem(
        id: lifeActivityId(day, index++, activity),
        start: start,
        end: end,
        activity: activity,
        place: place,
        note: note.length > 120 ? note.substring(0, 120) : note,
      ),
    );
  }
  result.sort((a, b) => a.start.compareTo(b.start));
  return result;
}

/// Stable id for a plan segment within one civil day.
String lifeActivityId(String day, int index, LifeActivity activity) =>
    'la_${day.replaceAll('-', '')}_${index.toString().padLeft(2, '0')}_${activity.name}';
