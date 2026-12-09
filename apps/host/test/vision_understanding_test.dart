/// 视觉理解端口的真实消费者语义（M08 通话视觉路径）。
///
/// 端口层测试：注入假的目标解析与厂商调用，验证 `describeFor(owner, ai, ...)`
/// 的边界校验、绑定解析顺序、诚实降级，以及既有 `describe(imageBytes, mime)`
/// 调用方零改动。绑定矩阵/providers/URL 防护的生产接线见
/// `composition/media_ports_test.dart`（真实 SQLite）。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/voice/vision_understanding.dart';
import 'package:test/test.dart';

const _jpeg = <int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46];
final _owner = AccountId.parse('alice');
final _ai = AiId.parse('profile');

/// 记录目标解析与厂商调用参数；可注入失败。
class _Harness {
  _Harness({
    this.targetFailure,
    this.vendorFailure,
    this.summary = '画面里有一张木桌。',
  });

  final Failure? targetFailure;
  final Failure? vendorFailure;
  final String summary;

  final List<({AccountId owner, AiId ai})> targetCalls =
      <({AccountId owner, AiId ai})>[];
  final List<
    ({Uri baseUrl, String apiKey, String model, int bytes, String mime})
  >
  vendorCalls =
      <({Uri baseUrl, String apiKey, String model, int bytes, String mime})>[];

  late final BindingVisionUnderstanding understanding =
      BindingVisionUnderstanding(
        targets: ({required owner, required ai}) async {
          targetCalls.add((owner: owner, ai: ai));
          if (targetFailure != null) {
            return Err<VisionModelTarget>(targetFailure!);
          }
          return Ok<VisionModelTarget>(
            VisionModelTarget(
              providerId: 'provider-vision',
              model: 'vision-model-1',
              baseUrl: 'https://vision.example/v1',
              apiKey: 'vision-secret',
            ),
          );
        },
        describeImage:
            ({required target, required imageBytes, required mime}) async {
              vendorCalls.add((
                baseUrl: Uri.parse(target.baseUrl),
                apiKey: target.apiKey,
                model: target.model,
                bytes: imageBytes.length,
                mime: mime,
              ));
              if (vendorFailure != null) return Err<String>(vendorFailure!);
              return Ok<String>(summary);
            },
      );
}

void main() {
  test(
    'describeFor resolves the AI binding and calls the vendor once',
    () async {
      final harness = _Harness();
      final result = await harness.understanding.describeFor(
        ownerAccountId: _owner,
        ai: _ai,
        imageBytes: _jpeg,
        mime: 'image/jpeg',
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(result.value.summary, '画面里有一张木桌。');
      expect(result.value.evidence, VisionDescription.visualEvidence);
      expect(harness.targetCalls.single.owner, _owner);
      expect(harness.targetCalls.single.ai, _ai);
      final call = harness.vendorCalls.single;
      expect(call.baseUrl.toString(), 'https://vision.example/v1');
      expect(call.apiKey, 'vision-secret');
      expect(call.model, 'vision-model-1');
      expect(call.bytes, _jpeg.length);
      expect(call.mime, 'image/jpeg');
    },
  );

  test(
    'legacy describe stays honest without AI context (existing fakes untouched)',
    () async {
      final harness = _Harness();
      final legacy = await harness.understanding.describe(
        imageBytes: _jpeg,
        mime: 'image/jpeg',
      );
      expect(legacy.failureOrNull?.code, FailureCode.modelUnavailable);
      expect(legacy.failureOrNull?.message, contains('上下文'));
      expect(harness.targetCalls, isEmpty);
      expect(harness.vendorCalls, isEmpty);
    },
  );

  test(
    'unavailable implementation keeps the legacy describe contract',
    () async {
      final result = await const UnavailableVisionUnderstanding().describe(
        imageBytes: _jpeg,
        mime: 'image/jpeg',
      );
      expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    },
  );

  test('unbound target is modelUnavailable and never calls a vendor', () async {
    final harness = _Harness(
      targetFailure: const Failure(FailureCode.modelUnavailable, '视觉理解未配置'),
    );
    final result = await harness.understanding.describeFor(
      ownerAccountId: _owner,
      ai: _ai,
      imageBytes: _jpeg,
      mime: 'image/jpeg',
    );
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    expect(result.failureOrNull?.message, contains('未配置'));
    expect(harness.vendorCalls, isEmpty);
  });

  test('vendor failure degrades honestly and never exposes the key', () async {
    final harness = _Harness(
      vendorFailure: const Failure(FailureCode.modelUnavailable, '视觉理解厂商不可用'),
    );
    final result = await harness.understanding.describeFor(
      ownerAccountId: _owner,
      ai: _ai,
      imageBytes: _jpeg,
      mime: 'image/jpeg',
    );
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    expect(result.toString().contains('vision-secret'), isFalse);
  });

  test('blank vendor content is modelUnavailable, never fabricated', () async {
    final harness = _Harness(summary: '   ');
    final result = await harness.understanding.describeFor(
      ownerAccountId: _owner,
      ai: _ai,
      imageBytes: _jpeg,
      mime: 'image/jpeg',
    );
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
  });

  test(
    'unsupported MIME/empty frames are rejected before binding lookup',
    () async {
      final harness = _Harness();
      for (final mime in const ['image/gif', 'text/plain']) {
        final result = await harness.understanding.describeFor(
          ownerAccountId: _owner,
          ai: _ai,
          imageBytes: _jpeg,
          mime: mime,
        );
        expect(
          result.failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: mime,
        );
      }
      final empty = await harness.understanding.describeFor(
        ownerAccountId: _owner,
        ai: _ai,
        imageBytes: const <int>[],
        mime: 'image/jpeg',
      );
      expect(empty.failureOrNull?.code, FailureCode.invalidArgument);
      expect(harness.targetCalls, isEmpty);
      expect(harness.vendorCalls, isEmpty);
    },
  );
}
