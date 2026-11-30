/// 语音实时会话模块（阶段七，FR-32/33/34）。
///
/// 不直接写语音业务路由：1v1 通话与群语音房都通过 WebSocket 升级进入
/// [VoiceStreamServer]，本模块负责把 [VoiceSessionHub] 登记为宿主服务、
/// 挂载群语音房的 REST 状态/候选路由，以及「某私聊能否发起通话」的只读解析。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/database.dart';
import 'call_media.dart';
import 'voice_gateway.dart';
import 'voice_rooms.dart';
import 'voice_stream.dart';

class VoiceSessionsModule extends HostModule {
  VoiceSessionsModule({
    required this.callMedia,
    required this.rooms,
    required this.database,
    required this.authenticate,
    required this.gateway,
  });

  final CallMediaService callMedia;
  final VoiceRoomService rooms;
  final Database database;

  /// 与 HTTP 管线同一个 Authenticator：路由内再次核对 live bearer。
  final Authenticator authenticate;

  final VoiceGateway gateway;

  late final VoiceSessionHub hub = _buildHub();

  VoiceSessionHub _buildHub() {
    final created = VoiceSessionHub();
    created.register(callMedia);
    created.register(rooms);
    return created;
  }

  @override
  String get name => 'voice_sessions';

  @override
  List<String> get dependsOn => const <String>['voice'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<VoiceSessionHub>(hub, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.voiceCallTarget, _callTarget);
    rooms.mountRoutes(router);
  }

  Future<Principal?> _principal(HostRequest request) async {
    final injected = request.principal;
    if (injected == null) return null;
    final live = await authenticate(request);
    if (live == null ||
        live.accountId != injected.accountId ||
        live.deviceId != injected.deviceId) {
      return null;
    }
    return live;
  }

  /// 解析某段私聊对应的本人 AI（profile id + account id），只读、不建会话。
  ///
  /// 只允许 canonical `direct_conversations` 中 owner 与本人 AI 的组合；人类↔人类
  /// 私聊、群聊、他人 AI 一律 404，避免探测。
  Future<HostResponse> _callTarget(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Authentication required'),
      );
    }
    if (request.query.isNotEmpty || !_emptyBody(request)) {
      return _invalid();
    }
    final String conversationId;
    final AccountId owner;
    try {
      conversationId = ConversationId.parse(
        request.pathParams['conversationId'] ?? '',
      ).value;
      owner = AccountId.parse(principal.accountId);
    } on FormatException {
      return _invalid();
    }
    final rows = await database.query(
      '''
SELECT p.id AS ai_profile_id, ai.id AS ai_account_id, ai.display_name AS display_name
FROM direct_conversations d
JOIN account ai ON ai.id = CASE WHEN d.account_low = ? THEN d.account_high ELSE d.account_low END
JOIN account owner ON owner.id = ? AND owner.kind = 'human' AND owner.disabled = 0
JOIN ai_operator o ON o.ai_id = ai.id AND o.operator_id = owner.id
JOIN ai_profile p ON p.account_id = ai.id
WHERE d.id = ? AND (d.account_low = ? OR d.account_high = ?)
  AND ai.kind = 'ai' AND ai.disabled = 0
''',
      [owner.value, owner.value, conversationId, owner.value, owner.value],
    );
    if (rows.length != 1) return _hidden();
    final row = rows.single;
    final aiProfileId = row['ai_profile_id'];
    final aiAccountId = row['ai_account_id'];
    final displayName = row['display_name'];
    if (aiProfileId is! String || aiAccountId is! String) return _hidden();
    return HostResponse.ok({
      'conversationId': conversationId,
      'aiId': aiProfileId,
      'aiAccountId': aiAccountId,
      'displayName': displayName is String ? displayName : '',
      'voiceConfigured': gateway.defaultBinding != null,
    });
  }

  static bool _emptyBody(HostRequest request) {
    final body = request.body;
    return body == null || (body is Map && body.isEmpty);
  }

  static HostResponse _invalid() =>
      HostResponse.failure(const Failure(FailureCode.invalidArgument, 'Invalid input'));

  static HostResponse _hidden() =>
      HostResponse.failure(const Failure(FailureCode.notFound, 'Not found'));
}
