import 'dart:async';
import 'dart:typed_data';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:flutter_test/flutter_test.dart';

import 'plugin_test_support.dart';

class _BlockingSaveStore implements PluginManagerStore {
  final firstStarted = Completer<void>();
  final secondStarted = Completer<void>();
  final releaseFirst = Completer<void>();
  final releaseSecond = Completer<void>();
  int saves = 0;
  int active = 0;
  int maxActive = 0;

  @override
  Future<PluginManagerState?> load() async => null;

  @override
  Future<void> save(PluginManagerState state) async {
    saves++;
    active++;
    if (active > maxActive) maxActive = active;
    if (saves == 1) {
      firstStarted.complete();
      await releaseFirst.future;
    } else {
      secondStarted.complete();
      await releaseSecond.future;
    }
    active--;
  }

  void releaseAll() {
    if (!releaseFirst.isCompleted) releaseFirst.complete();
    if (!releaseSecond.isCompleted) releaseSecond.complete();
  }
}

class _BlockingReadStore extends InMemoryPluginPackageStore {
  final readStarted = Completer<void>();
  final releaseRead = Completer<void>();
  var blockNextRead = true;

  @override
  Future<Uint8List?> readPackage(String sha256Hex) async {
    if (blockNextRead) {
      blockNextRead = false;
      readStarted.complete();
      await releaseRead.future;
    }
    return super.readPackage(sha256Hex);
  }
}

void main() {
  test('two installs cannot save manager state concurrently', () async {
    final store = _BlockingSaveStore();
    final rig = PluginTestRig(managerStore: store);
    addTearDown(store.releaseAll);
    addTearDown(rig.dispose);
    await rig.initialize();

    final first = rig.install(buildTestPluginPackage(bundleId: 'demo.one'));
    await store.firstStarted.future.timeout(const Duration(seconds: 2));
    final second = rig.install(buildTestPluginPackage(bundleId: 'demo.two'));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(
      store.saves,
      1,
      reason: 'the second install must wait for the first',
    );

    store.releaseFirst.complete();
    await first;
    await store.secondStarted.future.timeout(const Duration(seconds: 2));
    store.releaseSecond.complete();
    await second;
    expect(store.maxActive, 1);
  });

  test('page preparation and disable share one operation lock', () async {
    final packages = _BlockingReadStore();
    final rig = PluginTestRig(
      memory: true,
      runtimeSupported: true,
      packageFiles: packages,
    );
    addTearDown(() {
      if (!packages.releaseRead.isCompleted) packages.releaseRead.complete();
    });
    addTearDown(rig.dispose);
    await rig.initialize();
    await rig.install(buildTestPluginPackage());

    final preparing = rig.runtime!.prepare('jingyu.demo.plugin');
    await packages.readStarted.future.timeout(const Duration(seconds: 2));
    var disableCompleted = false;
    final disabling = rig.controller
        .setEnabled('jingyu.demo.plugin', false)
        .then((outcome) {
          disableCompleted = true;
          return outcome;
        });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(disableCompleted, isFalse);

    packages.releaseRead.complete();
    await preparing;
    final outcome = await disabling;
    expect(outcome.ok, isTrue);
  });
}
