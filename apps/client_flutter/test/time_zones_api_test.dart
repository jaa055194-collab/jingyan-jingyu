import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/time_zones_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

class _FakeConnection extends HostConnection {
  _FakeConnection({this.response, this.error})
    : super(Uri.parse('http://time-zones.invalid'), 'synthetic');

  Map<String, Object?>? response;
  Object? error;
  final calls = <(String method, String path)>[];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method, path));
    expect(retryAuthentication, isFalse);
    final failure = error;
    if (failure != null) throw failure;
    return response ?? const <String, Object?>{};
  }
}

void main() {
  test('宿主时区目录严格解析', () async {
    final host = _FakeConnection(
      response: {
        'dataVersion': '2026e',
        'ids': ['UTC', 'Asia/Shanghai', 'America/New_York'],
      },
    );
    addTearDown(host.close);
    final catalog = await TimeZonesApi(host).list();
    expect(catalog, isNotNull);
    expect(catalog!.dataVersion, '2026e');
    expect(catalog.ids, ['UTC', 'Asia/Shanghai', 'America/New_York']);
    expect(host.calls.single, ('GET', TimeZonesApi.path));
  });

  test('未知键、非法 id、重复 id 与缺必填一律拒绝', () {
    for (final invalid in <Map<String, Object?>>[
      {'dataVersion': '2026e', 'ids': [], 'extra': true},
      {'dataVersion': '2026e'},
      {'ids': ['UTC']},
      {'dataVersion': '2026 e', 'ids': ['UTC']},
      {'dataVersion': '2026e', 'ids': ['Not A Zone']},
      {'dataVersion': '2026e', 'ids': ['UTC', 'UTC']},
      {'dataVersion': '2026e', 'ids': 'UTC'},
      {'dataVersion': '2026e', 'ids': [1]},
      {'dataVersion': '2026e', 'ids': List.filled(TimeZoneCatalog.maxIds + 1, 'UTC')},
    ]) {
      expect(
        () => TimeZoneCatalog.fromJson(invalid),
        throwsA(isA<FormatException>()),
        reason: '无效目录必须拒绝：$invalid',
      );
    }
  });

  test('读取失败返回 null，由选择器回退到内置列表', () async {
    for (final error in <Object>[
      const HostRequestException(
        Failure(FailureCode.notFound, 'synthetic'),
      ),
      const FormatException('bad response'),
      StateError('closed'),
    ]) {
      final host = _FakeConnection(error: error);
      addTearDown(host.close);
      expect(await TimeZonesApi(host).list(), isNull);
    }
  });
}
