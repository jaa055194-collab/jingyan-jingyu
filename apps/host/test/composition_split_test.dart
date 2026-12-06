import 'dart:io';
import 'package:test/test.dart';

void main() {
  final composition = Directory('lib/src/composition');

  test('the remaining default assembly is split into nine composers', () {
    expect(composition.existsSync(), isTrue);
    final files = composition
        .listSync()
        .whereType<File>()
        .map((file) => file.path.replaceAll('\\', '/'))
        .map((path) => path.split('/').last)
        .toSet();
    expect(
      files,
      containsAll(<String>[
        'platform_modules.dart',
        'conversation_modules.dart',
        'identity_modules.dart',
        'companion_modules.dart',
        'brain_modules.dart',
        'life_modules.dart',
        'creative_modules.dart',
        'voice_modules.dart',
        'lifecycle_modules.dart',
      ]),
    );
  });

  test('composition no longer exposes a broad HostDependencies container', () {
    expect(
      File('${composition.path}/host_dependencies.dart').existsSync(),
      isFalse,
    );
    final models = File(
      '${composition.path}/models_modules.dart',
    ).readAsStringSync();
    expect(models, contains('ModelsInputs'));
    expect(models, isNot(contains('HostDependencies')));
  });

  test('the root assembly uses each split composer for its named domain', () {
    final root = File('lib/jingyu_host.dart').readAsStringSync();
    const calls = <String>[
      'composePlatform(',
      'composeConversation(',
      'composeIdentity(',
      'composeCompanion(',
      'composeBrain(',
      'composeLife(',
      'composeCreative(',
      'composeVoice(',
      'composeLifecycle(',
      'composeModels(',
    ];
    for (final call in calls) {
      expect(
        RegExp(RegExp.escape(call)).allMatches(root).length,
        1,
        reason: '$call must have exactly one real root assembly call',
      );
    }
  });
}
