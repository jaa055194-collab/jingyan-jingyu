/// AC-12 M05 authenticated image-generation HTTP surface (first slice).
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../audit/audit_log.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/sqlite_audit_log.dart';
import 'image_generation.dart';
import 'openai_image_adapter.dart';

void mountImageGenerationRoutes(
  Router router, {
  required Database db,
  required ColumnCipher cipher,
  required UrlGuard urlGuard,
  required Clock clock,
  required ImageAttachmentStore attachments,
  OpenAiCompatibleImageAdapter? adapter,
  AuditLog? audit,
}) {
  ImageGenerationService service(HostRequest request) =>
      ImageGenerationService.forOwner(
        ownerId: request.principal!.accountId,
        db: db,
        cipher: cipher,
        urlGuard: urlGuard,
        clock: clock,
        attachments: attachments,
        adapter: adapter,
        writeAudit: audit == null
            ? null
            : (tx, entry) => SqliteAuditLog.recordInTransaction(tx, entry),
      );

  AiId? ai(HostRequest request) {
    try {
      return AiId.parse(request.pathParams['aiId']!);
    } on FormatException {
      return null;
    }
  }

  bool malformedRead(HostRequest request) =>
      request.query.isNotEmpty ||
      request.body != null ||
      request.headers.containsKey('transfer-encoding');

  HostResponse bad() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid image request'),
  );

  /// The service keeps prompt/key state out of Failure. Only the explicit
  /// content category and cap field are promoted; all other details stay
  /// server-side so a new diagnostic field cannot silently leak through HTTP.
  HostResponse generationFailure(Failure failure) {
    final code = ErrorCode.fromFailure(failure.code);
    final json = <String, Object?>{'error': code.wire};
    final category = failure.details['category'];
    final dailyCap = failure.details['dailyCap'];
    if (category is String) json['category'] = category;
    if (dailyCap is int) json['dailyCap'] = dailyCap;
    return HostResponse(code.httpStatus, json: json);
  }

  router.get(Routes.aiImageGenerationSettings, (request) async {
    final profile = ai(request);
    if (profile == null) return bad();
    if (malformedRead(request)) return bad();
    return HostResponse.fromResult(
      await service(request).settings(profile),
      (view) => view.toJson(),
    );
  });

  router.put(Routes.aiImageGenerationSettings, (request) async {
    final profile = ai(request);
    if (profile == null) return bad();
    final body = request.jsonObject();
    if (body case Err<Map<String, Object?>>()) return bad();
    const fields = {
      'image_enabled',
      'on_user_request',
      'chat_unprompted',
      'diary_illustration',
      'moment_illustration',
      'sticker_generation',
      'selfie_share',
      'proactive_to_owner',
      'daily_cap',
    };
    final json = body.value;
    if (json.isEmpty || json.keys.any((key) => !fields.contains(key))) {
      return bad();
    }
    for (final entry in json.entries) {
      if ((entry.key == 'daily_cap' && entry.value is! int) ||
          (entry.key != 'daily_cap' && entry.value is! bool)) {
        return bad();
      }
    }
    final result = await service(request).updateSettings(
      profile,
      imageEnabled: json['image_enabled'] as bool?,
      onUserRequest: json['on_user_request'] as bool?,
      chatUnprompted: json['chat_unprompted'] as bool?,
      diaryIllustration: json['diary_illustration'] as bool?,
      momentIllustration: json['moment_illustration'] as bool?,
      stickerGeneration: json['sticker_generation'] as bool?,
      selfieShare: json['selfie_share'] as bool?,
      proactiveToOwner: json['proactive_to_owner'] as bool?,
      dailyCap: json['daily_cap'] as int?,
    );
    if (result.isOk) {
      await _recordAudit(
        audit,
        request,
        clock,
        action: 'image_generation.settings',
        targetId: profile.value,
      );
    }
    return HostResponse.fromResult(result, (view) => view.toJson());
  });

  router.post(Routes.aiImageGenerations, (request) async {
    final profile = ai(request);
    if (profile == null) return bad();
    final body = request.jsonObject();
    if (body case Err<Map<String, Object?>>()) return bad();
    const fields = {
      'requestId',
      'prompt',
      'negative_prompt',
      'style',
      'aspect_ratio',
      'seed',
    };
    final json = body.value;
    if (json.keys.any((key) => !fields.contains(key)) ||
        json['requestId'] is! String ||
        json['prompt'] is! String ||
        (json.containsKey('negative_prompt') &&
            json['negative_prompt'] is! String) ||
        (json.containsKey('style') && json['style'] is! String) ||
        (json.containsKey('aspect_ratio') && json['aspect_ratio'] is! String) ||
        (json.containsKey('seed') && json['seed'] is! int)) {
      return bad();
    }
    final result = await service(request).generate(
      profile,
      requestId: json['requestId'] as String,
      prompt: json['prompt'] as String,
      negativePrompt: json['negative_prompt'] as String?,
      style: json['style'] as String?,
      aspectRatio: json['aspect_ratio'] as String?,
      seed: json['seed'] as int?,
    );
    return result.isOk
        ? HostResponse.fromResult(result, (record) => record.toJson())
        : generationFailure(result.failureOrNull!);
  });

  router.get(Routes.aiImageGeneration, (request) async {
    final profile = ai(request);
    if (profile == null) return bad();
    if (malformedRead(request)) return bad();
    final result = await service(
      request,
    ).getGeneration(profile, request.pathParams['generationId']!);
    return HostResponse.fromResult(result, (record) => record.toJson());
  });
}

Future<void> _recordAudit(
  AuditLog? audit,
  HostRequest request,
  Clock clock, {
  required String action,
  required String targetId,
}) async {
  if (audit == null) return;
  try {
    await audit.record(
      AuditEntry(
        at: clock.now().toUtc(),
        actorId: request.principal!.accountId,
        action: action,
        targetKind: 'ai_profile',
        targetId: targetId,
      ),
    );
  } catch (_) {
    // The settings write already committed; audit failure must not turn the
    // successful mutation into a 500. Generation's own audit is transactional.
  }
}
