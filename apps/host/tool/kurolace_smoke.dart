import 'dart:io';

import 'package:jingyu_host/src/ai/memory/kurolace_runtime.dart';

Future<void> main() async {
  final root = '${Directory.current.path}/assets/kurolace';
  final runtime = KurolaceRuntime(
    embedModelDir: '$root/kurolace-embed-small-zh-v1.1',
    rerankerModelDir: '$root/kurolace-reranker-tiny-zh-v1',
  );
  try {
    final vector = runtime.embed('你还记得我喜欢什么花吗');
    final norm = vector.fold<double>(0, (sum, value) => sum + value * value);
    stdout.writeln(
      'embedding=${vector.length} norm=${norm.toStringAsFixed(6)}',
    );
    final order = await runtime.rank('你还记得我喜欢什么花吗', [
      '记住我的猫叫年糕',
      '记住我喜欢桂花',
      '记住我明天要开会',
    ]);
    stdout.writeln('order=$order');
  } finally {
    runtime.dispose();
  }
}
