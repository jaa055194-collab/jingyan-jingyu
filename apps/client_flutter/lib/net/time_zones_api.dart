import 'host_connection.dart';
import 'strict_json.dart';
import 'time_zone_fields.dart';

/// `GET /api/v1/time-zones` 的只读目录：宿主固定的 tzdb 版本与可选 IANA id。
///
/// 只用于时区选择器的候选来源；宿主不可用或响应无效时调用方回退到内置常用
/// 列表 + 手动输入，客户端绝不自行解析 tzdb。
final class TimeZoneCatalog {
  const TimeZoneCatalog({required this.dataVersion, required this.ids});

  final String dataVersion;
  final List<String> ids;

  /// 上限保护：IANA 全量约 600 个（含别名），留出余量后仍拒绝异常大的响应。
  static const int maxIds = 4096;

  static TimeZoneCatalog fromJson(Map<String, Object?> json) {
    final fields = StrictJsonObject(
      json,
      requiredFields: const {'dataVersion', 'ids'},
      message: '时区列表响应无效',
    );
    final dataVersion = fields.requiredString('dataVersion');
    if (!isValidShortCode(dataVersion)) fields.invalid();
    final raw = fields.requiredValue('ids');
    if (raw is! List || raw.length > maxIds) fields.invalid();
    final ids = <String>[];
    final seen = <String>{};
    for (final entry in raw) {
      if (entry is! String || !isValidIanaTimeZoneId(entry) || !seen.add(entry)) {
        fields.invalid();
      }
      ids.add(entry);
    }
    return TimeZoneCatalog(
      dataVersion: dataVersion,
      ids: List.unmodifiable(ids),
    );
  }
}

class TimeZonesApi {
  const TimeZonesApi(this.connection);

  final HostConnection connection;

  static const String path = '/api/v1/time-zones';

  /// 读取失败一律返回 null：选择器回退到内置常用列表 + 手动输入，不伪造列表。
  Future<TimeZoneCatalog?> list() async {
    try {
      final data = await connection.request(
        'GET',
        path,
        retryAuthentication: false,
      );
      return TimeZoneCatalog.fromJson(data);
    } catch (_) {
      return null;
    }
  }
}
