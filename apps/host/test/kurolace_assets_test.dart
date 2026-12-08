import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_host/src/ai/memory/kurolace_assets.dart';
import 'package:test/test.dart';

const _assets = {
  'kurolace-embed-small-zh-v1.1/model_quantized.onnx':
      '68e29cf60aadf478ef8fd4479d53e050149614ecce6db5aeca2363a7b8bc5c3f',
  'kurolace-embed-small-zh-v1.1/vocab.txt':
      '45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c',
  'kurolace-reranker-tiny-zh-v1/model_quantized.onnx':
      'cfb9a598cdf921019b8a49457b40d8f67b8ab46ec2ff7fa2bbc874c0ef2e9961',
  'kurolace-reranker-tiny-zh-v1/vocab.txt':
      '45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c',
};

void main() {
  test('bundled Kurolace assets match the recorded SHA-256 hashes', () {
    final root = resolveKurolaceAssetRoot();
    for (final entry in _assets.entries) {
      final file = File('$root/${entry.key}');
      expect(file.existsSync(), isTrue, reason: 'missing ${entry.key}');
      final digest = sha256.convert(file.readAsBytesSync()).toString();
      expect(digest, entry.value, reason: 'hash mismatch for ${entry.key}');
    }
  });

  test('asset resolver returns the app-local bundled directory', () {
    final root = resolveKurolaceAssetRoot();
    expect(
      Directory('$root/kurolace-embed-small-zh-v1.1').existsSync(),
      isTrue,
    );
    expect(
      Directory('$root/kurolace-reranker-tiny-zh-v1').existsSync(),
      isTrue,
    );
  });
}
