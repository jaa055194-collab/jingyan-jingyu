/// 阶段七客户端接线：把 [ClientRuntime] 的认证连接、播放槽与原生媒体能力
/// 适配成通话/语音房/音色工作台页面所需的可注入依赖。
///
/// 本文件是唯一把「真实网络 / 真实原生通道」交给语音页面的地方；页面本身
/// 只依赖抽象，widget 测试可全 fake、不触网、不发声。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import '../features/settings/model_access_route.dart';
import '../features/voice/voice_call_screen.dart';
import '../features/voice/voice_room_screen.dart';
import '../net/host_connection.dart';
import '../net/voice_call_media_api.dart';
import '../net/voice_room_api.dart';
import '../net/voice_room_stream.dart';
import '../platform/voice_call_platform.dart';
import 'runtime.dart';

/// 某段私聊能否发起 1v1 通话的宿主解析结果（只读元数据，无正文）。
class VoiceCallTarget {
  const VoiceCallTarget({
    required this.conversationId,
    required this.aiId,
    required this.aiAccountId,
    required this.displayName,
    required this.voiceConfigured,
  });

  final String conversationId;

  /// AI 档案 id（宿主 `AiId`，不是 AI 账户 id）。
  final String aiId;
  final String aiAccountId;
  final String displayName;

  /// 本机语音厂商是否配置了默认音色；false 时页面仍可打开但会诚实提示。
  final bool voiceConfigured;

  static const Set<String> _keys = {
    'conversationId',
    'aiId',
    'aiAccountId',
    'displayName',
    'voiceConfigured',
  };

  /// 严格解析；字段缺失、多余或类型错误都抛 [FormatException]。
  factory VoiceCallTarget.fromJson(Map<String, Object?> json) {
    if (json.length != _keys.length ||
        json.keys.any((key) => !_keys.contains(key))) {
      throw const FormatException('通话目标响应无效');
    }
    final conversationId = json['conversationId'];
    final aiId = json['aiId'];
    final aiAccountId = json['aiAccountId'];
    final displayName = json['displayName'];
    final voiceConfigured = json['voiceConfigured'];
    if (conversationId is! String ||
        aiId is! String ||
        aiAccountId is! String ||
        displayName is! String ||
        voiceConfigured is! bool) {
      throw const FormatException('通话目标响应无效');
    }
    ConversationId.parse(conversationId);
    AiId.parse(aiId);
    validateId(aiAccountId, kind: 'account');
    if (displayName.length > 200) {
      throw const FormatException('通话目标响应无效');
    }
    return VoiceCallTarget(
      conversationId: conversationId,
      aiId: aiId,
      aiAccountId: aiAccountId,
      displayName: displayName,
      voiceConfigured: voiceConfigured,
    );
  }
}

/// 由 runtime 构建通话宿主动作；未登录/离线/非 Android 平台返回 null。
VoiceCallHost? voiceCallHostFor(ClientRuntime runtime) {
  final connection = runtime.connection;
  final base = runtime.hostBase;
  if (connection == null || base == null) return null;
  return VoiceCallHostClient(
    connection: connection,
    baseUri: base,
    token: () => runtime.accessToken ?? '',
  );
}

/// 原生采集/相机通道；测试与不支持平台返回 null（页面诚实不可用）。
VoiceCallMediaPlatform? voiceCallMediaFor() =>
    Platform.isAndroid ? MethodChannelVoiceCallMedia() : null;

/// 把宿主下行的一段 mp3/wav 交给既有单一播放槽（不自动播放、不落盘）。
Future<bool> playVoiceAudio(ClientRuntime runtime, Uint8List bytes) =>
    runtime.playVoiceBytes(bytes);

Future<void> _showNotice(BuildContext context, String text) async {
  if (!context.mounted) return;
  ScaffoldMessenger.maybeOf(
    context,
  )?.showSnackBar(SnackBar(content: Text(text)));
}

/// 群语音房：录一句 WAV（开始采集 → 等第一条 VAD 分句 → 停止采集）。
///
/// 采集失败/超时返回 null（页面显示诚实提示）；绝不播放、绝不落盘。
Future<Uint8List?> recordOneUtterance(VoiceCallMediaPlatform media) async {
  final started = await media.startCapture();
  if (started != VoiceCaptureStart.started) return null;
  try {
    return await media.utterances.first.timeout(
      const Duration(seconds: 30),
    );
  } on TimeoutException {
    return null;
  } catch (_) {
    return null;
  } finally {
    await media.stopCapture();
  }
}

/// 打开群语音房：注入状态、实时会话、录音/播放/旁听开关；用户显式加入后才
/// 建连与采集，页面只在用户点击“播放”时出声。
Future<void> openVoiceRoomForConversation(
  BuildContext context,
  ClientRuntime runtime,
  String conversationId,
) async {
  final connection = runtime.connection;
  final base = runtime.hostBase;
  final token = runtime.accessToken;
  if (connection == null || base == null || token == null) {
    await _showNotice(context, '当前未连接宿主，群语音房不可用。');
    return;
  }
  final api = VoiceRoomApi(connection);
  final stream = VoiceRoomStream(
    base: base,
    accessToken: token,
    conversationId: conversationId,
  );
  final media = voiceCallMediaFor();
  if (!context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => VoiceRoomScreen(
        conversationId: conversationId,
        loadStatus: () => api.readStatus(conversationId),
        stream: stream,
        recordUtterance: media == null
            ? null
            : () => recordOneUtterance(media),
        playAudio: (bytes, mime) async {
          await runtime.playVoiceBytes(Uint8List.fromList(bytes));
        },
        updateListenEnabled: (enabled) =>
            api.setListenEnabled(conversationId, enabled: enabled),
      ),
    ),
  );
  await media?.dispose();
}

/// 在聊天页发起 1v1 语音通话：先向宿主解析该私聊对应的本人 AI，再打开页面。
///
/// 只有 owner↔本人 AI 的 canonical 私聊会解析成功；人类↔人类私聊/群聊/他人 AI
/// 返回 404，这里只显示诚实提示，不伪造“可通话”。任何网络失败都不重试、不弹错。
Future<void> openVoiceCallForConversation(
  BuildContext context,
  ClientRuntime runtime,
  String conversationId,
) async {
  final host = voiceCallHostFor(runtime);
  final connection = runtime.connection;
  if (host == null || connection == null) {
    await _showNotice(context, '当前未连接宿主或平台不支持通话。');
    return;
  }
  final VoiceCallTarget target;
  try {
    final json = await connection.request(
      'GET',
      Routes.voiceCallTarget.replaceAll(
        '{conversationId}',
        Uri.encodeComponent(conversationId),
      ),
    );
    target = VoiceCallTarget.fromJson(json);
  } on HostRequestException catch (error) {
    if (!context.mounted) return;
    await _showNotice(
      context,
      switch (error.failure.code) {
        FailureCode.notFound => '该会话不能发起语音通话：只支持与本人 AI 的私聊。',
        FailureCode.unauthenticated => '登录状态已失效，请重新登录后再试。',
        _ => '暂时无法解析通话目标（不会自动重试）。',
      },
    );
    return;
  } catch (_) {
    if (!context.mounted) return;
    await _showNotice(context, '通话目标响应无法验证（不会自动重试）。');
    return;
  }
  if (!context.mounted) return;
  final media = voiceCallMediaFor();
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => VoiceCallScreen(
        conversationId: target.conversationId,
        aiId: target.aiId,
        host: host,
        media: media,
        playSpeech: (bytes) => playVoiceAudio(runtime, bytes),
        stopSpeech: () async => runtime.stopVoiceBytes(),
        // budgetExhausted/modelUnavailable 失败态给出可前往的模型接入入口。
        onOpenModelAccess: () => openModelAccess(context, runtime),
      ),
    ),
  );
  await media?.dispose();
}
