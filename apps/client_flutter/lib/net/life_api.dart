/// 客户端「她的生活」访问层：今日日程、按需细节与当前的她在干嘛/在哪。
///
/// 严格解析宿主回执（plan §2.3）：`GET /ai-profiles/{aiId}/life`、
/// `GET /ai-profiles/{aiId}/life/plan`、`POST /ai-profiles/{aiId}/life/detail`。
/// 客户端只做投影与中文标签，不推断、不补造她没做过的活动/地点；宿主不可达时
/// 页面可回退到本机上次成功读取的只读缓存，并明确标注「离线缓存」。
library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../data/companion_cache.dart';
import 'host_connection.dart';

/// 在线状态（与既有 `/life` 的 `presence` 字段一致）。
enum LifePresence {
  available('available', '在线'),
  busy('busy', '忙碌'),
  away('away', '离开'),
  offline('offline', '离线');

  const LifePresence(this.wire, this.label);

  final String wire;
  final String label;

  bool get isOffline => this == LifePresence.offline;

  /// 也接受街景 presence 的 `online` 别名。
  static LifePresence parse(Object? raw) {
    if (raw == 'online') return LifePresence.available;
    for (final value in values) {
      if (value.wire == raw) return value;
    }
    throw const FormatException('她的生活在线状态无效');
  }
}

/// 她此刻所在的地方（plan §2.3 的 `place.kind`）。
///
/// 兼容生活引擎的旧枚举名：`neighborhood` 视为街区、`friendsHome` 视为朋友家；
/// 日程里的 `place` 仍用生活引擎枚举名，这里统一成四个客户端取值。
enum LifePlaceKind {
  home('home', '家里'),
  street('street', '街区'),
  friend('friend', '朋友家'),
  villa('villa', '别墅');

  const LifePlaceKind(this.wire, this.label);

  final String wire;
  final String label;

  static LifePlaceKind parse(Object? raw) => switch (raw) {
    'home' => LifePlaceKind.home,
    'street' || 'neighborhood' => LifePlaceKind.street,
    'friend' || 'friendsHome' => LifePlaceKind.friend,
    'villa' => LifePlaceKind.villa,
    _ => throw const FormatException('她的生活地点无效'),
  };
}

/// 她的位置投影。`spaceId` 是 presence/街景使用的空间标识，可空。
final class LifePlace {
  const LifePlace({required this.kind, this.spaceId, this.label});

  final LifePlaceKind kind;

  /// 街景空间标识；宿主未给出时为空，客户端不猜。
  final String? spaceId;

  /// 宿主给出的地点中文名（如「街区」）；缺省时用 [kind] 的中文标签。
  final String? label;

  String get displayLabel => label ?? kind.label;

  static LifePlace fromJson(Object? value) {
    if (value is! Map) throw const FormatException('她的生活地点无效');
    final kind = LifePlaceKind.parse(value['kind']);
    final spaceId = value['spaceId'];
    final label = value['label'];
    if ((spaceId != null && spaceId is! String) ||
        (label != null && (label is! String || label.trim().isEmpty))) {
      throw const FormatException('她的生活地点无效');
    }
    if (spaceId case final String id) {
      try {
        validateId(id, kind: 'space');
      } on FormatException {
        throw const FormatException('她的生活地点无效');
      }
    }
    return LifePlace(
      kind: kind,
      spaceId: spaceId as String?,
      label: label is String ? label.trim() : null,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind.wire,
    'spaceId': ?spaceId,
    'label': ?label,
  };
}

/// 她当前的规则生活状态（`/life` 的 `state`，兼容旧字段）。
final class LifeState {
  const LifeState({
    required this.activity,
    required this.activityLabel,
    required this.location,
    required this.locationLabel,
    required this.energy,
    required this.mood,
    required this.moodLabel,
    required this.presence,
    required this.presenceLabel,
    required this.focus,
  });

  /// 生活引擎活动枚举名（如 `reading`）。
  final String activity;
  final String activityLabel;

  /// 生活引擎地点枚举名（如 `neighborhood`）。
  final String location;
  final String locationLabel;

  /// 0..100。
  final int energy;
  final String mood;
  final String moodLabel;
  final LifePresence presence;
  final String presenceLabel;

  /// 0..100。
  final int focus;

  /// 没有 `place` 的旧回执用它显示地点。
  LifePlaceKind? get placeKind {
    try {
      return LifePlaceKind.parse(location);
    } on FormatException {
      return null;
    }
  }

  static LifeState fromJson(Object? value) {
    if (value is! Map) throw const FormatException('她的当前状态无效');
    final activity = value['activity'];
    final activityLabel = value['activityLabel'];
    final location = value['location'];
    final locationLabel = value['locationLabel'];
    final energy = value['energy'];
    final mood = value['mood'];
    final moodLabel = value['moodLabel'];
    final presence = value['presence'];
    final presenceLabel = value['presenceLabel'];
    final focus = value['focus'];
    if (activity is! String ||
        activity.trim().isEmpty ||
        activity.length > 64 ||
        activityLabel is! String ||
        activityLabel.trim().isEmpty ||
        activityLabel.length > 64 ||
        location is! String ||
        location.trim().isEmpty ||
        location.length > 64 ||
        locationLabel is! String ||
        locationLabel.trim().isEmpty ||
        locationLabel.length > 64 ||
        energy is! int ||
        energy < 0 ||
        energy > 100 ||
        mood is! String ||
        mood.trim().isEmpty ||
        mood.length > 64 ||
        moodLabel is! String ||
        moodLabel.trim().isEmpty ||
        moodLabel.length > 64 ||
        presenceLabel is! String ||
        presenceLabel.trim().isEmpty ||
        presenceLabel.length > 64 ||
        focus is! int ||
        focus < 0 ||
        focus > 100) {
      throw const FormatException('她的当前状态无效');
    }
    return LifeState(
      activity: activity,
      activityLabel: activityLabel.trim(),
      location: location,
      locationLabel: locationLabel.trim(),
      energy: energy,
      mood: mood,
      moodLabel: moodLabel.trim(),
      presence: LifePresence.parse(presence),
      presenceLabel: presenceLabel.trim(),
      focus: focus,
    );
  }
}

/// 一天里的一个时间段（`HH:mm`，结束可为 `24:00`）。
final class LifeActivityItem {
  const LifeActivityItem({
    required this.startMinutes,
    required this.endMinutes,
    required this.activity,
    this.id,
    this.place,
    this.note,
  });

  /// 距本地零点的分钟数，0..1440。
  final int startMinutes;
  final int endMinutes;

  /// 活动枚举名（如 `reading`）。
  final String activity;

  /// 日程段的稳定 id；`/life` 的 `activities` 可能携带。
  final String? id;
  final LifePlaceKind? place;
  final String? note;

  String get startLabel => lifeMinuteLabel(startMinutes);
  String get endLabel => lifeMinuteLabel(endMinutes);
  String get activityLabel => lifeActivityLabels[activity] ?? activity;
  String get placeLabel => place?.label ?? '';

  bool covers(int minuteOfDay) =>
      minuteOfDay >= startMinutes && minuteOfDay < endMinutes;

  static LifeActivityItem fromJson(Object? value, {bool requireId = false}) {
    if (value is! Map) throw const FormatException('她的日程时间段无效');
    final start = value['start'];
    final end = value['end'];
    final activity = value['activity'];
    final place = value['place'];
    final note = value['note'];
    final id = value['id'];
    final startMinutes = lifeParseMinute(start);
    final endMinutes = lifeParseMinute(end);
    if (startMinutes == null ||
        endMinutes == null ||
        endMinutes <= startMinutes ||
        activity is! String ||
        activity.trim().isEmpty ||
        activity.length > 64 ||
        (note != null && note is! String) ||
        (id != null &&
            (id is! String || id.trim().isEmpty || id.length > 64)) ||
        (requireId && id == null)) {
      throw const FormatException('她的日程时间段无效');
    }
    if (place != null && place is! String) {
      throw const FormatException('她的日程地点无效');
    }
    return LifeActivityItem(
      startMinutes: startMinutes,
      endMinutes: endMinutes,
      activity: activity,
      id: id is String ? id.trim() : null,
      place: place == null ? null : LifePlaceKind.parse(place),
      note: note is String && note.trim().isNotEmpty ? note.trim() : null,
    );
  }
}

/// 一件今天的小事（`/life/plan` 的 `smallThings`，契约是字符串列表）。
final class LifeSmallThing {
  const LifeSmallThing({required this.text, this.id, this.at});

  final String text;
  final String? id;
  final DateTime? at;

  static LifeSmallThing fromJson(Object? value) {
    if (value is String) {
      final text = value.trim();
      if (text.isEmpty || text.length > 200) {
        throw const FormatException('她今天的小事无效');
      }
      return LifeSmallThing(text: text);
    }
    if (value is! Map) throw const FormatException('她今天的小事无效');
    final text = value['text'];
    final id = value['id'];
    final at = value['at'];
    final parsedAt = at is String ? DateTime.tryParse(at) : null;
    if (text is! String ||
        text.trim().isEmpty ||
        text.trim().length > 200 ||
        (id != null && (id is! String || id.trim().isEmpty || id.length > 64)) ||
        (at != null && parsedAt == null)) {
      throw const FormatException('她今天的小事无效');
    }
    return LifeSmallThing(
      text: text.trim(),
      id: id is String ? id.trim() : null,
      at: parsedAt,
    );
  }
}

/// 一个长线爱好及今日推进后的进度。
final class LifeHobby {
  const LifeHobby({
    required this.name,
    required this.unit,
    required this.progress,
  });

  final String name;
  final String unit;

  /// 累计进度，非负；客户端只展示，不推算目标。
  final int progress;

  static LifeHobby fromJson(Object? value) {
    if (value is! Map) throw const FormatException('她的爱好进度无效');
    final name = value['name'];
    final unit = value['unit'];
    final progress = value['progress'];
    if (name is! String ||
        name.trim().isEmpty ||
        name.trim().length > 64 ||
        unit is! String ||
        unit.trim().isEmpty ||
        unit.trim().length > 16 ||
        progress is! int ||
        progress < 0 ||
        progress > 1000000) {
      throw const FormatException('她的爱好进度无效');
    }
    return LifeHobby(
      name: name.trim(),
      unit: unit.trim(),
      progress: progress,
    );
  }
}

/// 跟你有关的一件待跟进的事。
final class LifeFollowup {
  const LifeFollowup({
    required this.id,
    required this.what,
    required this.dueAt,
    this.askedAt,
  });

  final String id;
  final String what;
  final DateTime dueAt;
  final DateTime? askedAt;

  static LifeFollowup fromJson(Object? value) {
    if (value is! Map) throw const FormatException('她的跟进事项无效');
    final id = value['id'];
    final what = value['what'];
    final dueAt = value['dueAt'];
    final askedAt = value['askedAt'];
    final due = dueAt is String ? DateTime.tryParse(dueAt) : null;
    final asked = askedAt is String ? DateTime.tryParse(askedAt) : null;
    if (id is! String ||
        id.trim().isEmpty ||
        id.length > 64 ||
        what is! String ||
        what.trim().isEmpty ||
        what.trim().length > 200 ||
        due == null ||
        (askedAt != null && asked == null)) {
      throw const FormatException('她的跟进事项无效');
    }
    return LifeFollowup(
      id: id.trim(),
      what: what.trim(),
      dueAt: due,
      askedAt: asked,
    );
  }
}

/// 今日日程（`GET /life/plan`）。
final class LifePlan {
  LifePlan({
    required this.day,
    required List<LifeActivityItem> items,
    required List<LifeSmallThing> smallThings,
    required List<LifeHobby> hobbies,
    required List<LifeFollowup> followups,
    this.generatedAt,
  }) : items = List<LifeActivityItem>.unmodifiable(items),
       smallThings = List<LifeSmallThing>.unmodifiable(smallThings),
       hobbies = List<LifeHobby>.unmodifiable(hobbies),
       followups = List<LifeFollowup>.unmodifiable(followups);

  /// `YYYY-MM-DD`，她的本地日。
  final String day;
  final DateTime? generatedAt;
  final List<LifeActivityItem> items;
  final List<LifeSmallThing> smallThings;
  final List<LifeHobby> hobbies;
  final List<LifeFollowup> followups;

  bool get isEmpty =>
      items.isEmpty &&
      smallThings.isEmpty &&
      hobbies.isEmpty &&
      followups.isEmpty;

  /// 当前时间所在的时间段；不在任何一段时间里时为 null。
  LifeActivityItem? itemAt(int minuteOfDay) {
    for (final item in items) {
      if (item.covers(minuteOfDay)) return item;
    }
    return null;
  }

  static final _dayPattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  static LifePlan fromJson(Object? value) {
    if (value is! Map) throw const FormatException('她的今日日程无效');
    final day = value['day'];
    final generatedAt = value['generatedAt'];
    final items = value['items'];
    final smallThings = value['smallThings'];
    final hobbies = value['hobbies'];
    final followups = value['followups'];
    final generated = generatedAt is String
        ? DateTime.tryParse(generatedAt)
        : null;
    if (day is! String ||
        !_dayPattern.hasMatch(day) ||
        (generatedAt != null && generated == null) ||
        (items != null && items is! List) ||
        (smallThings != null && smallThings is! List) ||
        (hobbies != null && hobbies is! List) ||
        (followups != null && followups is! List)) {
      throw const FormatException('她的今日日程无效');
    }
    return LifePlan(
      day: day,
      generatedAt: generated,
      items: <LifeActivityItem>[
        for (final item in (items as List? ?? const []))
          LifeActivityItem.fromJson(item),
      ],
      smallThings: <LifeSmallThing>[
        for (final thing in (smallThings as List? ?? const []))
          LifeSmallThing.fromJson(thing),
      ],
      hobbies: <LifeHobby>[
        for (final hobby in (hobbies as List? ?? const []))
          LifeHobby.fromJson(hobby),
      ],
      followups: <LifeFollowup>[
        for (final followup in (followups as List? ?? const []))
          LifeFollowup.fromJson(followup),
      ],
    );
  }
}

/// 一条心跳记录（兼容旧字段，只读；页面当前不展示叙事）。
final class LifeRecentRecord {
  const LifeRecentRecord({
    required this.id,
    required this.kind,
    required this.at,
    this.gapStart,
  });

  final String id;

  /// `activity` 或 `gap`。
  final String kind;
  final DateTime at;
  final DateTime? gapStart;

  static LifeRecentRecord fromJson(Object? value) {
    if (value is! Map) throw const FormatException('她的生活记录无效');
    final id = value['id'];
    final kind = value['kind'];
    final at = value['at'];
    final gapStart = value['gapStart'];
    final parsedAt = at is String ? DateTime.tryParse(at) : null;
    final parsedGap = gapStart is String ? DateTime.tryParse(gapStart) : null;
    if (id is! String ||
        id.trim().isEmpty ||
        id.length > 64 ||
        (kind != 'activity' && kind != 'gap') ||
        parsedAt == null ||
        (gapStart != null && parsedGap == null)) {
      throw const FormatException('她的生活记录无效');
    }
    return LifeRecentRecord(
      id: id.trim(),
      kind: kind as String,
      at: parsedAt,
      gapStart: parsedGap,
    );
  }
}

/// `/life` 的 `policy`：诚实性开关（心跳间隔、离线是否暂停生活）。
final class LifePolicy {
  const LifePolicy({
    required this.heartbeatSeconds,
    required this.offlinePausesLife,
    required this.offlineWritesOneGap,
  });

  final int heartbeatSeconds;
  final bool offlinePausesLife;
  final bool offlineWritesOneGap;

  static LifePolicy? fromJson(Object? value) {
    if (value == null) return null;
    if (value is! Map) throw const FormatException('她的生活策略无效');
    final heartbeat = value['heartbeatSeconds'];
    final pauses = value['offlinePausesLife'];
    final writesGap = value['offlineWritesOneGap'];
    if (heartbeat is! int ||
        heartbeat < 1 ||
        pauses is! bool ||
        writesGap is! bool) {
      throw const FormatException('她的生活策略无效');
    }
    return LifePolicy(
      heartbeatSeconds: heartbeat,
      offlinePausesLife: pauses,
      offlineWritesOneGap: writesGap,
    );
  }
}

/// `GET /life` 的一页投影。
final class LifeSnapshot {
  LifeSnapshot({
    required this.aiId,
    required List<LifeActivityItem> activities,
    required List<LifeRecentRecord> recent,
    this.state,
    this.place,
    this.activityId,
    this.policy,
  }) : activities = List<LifeActivityItem>.unmodifiable(activities),
       recent = List<LifeRecentRecord>.unmodifiable(recent);

  final String aiId;
  final LifeState? state;

  /// 她此刻的位置；旧回执没有该字段时为 null（用 `state.locationLabel` 兜底）。
  final LifePlace? place;

  /// 她当前的活动 id，用来按需补细节；没有时页面不显示「看看细节」。
  final String? activityId;

  /// 今天的日程段（扩展回执）。没有时页面单独读 `/life/plan`。
  final List<LifeActivityItem> activities;
  final List<LifeRecentRecord> recent;
  final LifePolicy? policy;

  LifePlaceKind? get placeKind => place?.kind ?? state?.placeKind;
  String get placeLabel =>
      place?.displayLabel ?? state?.locationLabel ?? '不知道在哪';

  static LifeSnapshot fromJson(Object? value, {required String expectedAiId}) {
    if (value is! Map) throw const FormatException('她的生活响应无效');
    final aiId = value['aiId'];
    final state = value['state'];
    final place = value['place'];
    final activityId = value['activityId'];
    final activities = value['activities'];
    final recent = value['recent'];
    if (aiId is! String || aiId != expectedAiId) {
      throw const FormatException('她的生活响应无效');
    }
    if ((activityId != null &&
            (activityId is! String ||
                activityId.trim().isEmpty ||
                activityId.length > 64)) ||
        (activities != null && activities is! List) ||
        (recent != null && recent is! List)) {
      throw const FormatException('她的生活响应无效');
    }
    return LifeSnapshot(
      aiId: aiId,
      state: state == null ? null : LifeState.fromJson(state),
      place: place == null ? null : LifePlace.fromJson(place),
      activityId: activityId is String ? activityId.trim() : null,
      activities: <LifeActivityItem>[
        for (final item in (activities as List? ?? const []))
          LifeActivityItem.fromJson(item),
      ],
      recent: <LifeRecentRecord>[
        for (final record in (recent as List? ?? const []))
          LifeRecentRecord.fromJson(record),
      ],
      policy: LifePolicy.fromJson(value['policy']),
    );
  }
}

/// `POST /life/detail` 的结果：某段活动的细节，写过就不再改。
final class LifeDetail {
  const LifeDetail({required this.activityId, required this.detail});

  final String activityId;
  final String detail;

  static LifeDetail fromJson(Object? value, {required String expectedId}) {
    if (value is! Map) throw const FormatException('她的生活细节无效');
    final activityId = value['activityId'];
    final detail = value['detail'];
    if (activityId is! String ||
        activityId.trim() != expectedId ||
        detail is! String ||
        detail.trim().isEmpty ||
        detail.trim().length > 2000) {
      throw const FormatException('她的生活细节无效');
    }
    return LifeDetail(activityId: expectedId, detail: detail.trim());
  }
}

/// 严格访问宿主「她的生活」路由。
///
/// GET 成功可写入可选的本机只读缓存；宿主不可达（`unavailable`）时回退到上次
/// 成功读取的原文并置 [fromCache]，其它失败（无权限、格式错误等）不回退。
final class LifeApi {
  LifeApi(this.connection, {this.cache});

  final HostConnection connection;

  /// 可选的本机只读缓存（复用记忆与陪伴页的路径键控缓存）。
  final CompanionCache? cache;

  /// 最近一次读取是否来自本机缓存（页面据此展示「离线缓存」）。
  bool fromCache = false;

  /// 最近一次读取的缓存时间。
  DateTime? cachedAt;

  String _aiPath(String route, String aiId) => route.replaceFirst(
    '{aiId}',
    Uri.encodeComponent(AiId.parse(aiId).value),
  );

  /// `GET /ai-profiles/{aiId}/life`。
  Future<LifeSnapshot> read(String aiId) async {
    final path = _aiPath(Routes.aiLife, aiId);
    final json = await _read(path);
    return LifeSnapshot.fromJson(json, expectedAiId: AiId.parse(aiId).value);
  }

  /// `GET /ai-profiles/{aiId}/life/plan`。
  Future<LifePlan> readPlan(String aiId) async {
    final json = await _read(_aiPath(Routes.aiLifePlan, aiId));
    return LifePlan.fromJson(json);
  }

  /// `POST /ai-profiles/{aiId}/life/detail`：已有细节原样返回，写一次即永久。
  Future<LifeDetail> detail(String aiId, String activityId) async {
    final path = _aiPath(Routes.aiLifeDetail, aiId);
    if (activityId.trim().isEmpty || activityId.length > 64) {
      throw const FormatException('活动标识无效');
    }
    try {
      final json = await connection.request(
        'POST',
        path,
        body: {'activityId': activityId},
        retryAuthentication: false,
      );
      return LifeDetail.fromJson(json, expectedId: activityId);
    } on FormatException {
      rethrow;
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  Future<Map<String, Object?>> _read(String path) async {
    final store = cache;
    try {
      final json = await connection.request('GET', path);
      fromCache = false;
      cachedAt = null;
      if (store != null) {
        try {
          await store.write(path, json);
        } catch (_) {
          // A cache write failure must not fail a successful host read.
        }
      }
      return json;
    } on HostRequestException catch (error) {
      if (error.failure.code != FailureCode.unavailable) rethrow;
      final cached = store == null ? null : await _cached(store, path);
      if (cached == null) rethrow;
      fromCache = true;
      cachedAt = await store!.cachedAt(path);
      return cached;
    } on FormatException {
      rethrow;
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  Future<Map<String, Object?>?> _cached(
    CompanionCache store,
    String path,
  ) async {
    try {
      return await store.read(path);
    } catch (_) {
      return null;
    }
  }
}

/// 生活引擎活动枚举的中文标签（与宿主 `life_rules.dart` 一致）。
const Map<String, String> lifeActivityLabels = <String, String>{
  'sleeping': '睡觉',
  'waking': '起床',
  'washing': '洗漱',
  'cooking': '做饭',
  'eating': '吃饭',
  'reading': '看书',
  'writing': '写字',
  'daydreaming': '发呆',
  'tidying': '整理房间',
  'wateringPlants': '浇花',
  'lookingOutside': '看窗外',
  'listeningToMusic': '听歌',
  'bathing': '洗澡',
  'writingDiary': '写日记',
  'waitingForYou': '等你消息',
};

/// 分钟数格式化为 `HH:mm`；1440 记为 `24:00`（与宿主一致）。
String lifeMinuteLabel(int minute) {
  final clamped = minute.clamp(0, 1440);
  return '${(clamped ~/ 60).toString().padLeft(2, '0')}:'
      '${(clamped % 60).toString().padLeft(2, '0')}';
}

/// 解析 `HH:mm`（0:00–24:00）为分钟数；其它形式一律无效（客户端不猜）。
int? lifeParseMinute(Object? raw) {
  if (raw is! String) return null;
  final match = RegExp(r'^(\d{2}):(\d{2})$').firstMatch(raw.trim());
  if (match == null) return null;
  final hour = int.parse(match.group(1)!);
  final minute = int.parse(match.group(2)!);
  if (hour == 24 && minute == 0) return 1440;
  if (hour > 23 || minute > 59) return null;
  return hour * 60 + minute;
}