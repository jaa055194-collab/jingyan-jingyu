/// AC-12 M05 authenticated image-generation HTTP surface (first slice).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../audit/audit_log.dart';
import '../references/content_references.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/sqlite_audit_log.dart';
import 'image_generation.dart';
import 'image_generation_friend_grants.dart';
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
  ImageGenerationFriendEligibility? friendEligibility,
  ImageGenerationFriendConversationResolver? friendConversation,
  GeneratedImageDeliveryHandler? delivery,
  ContentReferenceService? references,
  ImageUsageRecorderFor? usageRecorderFor,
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
        references: references,
        usageRecorderFor: usageRecorderFor,
        writeAudit: audit == null
            ? null
            : (tx, entry) => SqliteAuditLog.recordInTransaction(tx, entry),
      );

  ImageGenerationFriendGrantService grantService(HostRequest request) =>
      ImageGenerationFriendGrantService.forOwner(
        ownerId: request.principal!.accountId,
        db: db,
        clock: clock,
      );

  AiId? ai(HostRequest request) {
    try {
      return AiId.parse(request.pathParams['aiId']!);
    } on FormatException {
      return null;
    }
  }

  AccountId? account(HostRequest request) {
    try {
      return AccountId.parse(request.pathParams['accountId'] ?? '');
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

  router.get(Routes.aiImageGenerationAttachment, (request) async {
    final profile = ai(request);
    if (profile == null) return bad();
    if (malformedRead(request)) return bad();
    HostResponse missing() => HostResponse.failure(
      const Failure(FailureCode.notFound, 'Generation attachment not found'),
    );
    final generation = await service(
      request,
    ).getGeneration(profile, request.pathParams['generationId']!);
    if (generation.isErr ||
        generation.value.status != 'completed' ||
        generation.value.attachmentId == null) {
      return missing();
    }
    final image = await attachments.readImageBytes(
      ownerAccountId: request.principal!.accountId,
      attachmentId: generation.value.attachmentId!,
    );
    if (image.isErr || image.value.bytes.length > 8 * 1024 * 1024) {
      return missing();
    }
    final bytes = image.value.bytes;
    return HostResponse(
      200,
      json: {
        'mime': image.value.mime,
        'size': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
        'dataBase64': base64Encode(bytes),
      },
      headers: const {'Cache-Control': 'no-store'},
    );
  });

  router.get(Routes.aiImageGenerationFriendGrants, (request) async {
    final profile = ai(request);
    if (profile == null) return bad();
    if (malformedRead(request)) return bad();
    final result = await grantService(request).list(profile);
    return HostResponse.fromResult(
      result,
      (grants) => {
        'grants': [for (final grant in grants) grant.toJson()],
      },
    );
  });

  router.put(Routes.aiImageGenerationFriendGrant, (request) async {
    final profile = ai(request);
    final friend = account(request);
    if (profile == null || friend == null) return bad();
    if (request.query.isNotEmpty ||
        request.headers.containsKey('transfer-encoding')) {
      return bad();
    }
    final body = request.body;
    if (body != null && (body is! Map || body.isNotEmpty)) return bad();
    final eligibility = friendEligibility;
    if (eligibility == null) {
      return HostResponse.failure(
        const Failure(
          FailureCode.modelUnavailable,
          'Friend grant policy unavailable',
        ),
      );
    }
    final result = await grantService(
      request,
    ).grant(profile, friend, eligibility: eligibility);
    if (result.isOk) {
      await _recordFriendGrantAudit(
        audit,
        request,
        clock,
        action: 'image_generation.friend_grant.grant',
        friendAccountId: friend.value,
      );
    }
    return HostResponse.fromResult(result, (grant) => grant.toJson());
  });

  router.post(Routes.aiImageGenerationFriendConversation, (request) async {
    final profile = ai(request);
    final friend = account(request);
    if (profile == null || friend == null) return bad();
    if (request.query.isNotEmpty ||
        request.headers.containsKey('transfer-encoding')) {
      return bad();
    }
    final body = request.body;
    if (body != null && (body is! Map || body.isNotEmpty)) return bad();
    final eligibility = friendEligibility;
    final resolver = friendConversation;
    if (eligibility == null || resolver == null) {
      return HostResponse.failure(
        const Failure(
          FailureCode.modelUnavailable,
          'Friend conversation policy unavailable',
        ),
      );
    }
    final result = await grantService(request).openFriendConversation(
      profile,
      friend,
      eligibility: eligibility,
      resolver: resolver,
    );
    if (result.isOk) {
      await _recordConversationAudit(
        audit,
        request,
        clock,
        conversationId: result.value['conversationId']! as String,
        friendAccountId: friend.value,
      );
    }
    return HostResponse.fromResult(result);
  });

  router.delete(Routes.aiImageGenerationFriendGrant, (request) async {
    final profile = ai(request);
    final friend = account(request);
    if (profile == null || friend == null) return bad();
    if (malformedRead(request)) return bad();
    final result = await grantService(request).revoke(profile, friend);
    if (result.isOk) {
      await _recordFriendGrantAudit(
        audit,
        request,
        clock,
        action: 'image_generation.friend_grant.revoke',
        friendAccountId: friend.value,
      );
    }
    return HostResponse.fromResult(result, (grant) => grant.toJson());
  });

  router.post(Routes.aiImageGenerationDelivery, (request) async {
    final profile = ai(request);
    if (profile == null) return bad();
    final generationId = request.pathParams['generationId'] ?? '';
    try {
      validateId(generationId, kind: 'generation');
    } on FormatException {
      return bad();
    }
    final body = request.jsonObject();
    if (body case Err<Map<String, Object?>>()) return bad();
    const fields = {'friendAccountId', 'conversationId', 'clientMsgId'};
    final json = body.value;
    if (request.query.isNotEmpty ||
        json.length != fields.length ||
        json.keys.any((key) => !fields.contains(key)) ||
        json['friendAccountId'] is! String ||
        json['conversationId'] is! String ||
        json['clientMsgId'] is! String) {
      return bad();
    }
    final deliver = delivery;
    if (deliver == null) {
      return HostResponse.failure(
        const Failure(
          FailureCode.modelUnavailable,
          'Generated image delivery unavailable',
        ),
      );
    }
    final friendAccountId = json['friendAccountId']! as String;
    final conversationId = json['conversationId']! as String;
    final clientMsgId = json['clientMsgId']! as String;
    try {
      AccountId.parse(friendAccountId);
      ConversationId.parse(conversationId);
    } on FormatException {
      return bad();
    }
    if (clientMsgId.isEmpty || clientMsgId.length > 64) return bad();
    final result = await deliver(
      ownerId: request.principal!.accountId,
      aiProfileId: profile.value,
      generationId: generationId,
      friendAccountId: friendAccountId,
      conversationId: conversationId,
      clientMsgId: clientMsgId,
    );
    if (result.isOk) {
      final message = result.value['message'];
      final messageId = message is Map && message['messageId'] is String
          ? message['messageId'] as String
          : generationId;
      await _recordDeliveryAudit(
        audit,
        request,
        clock,
        generationId: generationId,
        messageId: messageId,
        friendAccountId: friendAccountId,
        conversationId: conversationId,
      );
    }
    return HostResponse.fromResult(result);
  });
}

Future<void> _recordFriendGrantAudit(
  AuditLog? audit,
  HostRequest request,
  Clock clock, {
  required String action,
  required String friendAccountId,
}) async {
  if (audit == null) return;
  try {
    await audit.record(
      AuditEntry(
        at: clock.now().toUtc(),
        actorId: request.principal!.accountId,
        action: action,
        targetKind: 'account',
        targetId: friendAccountId,
      ),
    );
  } catch (_) {
    // The grant state is already committed; audit is best effort.
  }
}

Future<void> _recordConversationAudit(
  AuditLog? audit,
  HostRequest request,
  Clock clock, {
  required String conversationId,
  required String friendAccountId,
}) async {
  if (audit == null) return;
  try {
    await audit.record(
      AuditEntry(
        at: clock.now().toUtc(),
        actorId: request.principal!.accountId,
        action: 'image_generation.friend_conversation.open',
        targetKind: 'conversation',
        targetId: conversationId,
        meta: {'friendAccountId': friendAccountId},
      ),
    );
  } catch (_) {
    // The direct pair is committed; audit is best effort.
  }
}

Future<void> _recordDeliveryAudit(
  AuditLog? audit,
  HostRequest request,
  Clock clock, {
  required String generationId,
  required String messageId,
  required String friendAccountId,
  required String conversationId,
}) async {
  if (audit == null) return;
  try {
    await audit.record(
      AuditEntry(
        at: clock.now().toUtc(),
        actorId: request.principal!.accountId,
        action: 'image_generation.delivery',
        targetKind: 'image_generation',
        targetId: generationId,
        meta: {
          'messageId': messageId,
          'friendAccountId': friendAccountId,
          'conversationId': conversationId,
        },
      ),
    );
  } catch (_) {
    // The canonical message is committed; audit cannot turn success into 500.
  }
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
