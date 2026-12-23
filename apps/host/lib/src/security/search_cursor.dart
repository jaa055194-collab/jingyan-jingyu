import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';

/// 搜索续查游标 v2：不透明、HMAC-SHA256 签名，并绑定账号 / 域 / 关键词 /
/// 规范化筛选摘要 / 续查位置（R3/M4 FR-17）。
///
/// 格式：`v2.<base64url(payload)>.<base64url(hmac)>`，payload 为 JSON：
/// `{v:2, a:accountId, t:type, qh:sha256(query), f:筛选摘要, p:位置}`。
/// 签名密钥保存在 `search_index_key` 的 `search-cursor` 行，用宿主列加密
/// （[ColumnCipher]）封存；密钥只在内存中使用，绝不写日志或回显。
/// 未装配数据库/列加密的隔离夹具退化为进程内随机密钥：同一服务实例内仍可
/// 校验签名与绑定，但跨实例/重启的游标一律失效（默认宿主始终装配持久密钥）。
class SearchCursorCodec {
  SearchCursorCodec({Database? database, ColumnCipher? cipher})
    : _database = database,
      _cipher = cipher;

  final Database? _database;
  final ColumnCipher? _cipher;
  List<int>? _keyCache;

  static const String _keyId = 'search-cursor';
  static const String _keyAad = 'search:cursor-key';

  /// v2 游标前缀。
  static const String prefix = 'v2.';

  /// 与消息搜索旧游标一致的游标长度上限。
  static const int maxCursorLength = 4096;

  static List<int> _randomKey() {
    final random = Random.secure();
    return List<int>.generate(32, (_) => random.nextInt(256));
  }

  Future<Result<List<int>>> _key() async {
    final cached = _keyCache;
    if (cached != null) return Ok(cached);
    final database = _database;
    final cipher = _cipher;
    if (database != null && cipher != null) {
      final rows = await database.query(
        'SELECT sealed FROM search_index_key WHERE id = ?',
        [_keyId],
      );
      if (rows.isEmpty) {
        // INSERT OR IGNORE + 回读：并发首次请求各自生成密钥时，只有落库的那把
        // 生效，另一请求改用库中已存的密钥，保证模块与搜索服务看到同一把钥匙。
        final key = _randomKey();
        final sealed = cipher.encrypt(base64Encode(key), aad: _keyAad);
        await database.execute(
          'INSERT OR IGNORE INTO search_index_key(id, sealed) VALUES (?, ?)',
          [_keyId, sealed],
        );
      }
      final stored = await database.query(
        'SELECT sealed FROM search_index_key WHERE id = ?',
        [_keyId],
      );
      final decoded = cipher.decrypt(
        stored.single['sealed'] as String,
        aad: _keyAad,
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'search cursor key cannot be decoded');
      }
      final key = base64Decode(decoded.value);
      if (key.length != 32) {
        return err(FailureCode.internal, 'search cursor key is invalid');
      }
      _keyCache = key;
      return Ok(key);
    }
    final key = _randomKey();
    _keyCache = key;
    return Ok(key);
  }

  static String _digest(String value) =>
      base64UrlEncode(sha256.convert(utf8.encode(value)).bytes).replaceAll(
        '=',
        '',
      );

  /// 关键词摘要：只把摘要放进游标，游标本身不携带明文关键词。
  static String queryDigest(String query) => _digest(query);

  /// 规范化筛选摘要：丢弃 null 值、按键名排序后做 JSON 摘要。
  static String filterDigest(Map<String, Object?> filters) {
    final keys = [
      for (final key in filters.keys)
        if (filters[key] != null) key,
    ]..sort();
    final canonical = <String, Object?>{
      for (final key in keys) key: filters[key],
    };
    return _digest(jsonEncode(canonical));
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  /// 编码一个新游标。失败只可能来自内部密钥/存储错误。
  Future<Result<String>> encode({
    required String accountId,
    required String type,
    required String query,
    required Map<String, Object?> filters,
    required Map<String, Object?> position,
  }) async {
    final key = await _key();
    if (key.isErr) return Err(key.failureOrNull!);
    final String body;
    try {
      final payload = <String, Object?>{
        'v': 2,
        'a': accountId,
        't': type,
        'qh': queryDigest(query),
        'f': filterDigest(filters),
        'p': position,
      };
      body = base64UrlEncode(utf8.encode(jsonEncode(payload))).replaceAll(
        '=',
        '',
      );
    } catch (_) {
      return err(FailureCode.internal, 'cursor cannot be encoded');
    }
    final mac = base64UrlEncode(
      Hmac(sha256, key.value).convert(utf8.encode('$prefix$body')).bytes,
    ).replaceAll('=', '');
    return Ok('$prefix$body.$mac');
  }

  /// 校验并解出续查位置。任何篡改、换账号、换域、换词或换筛选都返回
  /// `invalidArgument`（由调用方映射为 400）。
  Future<Result<Map<String, Object?>>> decode({
    required String raw,
    required String accountId,
    required String type,
    required String query,
    required Map<String, Object?> filters,
  }) async {
    if (raw.isEmpty || raw.length > maxCursorLength) {
      return err(FailureCode.invalidArgument, 'bad cursor');
    }
    if (!raw.startsWith(prefix)) {
      return err(FailureCode.invalidArgument, 'bad cursor');
    }
    final parts = raw.split('.');
    if (parts.length != 3 || parts[0] != 'v2' || parts[1].isEmpty) {
      return err(FailureCode.invalidArgument, 'bad cursor');
    }
    final key = await _key();
    if (key.isErr) return Err(key.failureOrNull!);
    final expected = base64UrlEncode(
      Hmac(sha256, key.value).convert(utf8.encode('v2.${parts[1]}')).bytes,
    ).replaceAll('=', '');
    if (!_constantTimeEquals(expected, parts[2])) {
      return err(FailureCode.invalidArgument, 'bad cursor');
    }
    try {
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      if (decoded is! Map<String, dynamic>) throw const FormatException();
      if (decoded['v'] != 2 ||
          decoded['a'] != accountId ||
          decoded['t'] != type ||
          decoded['qh'] != queryDigest(query) ||
          decoded['f'] != filterDigest(filters)) {
        throw const FormatException();
      }
      final position = decoded['p'];
      if (position is! Map) throw const FormatException();
      return Ok(<String, Object?>{
        for (final entry in position.entries)
          if (entry.key is String) entry.key as String: entry.value,
      });
    } catch (_) {
      return err(FailureCode.invalidArgument, 'bad cursor');
    }
  }
}
