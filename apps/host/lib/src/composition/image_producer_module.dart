import 'dart:async';

import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'image_producers.dart';

/// 每 60 秒尝试一轮生产者场景；模块不开放 HTTP 路由，避免客户端绕过
/// 场景前置条件直接触发生成。定时器串行执行，stop 会等待在途轮次结束。
final class ImageProducerModule extends HostModule {
  ImageProducerModule(this.producer, {this.enableTimer = true});

  final ImageProducerService producer;
  final bool enableTimer;
  Timer? _timer;
  Future<void>? _tick;

  @override
  String get name => 'image_producers';

  @override
  List<String> get dependsOn => const [
    'storage',
    'accounts',
    'models',
    'messages',
    'social',
    'companion',
    'moments',
  ];

  @override
  Future<void> configure(HostServices services) async =>
      services.provide<ImageProducerService>(producer, owner: name);

  @override
  Future<void> start() async {
    if (!enableTimer) return;
    _timer = Timer.periodic(ImageProducerService.pollInterval, (_) {
      if (_tick != null) return;
      _tick = producer
          .tick()
          .then<void>((_) {}, onError: (Object _, StackTrace _) {})
          .whenComplete(() => _tick = null);
    });
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    await _tick;
  }
}
