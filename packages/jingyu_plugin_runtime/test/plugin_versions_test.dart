/// 插件版本比较测试：pub_semver 语义 + 非法输入回退。
library;

import 'package:jingyu_plugin_runtime/src/plugin_versions.dart';
import 'package:test/test.dart';

void main() {
  group('comparePluginVersions（pub_semver）', () {
    test('普通版本按语义化版本比较', () {
      expect(comparePluginVersions('1.0.0', '1.0.1'), lessThan(0));
      expect(comparePluginVersions('1.2.0', '1.10.0'), lessThan(0));
      expect(comparePluginVersions('2.0.0', '1.9.9'), greaterThan(0));
      expect(comparePluginVersions('1.0.0', '1.0.0'), 0);
    });

    test('预发布版本低于对应正式版本', () {
      expect(comparePluginVersions('1.0.0-alpha', '1.0.0'), lessThan(0));
      expect(comparePluginVersions('1.0.0', '1.0.0-alpha'), greaterThan(0));
      expect(comparePluginVersions('1.0.0-alpha', '1.0.0-beta'), lessThan(0));
      expect(comparePluginVersions('1.0.0-alpha', '1.0.0-alpha'), 0);
    });

    test('build 元数据参与比较（与 PluginManager.update 一致）', () {
      expect(
        comparePluginVersions('1.0.0+build1', '1.0.0+build2'),
        lessThan(0),
      );
      expect(
        comparePluginVersions('1.0.0+build2', '1.0.0+build1'),
        greaterThan(0),
      );
      expect(comparePluginVersions('1.0.0', '1.0.0+build1'), lessThan(0));
      expect(comparePluginVersions('1.0.0+build1', '1.0.0'), greaterThan(0));
      expect(comparePluginVersions('1.0.0+build1', '1.0.0+build1'), 0);
      expect(
        comparePluginVersions('1.0.0-alpha+build1', '1.0.0-alpha'),
        greaterThan(0),
      );
    });

    test('位数不齐的非法版本回退逐段数字比较', () {
      expect(comparePluginVersions('1.0', '1.0.1'), lessThan(0));
      expect(comparePluginVersions('1.0.1', '1.0'), greaterThan(0));
      expect(comparePluginVersions('1.2', '1.10'), lessThan(0));
      expect(comparePluginVersions('1.0', '1.0'), 0);
    });

    test('非法字符串回退不抛异常', () {
      expect(comparePluginVersions('abc', 'abd'), lessThan(0));
      expect(comparePluginVersions('abd', 'abc'), greaterThan(0));
      expect(comparePluginVersions('abc', 'abc'), 0);
      expect(comparePluginVersions('', '0.0.0'), lessThan(0));
    });

    test('一边合法一边非法时回退到逐段比较', () {
      expect(comparePluginVersions('1.0', '2.0.0'), lessThan(0));
      expect(comparePluginVersions('2.0.0', '1.0'), greaterThan(0));
    });
  });
}
