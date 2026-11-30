import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

void main() {
  test('控制帧编码/解析往返保持类型、id 与 payload', () {
    final encoded = encodeVoiceControlFrame(
      type: VoiceClientFrameType.callUtterance,
      payload: const {'mime': 'audio/wav', 'size': 128},
      id: 'f-1',
      at: DateTime.utc(2026, 11, 30, 6, 0, 0),
    );
    final decoded = decodeVoiceControlFrame(
      encoded,
      allowedTypes: VoiceClientFrameType.all,
    );
    expect(decoded.isOk, isTrue);
    final frame = decoded.value;
    expect(frame.type, VoiceClientFrameType.callUtterance);
    expect(frame.id, 'f-1');
    expect(frame.at, DateTime.utc(2026, 11, 30, 6, 0, 0));
    expect(frame.payload['mime'], 'audio/wav');
    expect(frame.payload['size'], 128);
  });

  test('二进制 UTF-8 控制帧也可解析，超限则拒绝', () {
    final encoded = encodeVoiceControlFrame(
      type: VoiceClientFrameType.ping,
      payload: const {},
    );
    final bytes = encoded.codeUnits;
    final decoded = decodeVoiceControlFrame(
      bytes,
      allowedTypes: VoiceClientFrameType.all,
    );
    expect(decoded.isOk, isTrue);

    final huge = 'x' * (maxVoiceControlFrameBytes + 1);
    final rejected = decodeVoiceControlFrame(
      huge,
      allowedTypes: VoiceClientFrameType.all,
    );
    expect(rejected.isErr, isTrue);
    expect(rejected.failureOrNull?.code, FailureCode.invalidArgument);
  });

  test('未知类型、坏版本、坏 id、坏时间、非对象 payload 全部显式失败', () {
    final cases = <Object?>[
      '{"v":1,"type":"unknown.type","id":"a","at":"2026-11-30T06:00:00Z","payload":{}}',
      '{"v":9,"type":"call.answer","id":"a","at":"2026-11-30T06:00:00Z","payload":{}}',
      '{"v":1,"type":"call.answer","id":"","at":"2026-11-30T06:00:00Z","payload":{}}',
      '{"v":1,"type":"call.answer","id":"a b","at":"2026-11-30T06:00:00Z","payload":{}}',
      '{"v":1,"type":"call.answer","id":"a","at":"not-a-date","payload":{}}',
      '{"v":1,"type":"call.answer","id":"a","at":"2026-11-30T06:00:00Z","payload":[]}',
      '{"v":1,"type":"call.answer","id":"a","at":"2026-11-30T06:00:00Z"}',
      'not json',
      '[]',
      'null',
      42,
    ];
    for (final raw in cases) {
      final result = decodeVoiceControlFrame(
        raw,
        allowedTypes: VoiceClientFrameType.all,
      );
      expect(result.isErr, isTrue, reason: '$raw 应被拒绝');
    }
  });

  test('宿主下行类型白名单与客户端类型白名单互不放行', () {
    final hostReady = encodeVoiceControlFrame(
      type: VoiceHostFrameType.ready,
      payload: const {'state': 'active'},
    );
    expect(
      decodeVoiceControlFrame(hostReady, allowedTypes: VoiceClientFrameType.all).isErr,
      isTrue,
    );
    expect(
      decodeVoiceControlFrame(hostReady, allowedTypes: VoiceHostFrameType.all).isOk,
      isTrue,
    );
  });

  test('常量上限与数据体配对表符合契约', () {
    expect(maxVoiceUtteranceBytes, 2 * 1024 * 1024);
    expect(maxVoiceImageBytes, 1024 * 1024);
    expect(maxVoiceImageEdge, 1280);
    expect(VoiceClientFrameType.carriesBinary, {
      VoiceClientFrameType.callUtterance,
      VoiceClientFrameType.callVision,
      VoiceClientFrameType.roomSpeak,
    });
    expect(VoiceHostFrameType.carriesBinary, {
      VoiceHostFrameType.speech,
      VoiceHostFrameType.roomSpeech,
    });
    expect(voiceUtteranceMimeTypes, contains('audio/wav'));
    expect(voiceVisionMimeTypes, {'image/jpeg', 'image/png'});
  });
}
