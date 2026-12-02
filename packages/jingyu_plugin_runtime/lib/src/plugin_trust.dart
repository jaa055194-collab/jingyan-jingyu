/// B6 发布者信任配置的跨启动持久化模型（`<appData>/plugins/trust.json`）。
///
/// 只保存设备本地、由用户独立核实的信任材料：原始 Ed25519 公钥、撤销
/// keyId 和“是否要求签名”策略。本库是纯 Dart：不依赖 Flutter、`dart:io`
/// 或网络，也不接收私钥；任何信任判断都不从远程索引或签名 envelope 推导。
library;

import 'package:crypto/crypto.dart' as crypto;

/// v1 快照的字段集合；解析时多一个或少一个都拒绝。
const Set<String> _fields = <String>{
  'schemaVersion',
  'trustedPublicKeys',
  'revokedKeyIds',
  'requireSignatures',
};

/// 32 字节 Ed25519 原始公钥，以及 SHA-256 派生 keyId 的十六进制形式。
final RegExp _hex64Pattern = RegExp(r'^[0-9a-f]{64}$');

/// Ed25519 原始公钥的固定字节数。
const int _ed25519PublicKeyLength = 32;

/// 不可变的发布者信任配置快照。
///
/// 构造时按规范形式整理：公钥按原始 hex 升序、撤销 keyId 按字典序升序，
/// 并各自去重。调用方重复传入相同值不会报错，便于 UI 合并输入；从磁盘
/// 读取（[PluginTrustState.fromJson]）则严格拒绝重复项，避免“坏快照被
/// 静默修正”。[trustedPublicKeys] 与 [revokedKeyIds] 始终不可变。
final class PluginTrustState {
  /// 从调用方提供的键材料构造规范快照。
  ///
  /// 每个公钥必须是 32 字节（0–255）；每个撤销 keyId 必须是 64 位小写
  /// 十六进制。非法输入抛 [FormatException]，异常信息不回显具体键值。
  factory PluginTrustState({
    List<List<int>> trustedPublicKeys = const <List<int>>[],
    Set<String> revokedKeyIds = const <String>{},
    bool requireSignatures = false,
  }) {
    // 公钥：校验长度与字节范围、去重，再按原始 hex 排序，保证写盘幂等。
    final keysByHex = <String, List<int>>{};
    for (final key in trustedPublicKeys) {
      if (key.length != _ed25519PublicKeyLength) {
        throw const FormatException('可信公钥必须是 32 字节的 Ed25519 原始公钥');
      }
      final copy = List<int>.filled(key.length, 0);
      for (var index = 0; index < key.length; index++) {
        final byte = key[index];
        if (byte < 0 || byte > 0xff) {
          throw const FormatException('可信公钥字节必须在 0–255 之间');
        }
        copy[index] = byte;
      }
      keysByHex[_hexEncode(copy)] = List<int>.unmodifiable(copy);
    }
    final sortedKeyHex = keysByHex.keys.toList()..sort();
    final canonicalKeys = <List<int>>[
      for (final hex in sortedKeyHex) keysByHex[hex]!,
    ];

    // keyId = SHA-256(原始公钥)，与 `TrustedPublisherKey` 的派生规则一致。
    final keyIds = <String>{
      for (final hex in sortedKeyHex)
        crypto.sha256.convert(keysByHex[hex]!).toString(),
    };

    // 撤销 keyId：只校验格式；不要求当前存在对应可信公钥（允许提前撤销）。
    final revocationKeys = <String>{};
    for (final keyId in revokedKeyIds) {
      if (!_hex64Pattern.hasMatch(keyId)) {
        throw const FormatException('撤销 keyId 必须是 64 位小写十六进制');
      }
      revocationKeys.add(keyId);
    }
    final sortedRevocations = revocationKeys.toList()..sort();

    return PluginTrustState._(
      trustedPublicKeys: List<List<int>>.unmodifiable(canonicalKeys),
      revokedKeyIds: Set<String>.unmodifiable(sortedRevocations),
      trustedKeyIds: Set<String>.unmodifiable(keyIds),
      requireSignatures: requireSignatures,
    );
  }

  const PluginTrustState._({
    required List<List<int>> trustedPublicKeys,
    required Set<String> revokedKeyIds,
    required Set<String> trustedKeyIds,
    required this.requireSignatures,
  }) : _trustedPublicKeys = trustedPublicKeys,
       _revokedKeyIds = revokedKeyIds,
       _trustedKeyIds = trustedKeyIds;

  /// 未配置信任：空公钥、空撤销、不强制签名。
  ///
  /// 对应文件不存在时的语义：保持既有默认（可选签名策略），不影响
  /// 未签名的本地包。
  static const PluginTrustState empty = PluginTrustState._(
    trustedPublicKeys: <List<int>>[],
    revokedKeyIds: <String>{},
    trustedKeyIds: <String>{},
    requireSignatures: false,
  );

  /// 当前磁盘格式版本；解析时必须是这个精确值。
  static const int schemaVersion = 1;

  final List<List<int>> _trustedPublicKeys;
  final Set<String> _revokedKeyIds;
  final Set<String> _trustedKeyIds;

  /// 按原始公钥 hex 升序排列的不可变公钥列表。
  List<List<int>> get trustedPublicKeys => _trustedPublicKeys;

  /// 按字典序升序排列的不可变撤销 keyId 集合。
  Set<String> get revokedKeyIds => _revokedKeyIds;

  /// 由原始公钥派生的 SHA-256 keyId（64 位小写十六进制）。
  Set<String> get trustedKeyIds => _trustedKeyIds;

  /// 后续安装是否必须带有效签名（默认 false，即允许明确未签名包）。
  final bool requireSignatures;

  /// 是否等同于 [empty]：没有公钥、没有撤销、不强制签名。
  bool get isEmpty =>
      _trustedPublicKeys.isEmpty &&
      _revokedKeyIds.isEmpty &&
      !requireSignatures;

  /// 输出 v1 规范 JSON：字段固定、数组已排序去重，可安全写回磁盘。
  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    'trustedPublicKeys': <String>[
      for (final key in _trustedPublicKeys) _hexEncode(key),
    ],
    'revokedKeyIds': <String>[..._revokedKeyIds],
    'requireSignatures': requireSignatures,
  };

  /// 严格解析 v1 快照。
  ///
  /// 字段多/少、类型错误、schemaVersion 不是 1、非 64 位小写 hex、重复项
  /// 都抛 [FormatException]；调用方不得把失败降级成 [empty] 后覆盖磁盘。
  factory PluginTrustState.fromJson(Map<String, Object?> json) {
    if (json.length != _fields.length) {
      throw const FormatException('信任配置字段数量不符');
    }
    for (final field in json.keys) {
      if (!_fields.contains(field)) {
        throw const FormatException('信任配置含未知字段');
      }
    }

    final version = json['schemaVersion'];
    if (version is! int || version != schemaVersion) {
      throw const FormatException('信任配置 schemaVersion 必须为 1');
    }

    final requireSignatures = json['requireSignatures'];
    if (requireSignatures is! bool) {
      throw const FormatException('信任配置 requireSignatures 必须是布尔值');
    }

    final trustedRaw = json['trustedPublicKeys'];
    if (trustedRaw is! List<Object?>) {
      throw const FormatException('信任配置 trustedPublicKeys 必须是数组');
    }
    final trustedKeys = <List<int>>[];
    final seenKeyHex = <String>{};
    for (final item in trustedRaw) {
      if (item is! String) {
        throw const FormatException('可信公钥必须是 64 位小写十六进制字符串');
      }
      final bytes = _decodeHex32(item);
      if (bytes == null) {
        throw const FormatException('可信公钥必须是 64 位小写十六进制字符串');
      }
      if (!seenKeyHex.add(item)) {
        throw const FormatException('信任配置含重复可信公钥');
      }
      trustedKeys.add(bytes);
    }

    final revokedRaw = json['revokedKeyIds'];
    if (revokedRaw is! List<Object?>) {
      throw const FormatException('信任配置 revokedKeyIds 必须是数组');
    }
    final revokedIds = <String>{};
    for (final item in revokedRaw) {
      if (item is! String || !_hex64Pattern.hasMatch(item)) {
        throw const FormatException('撤销 keyId 必须是 64 位小写十六进制字符串');
      }
      if (!revokedIds.add(item)) {
        throw const FormatException('信任配置含重复撤销 keyId');
      }
    }

    return PluginTrustState(
      trustedPublicKeys: trustedKeys,
      revokedKeyIds: revokedIds,
      requireSignatures: requireSignatures,
    );
  }

  /// 只替换显式传入的字段；未传入的字段沿用当前值。
  PluginTrustState copyWith({
    List<List<int>>? trustedPublicKeys,
    Set<String>? revokedKeyIds,
    bool? requireSignatures,
  }) => PluginTrustState(
    trustedPublicKeys: trustedPublicKeys ?? _trustedPublicKeys,
    revokedKeyIds: revokedKeyIds ?? _revokedKeyIds,
    requireSignatures: requireSignatures ?? this.requireSignatures,
  );

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! PluginTrustState) return false;
    if (other.requireSignatures != requireSignatures) return false;
    if (other._trustedPublicKeys.length != _trustedPublicKeys.length) {
      return false;
    }
    for (var index = 0; index < _trustedPublicKeys.length; index++) {
      final mine = _trustedPublicKeys[index];
      final theirs = other._trustedPublicKeys[index];
      for (var byte = 0; byte < _ed25519PublicKeyLength; byte++) {
        if (mine[byte] != theirs[byte]) return false;
      }
    }
    return other._revokedKeyIds.length == _revokedKeyIds.length &&
        other._revokedKeyIds.containsAll(_revokedKeyIds);
  }

  @override
  int get hashCode => Object.hash(
    requireSignatures,
    Object.hashAll(<String>[
      for (final key in _trustedPublicKeys) _hexEncode(key),
    ]),
    Object.hashAllUnordered(_revokedKeyIds),
  );

  @override
  String toString() =>
      'PluginTrustState(trustedKeys: ${_trustedPublicKeys.length}, '
      'revokedKeyIds: ${_revokedKeyIds.length}, '
      'requireSignatures: $requireSignatures)';
}

/// 发布者信任配置的设备存储边界。
///
/// `load` 返回 null 表示“尚未配置信任”（文件不存在），返回快照表示读取成功；
/// 损坏快照必须抛 [FormatException]，由上层记录 `lastLoadError` 并拒绝写入，
/// 不能静默当作空配置。
abstract interface class PluginTrustStore {
  Future<PluginTrustState?> load();

  Future<void> save(PluginTrustState state);
}

/// 内存信任存储：用于测试、演示与调用方组合时的默认实现。
///
/// [saveError] / [loadError] 可注入失败，方便验证上层“不可读时禁止写入”
/// 的 fail-closed 行为；保存失败时内存中的状态保持不变。
final class InMemoryPluginTrustStore implements PluginTrustStore {
  InMemoryPluginTrustStore({
    PluginTrustState? initial,
    Object? saveError,
    Object? loadError,
  }) : _state = initial,
       _saveError = saveError,
       _loadError = loadError;

  PluginTrustState? _state;
  final Object? _saveError;
  final Object? _loadError;
  int _loadCount = 0;
  int _saveCount = 0;

  /// 最近一次成功保存（或注入的初始）状态；未配置时为 null。
  PluginTrustState? get state => _state;

  /// [load] 被调用的次数（观测用）。
  int get loadCount => _loadCount;

  /// [save] 被调用的次数（观测用）。
  int get saveCount => _saveCount;

  @override
  Future<PluginTrustState?> load() async {
    _loadCount++;
    final error = _loadError;
    if (error != null) throw error;
    return _state;
  }

  @override
  Future<void> save(PluginTrustState state) async {
    _saveCount++;
    final error = _saveError;
    if (error != null) throw error;
    _state = state;
  }
}

/// 32 字节转换为 64 位小写十六进制。
String _hexEncode(List<int> bytes) {
  final buffer = StringBuffer();
  for (final byte in bytes) {
    buffer.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// 64 位小写十六进制转换为 32 字节；格式不符返回 null。
List<int>? _decodeHex32(String hex) {
  if (!_hex64Pattern.hasMatch(hex)) return null;
  final bytes = List<int>.filled(_ed25519PublicKeyLength, 0);
  for (var index = 0; index < _ed25519PublicKeyLength; index++) {
    bytes[index] = int.parse(
      hex.substring(index * 2, index * 2 + 2),
      radix: 16,
    );
  }
  return List<int>.unmodifiable(bytes);
}
