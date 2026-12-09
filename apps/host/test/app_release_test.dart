import 'package:jingyu_host/src/app_update/app_release.dart';
import 'package:test/test.dart';

void main() {
  group('parseAppReleaseFileName', () {
    test('parses the documented publish name', () {
      expect(
        parseAppReleaseFileName('jingyu-1.0.2+3.apk'),
        (versionName: '1.0.2', versionCode: 3),
      );
      expect(
        parseAppReleaseFileName('jingyu-1.10.0+12.apk'),
        (versionName: '1.10.0', versionCode: 12),
      );
      expect(
        parseAppReleaseFileName('鲸言鲸语-android-2.0+0.apk'),
        isNull,
        reason: 'versionCode 从 1 开始',
      );
      expect(
        parseAppReleaseFileName('jingyu-0.0.1+1.apk'),
        (versionName: '0.0.1', versionCode: 1),
      );
      expect(
        parseAppReleaseFileName('jingyu-1.0.2-beta.1+3.apk'),
        (versionName: '1.0.2-beta.1', versionCode: 3),
        reason: '后缀允许字母、数字、点与连字符',
      );
    });

    test('rejects names that are not APKs or carry no version', () {
      for (final name in <String>[
        '',
        'app-release.apk',
        'jingyu.apk',
        'jingyu-1.0.2.apk',
        'jingyu-1+1.apk',
        'jingyu-1.0.2+3.zip',
        'jingyu-1.0.2+3.APK',
        'jingyu-1.0.2+3',
        '.hidden-1.0.2+3.apk',
      ]) {
        expect(parseAppReleaseFileName(name), isNull, reason: name);
      }
    });

    test('rejects path separators and traversal fragments', () {
      for (final name in <String>[
        '../jingyu-1.0.2+3.apk',
        'sub/jingyu-1.0.2+3.apk',
        r'..\jingyu-1.0.2+3.apk',
        'jingyu-1.0.2+3.apk/..',
        'jingyu-1.0.2+3.apk\u0000',
      ]) {
        expect(parseAppReleaseFileName(name), isNull, reason: name);
      }
    });
  });
}
