/// R3/W5 400㎡ 默认房间：从 canonical manifest 派生的 12 房 manifest-backed 布局。
///
/// * 任何没有保存布局的空间按需返回 [DefaultHomeLayout.canonicalFor]：12 个
///   canonical 房间（合计 400㎡）、`format=2`、`version=1`、manifest 版本/摘要；
///   不写库、不覆盖已保存的 legacy(format=1) 布局。
/// * [DefaultingSpaceLayoutStore] 是给 walk/journey/action 等内部消费者用的只读
///   虚拟默认包装：`get` 无行时返回默认布局，`save` 以默认版本为基线（首次保存
///   产出 version=2；兼容旧客户端 expectedVersion=0 首次保存 → version=1）。
///   底层存储契约（notFound）不变。
library;

import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';

import 'interior_manifest.dart';
import 'layout_store.dart';

/// 400㎡ 默认布局常量与生成器。
abstract final class DefaultHomeLayout {
  /// 默认布局版本（虚拟基线；保存后递增）。
  static const int version = 1;

  /// 固定时间戳（虚拟默认布局无真实保存时刻；UTC 保证跨端一致）。
  static final DateTime updatedAt = DateTime.utc(2026, 1, 1);

  /// 规范命名：`foyer` 入口锚点即安全点（11.9, -7）。
  static SpaceLayout canonicalFor(
    String spaceId, {
    InteriorManifest? manifest,
  }) {
    final canonical = manifest ?? InteriorManifest.canonical;
    return SpaceLayout(
      spaceId: spaceId,
      version: version,
      style: RoomStyle.modern,
      mainColor: null,
      rooms: [
        for (final id in canonical.roomIds)
          RoomLayout(
            roomId: id,
            name: canonical.rooms[id]!.name,
            furniture: const <FurniturePlacement>[],
            bounds: RoomBounds(
              minX: canonical.rooms[id]!.minX,
              maxX: canonical.rooms[id]!.maxX,
              minZ: canonical.rooms[id]!.minZ,
              maxZ: canonical.rooms[id]!.maxZ,
            ),
          ),
      ],
      updatedAt: updatedAt,
      format: SpaceLayoutFormat.manifest,
      manifestVersion: canonical.version,
      manifestSha256: canonical.sha256Hex,
    );
  }
}

/// 只读虚拟默认布局包装：无保存行时按默认 400㎡ 布局响应；不破坏底层 store 契约。
class DefaultingSpaceLayoutStore implements SpaceLayoutStore {
  DefaultingSpaceLayoutStore({
    required this.inner,
    InteriorManifest? manifest,
    this.clock = const SystemClock(),
  }) : manifest = manifest ?? InteriorManifest.canonical;

  final SpaceLayoutStore inner;
  final InteriorManifest manifest;
  final Clock clock;
  Future<void>? _tail;

  Future<T> _serialized<T>(Future<T> Function() action) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return () async {
      if (previous != null) await previous;
      try {
        return await action();
      } finally {
        done.complete();
        if (identical(_tail, done.future)) _tail = null;
      }
    }();
  }

  @override
  Future<Result<SpaceLayout>> get(String spaceId) async {
    final result = await inner.get(spaceId);
    if (result.isOk) return result;
    if (result.failureOrNull?.code != FailureCode.notFound) return result;
    try {
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad space id');
    }
    return Ok(DefaultHomeLayout.canonicalFor(spaceId, manifest: manifest));
  }

  @override
  Future<Result<SpaceLayout>> save({
    required String spaceId,
    required int expectedVersion,
    required RoomStyle style,
    String? mainColor,
    required List<RoomLayout> rooms,
    SpaceLayoutFormat format = SpaceLayoutFormat.legacy,
    int? manifestVersion,
    String? manifestSha256,
  }) => _serialized(() async {
    final current = await inner.get(spaceId);
    if (current.isOk) {
      return inner.save(
        spaceId: spaceId,
        expectedVersion: expectedVersion,
        style: style,
        mainColor: mainColor,
        rooms: rooms,
        format: format,
        manifestVersion: manifestVersion,
        manifestSha256: manifestSha256,
      );
    }
    if (current.failureOrNull?.code != FailureCode.notFound) return current;
    // 空库：默认布局是 version=1 的虚拟基线。
    Future<Result<SpaceLayout>> saveAt(int version) => inner.save(
      spaceId: spaceId,
      expectedVersion: version,
      style: style,
      mainColor: mainColor,
      rooms: rooms,
      format: format,
      manifestVersion: manifestVersion,
      manifestSha256: manifestSha256,
    );
    if (expectedVersion == 0) {
      // 兼容旧客户端/旧测试：空库首次保存 expectedVersion=0 → version=1。
      return saveAt(0);
    }
    if (expectedVersion == DefaultHomeLayout.version) {
      final seeded = await inner.save(
        spaceId: spaceId,
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: DefaultHomeLayout.canonicalFor(
          spaceId,
          manifest: manifest,
        ).rooms,
        format: SpaceLayoutFormat.manifest,
        manifestVersion: manifest.version,
        manifestSha256: manifest.sha256Hex,
      );
      if (seeded.isErr) return seeded;
      return saveAt(DefaultHomeLayout.version);
    }
    return err(FailureCode.conflict, 'layout version mismatch');
  });
}
