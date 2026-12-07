/// AC-12 / FR-59 typed access to the authenticated image-generation routes.
///
/// This adapter mirrors the host's strict wire schema. It does not generate,
/// upload, deliver, retry, or infer provenance locally. In particular the POST
/// generation call is always one shot: authentication renewal and automatic
/// replay are disabled so an uncertain paid request is never duplicated.
library;

export 'generated_image_attachment.dart' show GeneratedImageAttachment;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'generated_image_attachment.dart';

const _settingsError = '生图设置响应无效';
const _recordError = '生图记录响应无效';
const _grantError = '生图好友授权响应无效';
const _conversationError = '生图好友会话响应无效';
const _deliveryError = '生图投递响应无效';
const _requestError = '生图请求参数无效';
const _generatedLabel = '生成';

/// Host-persisted FR-59 settings and visibility projection.
final class ImageGenerationSettings {
  const ImageGenerationSettings({
    required this.ownerId,
    required this.aiProfileId,
    required this.imageEnabled,
    required this.onUserRequest,
    required this.chatUnprompted,
    required this.diaryIllustration,
    required this.momentIllustration,
    required this.stickerGeneration,
    required this.selfieShare,
    required this.proactiveToOwner,
    required this.toFriends,
    required this.approvalRequired,
    required this.dailyCap,
    required this.generateImageVisible,
  });

  final String ownerId;
  final String aiProfileId;
  final bool imageEnabled;
  final bool onUserRequest;
  final bool chatUnprompted;
  final bool diaryIllustration;
  final bool momentIllustration;
  final bool stickerGeneration;
  final bool selfieShare;
  final bool proactiveToOwner;

  /// Hard-off in this slice. Per-friend grants are a separate host contract.
  final bool toFriends;

  /// Hard-on for the approval-gated publication flows in this slice.
  final bool approvalRequired;
  final int dailyCap;
  final bool generateImageVisible;

  static const _fields = <String>{
    'owner_id',
    'ai_profile_id',
    'image_enabled',
    'on_user_request',
    'chat_unprompted',
    'diary_illustration',
    'moment_illustration',
    'sticker_generation',
    'selfie_share',
    'proactive_to_owner',
    'to_friends',
    'approval_required',
    'daily_cap',
    'generate_image_visible',
  };

  factory ImageGenerationSettings.fromJson(Object? value) {
    if (value is! Map ||
        value.length != _fields.length ||
        value.keys.any((key) => !_fields.contains(key))) {
      throw const FormatException(_settingsError);
    }
    final imageEnabled = value['image_enabled'];
    final onUserRequest = value['on_user_request'];
    final chatUnprompted = value['chat_unprompted'];
    final diaryIllustration = value['diary_illustration'];
    final momentIllustration = value['moment_illustration'];
    final stickerGeneration = value['sticker_generation'];
    final selfieShare = value['selfie_share'];
    final proactiveToOwner = value['proactive_to_owner'];
    final toFriends = value['to_friends'];
    final approvalRequired = value['approval_required'];
    final dailyCap = value['daily_cap'];
    final generateImageVisible = value['generate_image_visible'];
    if (imageEnabled is! bool ||
        onUserRequest is! bool ||
        chatUnprompted is! bool ||
        diaryIllustration is! bool ||
        momentIllustration is! bool ||
        stickerGeneration is! bool ||
        selfieShare is! bool ||
        proactiveToOwner is! bool ||
        toFriends is! bool ||
        toFriends ||
        approvalRequired is! bool ||
        !approvalRequired ||
        dailyCap is! int ||
        dailyCap < 0 ||
        dailyCap > ImageGenerationApi.maxDailyCap ||
        generateImageVisible is! bool ||
        (generateImageVisible && (!imageEnabled || !onUserRequest))) {
      throw const FormatException(_settingsError);
    }
    return ImageGenerationSettings(
      ownerId: _responseId(value['owner_id'], 'account', _settingsError),
      aiProfileId: _responseId(value['ai_profile_id'], 'ai', _settingsError),
      imageEnabled: imageEnabled,
      onUserRequest: onUserRequest,
      chatUnprompted: chatUnprompted,
      diaryIllustration: diaryIllustration,
      momentIllustration: momentIllustration,
      stickerGeneration: stickerGeneration,
      selfieShare: selfieShare,
      proactiveToOwner: proactiveToOwner,
      toFriends: toFriends,
      approvalRequired: approvalRequired,
      dailyCap: dailyCap,
      generateImageVisible: generateImageVisible,
    );
  }
}

/// One persisted generation record. Prompts and provider credentials are never
/// part of this projection.
final class GeneratedImageRecord {
  const GeneratedImageRecord({
    required this.id,
    required this.ownerId,
    required this.aiProfileId,
    required this.requestId,
    required this.status,
    required this.scene,
    required this.usageDay,
    required this.providerId,
    required this.model,
    required this.attachmentId,
    required this.policyCategory,
    required this.generated,
    required this.generatedLabel,
    required this.createdAt,
    required this.completedAt,
  });

  final String id;
  final String ownerId;
  final String aiProfileId;
  final String requestId;
  final String status;
  final String scene;
  final String usageDay;
  final String providerId;
  final String model;
  final String? attachmentId;
  final String? policyCategory;
  final bool generated;
  final String generatedLabel;
  final DateTime createdAt;
  final DateTime? completedAt;

  static const _fields = <String>{
    'id',
    'ownerId',
    'aiProfileId',
    'requestId',
    'status',
    'scene',
    'usageDay',
    'providerId',
    'model',
    'attachmentId',
    'policyCategory',
    'generated',
    'generatedLabel',
    'createdAt',
    'completedAt',
  };

  factory GeneratedImageRecord.fromJson(Object? value) {
    if (value is! Map ||
        value.length != _fields.length ||
        value.keys.any((key) => !_fields.contains(key))) {
      throw const FormatException(_recordError);
    }
    final id = value['id'];
    final requestId = value['requestId'];
    final status = value['status'];
    final scene = value['scene'];
    final usageDay = value['usageDay'];
    final model = value['model'];
    final attachmentId = value['attachmentId'];
    final policyCategory = value['policyCategory'];
    final generated = value['generated'];
    final generatedLabel = value['generatedLabel'];
    if (id is! String ||
        requestId is! String ||
        status is! String ||
        !ImageGenerationApi.generationStatuses.contains(status) ||
        scene is! String ||
        !ImageGenerationApi.scenes.contains(scene) ||
        usageDay is! String ||
        !_isDayKey(usageDay) ||
        model is! String ||
        model.trim().isEmpty ||
        (attachmentId != null && attachmentId is! String) ||
        (policyCategory != null &&
            (policyCategory is! String ||
                !ImageGenerationApi.policyCategories.contains(
                  policyCategory,
                ))) ||
        generated is! bool ||
        generated != (status == 'completed') ||
        generatedLabel != _generatedLabel ||
        (status == 'completed'
            ? attachmentId == null || value['completedAt'] == null
            : attachmentId != null || value['completedAt'] != null)) {
      throw const FormatException(_recordError);
    }
    return GeneratedImageRecord(
      id: _responseId(id, 'generation', _recordError),
      ownerId: _responseId(value['ownerId'], 'account', _recordError),
      aiProfileId: _responseId(value['aiProfileId'], 'ai', _recordError),
      requestId: _checkedRequestId(requestId, _recordError),
      status: status,
      scene: scene,
      usageDay: usageDay,
      providerId: _responseId(value['providerId'], 'provider', _recordError),
      model: model,
      attachmentId: attachmentId == null
          ? null
          : _responseId(attachmentId, 'attachment', _recordError),
      policyCategory: policyCategory as String?,
      generated: generated,
      generatedLabel: generatedLabel as String,
      createdAt: _utc(value['createdAt']),
      completedAt: value['completedAt'] == null
          ? null
          : _utc(value['completedAt']),
    );
  }
}

/// The owner's persisted authorization for one (AI profile, friend) pair.
final class ImageGenerationFriendGrant {
  const ImageGenerationFriendGrant({
    required this.ownerId,
    required this.aiProfileId,
    required this.friendAccountId,
    required this.grantedBy,
    required this.grantedAt,
    required this.revokedBy,
    required this.revokedAt,
    required this.active,
  });

  final String ownerId;
  final String aiProfileId;
  final String friendAccountId;
  final String grantedBy;
  final DateTime grantedAt;
  final String? revokedBy;
  final DateTime? revokedAt;
  final bool active;

  static const _fields = <String>{
    'ownerId',
    'aiProfileId',
    'friendAccountId',
    'grantedBy',
    'grantedAt',
    'revokedBy',
    'revokedAt',
    'active',
  };

  factory ImageGenerationFriendGrant.fromJson(Object? value) {
    if (value is! Map ||
        value.length != _fields.length ||
        value.keys.any((key) => !_fields.contains(key))) {
      throw const FormatException(_grantError);
    }
    final revokedBy = value['revokedBy'];
    final revokedAt = value['revokedAt'];
    final active = value['active'];
    if (active is! bool ||
        (revokedBy != null && revokedBy is! String) ||
        (revokedAt != null && revokedAt is! String) ||
        active != (revokedAt == null) ||
        (active && revokedBy != null) ||
        (!active && revokedBy == null)) {
      throw const FormatException(_grantError);
    }
    return ImageGenerationFriendGrant(
      ownerId: _responseId(value['ownerId'], 'account', _grantError),
      aiProfileId: _responseId(value['aiProfileId'], 'ai', _grantError),
      friendAccountId: _responseId(
        value['friendAccountId'],
        'account',
        _grantError,
      ),
      grantedBy: _responseId(value['grantedBy'], 'account', _grantError),
      grantedAt: _utc(value['grantedAt']),
      revokedBy: revokedBy == null
          ? null
          : _responseId(revokedBy, 'account', _grantError),
      revokedAt: revokedAt == null ? null : _utc(revokedAt),
      active: active,
    );
  }
}

/// Canonical AI↔friend direct conversation resolved only after an active grant.
final class ImageGenerationFriendConversation {
  const ImageGenerationFriendConversation({
    required this.conversationId,
    required this.kind,
    required this.accountLow,
    required this.accountHigh,
    required this.createdAt,
  });

  final String conversationId;
  final String kind;
  final String accountLow;
  final String accountHigh;
  final DateTime createdAt;

  factory ImageGenerationFriendConversation.fromJson(
    Object? value, {
    required String expectedFriendAccountId,
  }) {
    const fields = {
      'conversationId',
      'kind',
      'accountLow',
      'accountHigh',
      'createdAt',
    };
    if (value is! Map ||
        value.length != fields.length ||
        value.keys.any((key) => !fields.contains(key)) ||
        value['kind'] != 'direct') {
      throw const FormatException(_conversationError);
    }
    final low = _responseId(value['accountLow'], 'account', _conversationError);
    final high = _responseId(
      value['accountHigh'],
      'account',
      _conversationError,
    );
    if (low == high ||
        (low != expectedFriendAccountId && high != expectedFriendAccountId)) {
      throw const FormatException(_conversationError);
    }
    return ImageGenerationFriendConversation(
      conversationId: _responseId(
        value['conversationId'],
        'conversation',
        _conversationError,
      ),
      kind: 'direct',
      accountLow: low,
      accountHigh: high,
      createdAt: _utc(value['createdAt']),
    );
  }
}

/// The canonical StoredMessage payload returned by generated-image delivery.
final class GeneratedImageMessage {
  const GeneratedImageMessage({
    required this.conversationId,
    required this.seq,
    required this.messageId,
    required this.senderId,
    required this.kind,
    required this.body,
    required this.sentAt,
  });

  final String conversationId;
  final int seq;
  final String messageId;
  final String senderId;
  final MessageKind kind;
  final Map<String, Object?> body;
  final DateTime sentAt;

  String get attachmentId => body['attachmentId']! as String;
  String get generationId => body['generationId']! as String;
  bool get generated => body['generated'] == true;
  String get generatedLabel => body['generatedLabel']! as String;

  static const _fields = <String>{
    'conversationId',
    'seq',
    'messageId',
    'senderId',
    'kind',
    'body',
    'sentAt',
  };
  static const _bodyFields = <String>{
    'attachmentId',
    'generationId',
    'generated',
    'generatedLabel',
  };

  factory GeneratedImageMessage.fromJson(Object? value) {
    if (value is! Map ||
        value.length != _fields.length ||
        value.keys.any((key) => !_fields.contains(key))) {
      throw const FormatException(_deliveryError);
    }
    final seq = value['seq'];
    final kind = value['kind'];
    final body = value['body'];
    if (seq is! int ||
        seq < 1 ||
        kind != MessageKind.image.wire ||
        body is! Map ||
        body.length != _bodyFields.length ||
        body.keys.any((key) => !_bodyFields.contains(key)) ||
        body['generated'] != true ||
        body['generatedLabel'] != _generatedLabel) {
      throw const FormatException(_deliveryError);
    }
    final attachmentId = _responseId(
      body['attachmentId'],
      'attachment',
      _deliveryError,
    );
    final generationId = _responseId(
      body['generationId'],
      'generation',
      _deliveryError,
    );
    return GeneratedImageMessage(
      conversationId: _responseId(
        value['conversationId'],
        'conversation',
        _deliveryError,
      ),
      seq: seq,
      messageId: _responseId(value['messageId'], 'message', _deliveryError),
      senderId: _responseId(value['senderId'], 'account', _deliveryError),
      kind: MessageKind.image,
      body: Map<String, Object?>.unmodifiable({
        'attachmentId': attachmentId,
        'generationId': generationId,
        'generated': true,
        'generatedLabel': _generatedLabel,
      }),
      sentAt: _utc(value['sentAt']),
    );
  }
}

/// Result of one owner-triggered generated-image delivery.
final class GeneratedImageDeliveryResult {
  const GeneratedImageDeliveryResult({
    required this.duplicate,
    required this.message,
  });

  final bool duplicate;
  final GeneratedImageMessage message;

  factory GeneratedImageDeliveryResult.fromJson(Object? value) {
    const fields = <String>{'duplicate', 'message'};
    if (value is! Map ||
        value.length != fields.length ||
        value.keys.any((key) => !fields.contains(key)) ||
        value['duplicate'] is! bool) {
      throw const FormatException(_deliveryError);
    }
    return GeneratedImageDeliveryResult(
      duplicate: value['duplicate'] as bool,
      message: GeneratedImageMessage.fromJson(value['message']),
    );
  }
}

/// Typed, authenticated access to the AC-12 host control plane.
final class ImageGenerationApi {
  ImageGenerationApi(this.connection);

  final HostConnection connection;

  static const maxPromptLength = 4000;
  static const maxOptionalTextLength = 4000;
  static const maxStyleLength = 100;
  static const maxDailyCap = 1000;
  static const maxSeed = 2147483647;
  static const aspectRatios = <String>{'1:1', '16:9', '9:16', '4:3', '3:4'};
  static const generationStatuses = <String>{
    'generating',
    'completed',
    'failed',
  };
  static const policyCategories = <String>{
    'realPerson',
    'publicFigure',
    'minor',
    'impersonation',
  };
  static const scenes = <String>{
    'user_request',
    'chat_unprompted',
    'proactive_to_owner',
    'selfie_share',
    'sticker_generation',
    'diary_illustration',
    'moment_illustration',
  };

  /// GET the complete settings/visibility projection for one owned AI profile.
  Future<ImageGenerationSettings> settings(String aiProfileId) async {
    final ai = _profileId(aiProfileId);
    return _guard(() async {
      final settings = ImageGenerationSettings.fromJson(
        await _request('GET', _settingsPath(ai)),
      );
      if (settings.aiProfileId != ai) {
        throw const FormatException(_settingsError);
      }
      return settings;
    }, _settingsError);
  }

  /// PUT one or more editable settings. The two hard fields are deliberately
  /// absent from this API and can never be sent by this adapter.
  Future<ImageGenerationSettings> updateSettings(
    String aiProfileId, {
    bool? imageEnabled,
    bool? onUserRequest,
    bool? chatUnprompted,
    bool? diaryIllustration,
    bool? momentIllustration,
    bool? stickerGeneration,
    bool? selfieShare,
    bool? proactiveToOwner,
    int? dailyCap,
  }) async {
    final ai = _profileId(aiProfileId);
    if (imageEnabled == null &&
        onUserRequest == null &&
        chatUnprompted == null &&
        diaryIllustration == null &&
        momentIllustration == null &&
        stickerGeneration == null &&
        selfieShare == null &&
        proactiveToOwner == null &&
        dailyCap == null) {
      throw const FormatException('至少需要一项生图设置');
    }
    if (dailyCap != null) _checkDailyCap(dailyCap);
    return _guard(() async {
      final settings = ImageGenerationSettings.fromJson(
        await _request(
          'PUT',
          _settingsPath(ai),
          body: <String, Object?>{
            'image_enabled': ?imageEnabled,
            'on_user_request': ?onUserRequest,
            'chat_unprompted': ?chatUnprompted,
            'diary_illustration': ?diaryIllustration,
            'moment_illustration': ?momentIllustration,
            'sticker_generation': ?stickerGeneration,
            'selfie_share': ?selfieShare,
            'proactive_to_owner': ?proactiveToOwner,
            'daily_cap': ?dailyCap,
          },
        ),
      );
      if (settings.aiProfileId != ai) {
        throw const FormatException(_settingsError);
      }
      return settings;
    }, _settingsError);
  }

  /// POST exactly one idempotent generation request. No automatic retry or
  /// authentication replay is performed, including malformed/unknown results.
  Future<GeneratedImageRecord> generate(
    String aiProfileId, {
    required String requestId,
    required String prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
  }) async {
    final ai = _profileId(aiProfileId);
    final checkedRequestId = _checkedRequestId(requestId, _requestError);
    final checkedPrompt = _trimmedRequired(prompt, maxPromptLength);
    final checkedNegative = negativePrompt == null
        ? null
        : _trimmedRequired(negativePrompt, maxOptionalTextLength);
    final checkedStyle = style == null
        ? null
        : _trimmedRequired(style, maxStyleLength);
    if (aspectRatio != null && !aspectRatios.contains(aspectRatio)) {
      throw const FormatException(_requestError);
    }
    if (seed != null && (seed < 0 || seed > maxSeed)) {
      throw const FormatException(_requestError);
    }
    return _guard(() async {
      final record = GeneratedImageRecord.fromJson(
        await _request(
          'POST',
          _generationsPath(ai),
          body: <String, Object?>{
            'requestId': checkedRequestId,
            'prompt': checkedPrompt,
            'negative_prompt': ?checkedNegative,
            'style': ?checkedStyle,
            'aspect_ratio': ?aspectRatio,
            'seed': ?seed,
          },
        ),
      );
      if (record.aiProfileId != ai || record.requestId != checkedRequestId) {
        throw const FormatException(_recordError);
      }
      return record;
    }, _recordError);
  }

  /// GET one owner-visible generation record by its host id.
  Future<GeneratedImageRecord> getGeneration(
    String aiProfileId,
    String generationId,
  ) async {
    final ai = _profileId(aiProfileId);
    final generation = _generationId(generationId);
    return _guard(() async {
      final record = GeneratedImageRecord.fromJson(
        await _request('GET', _generationPath(ai, generation)),
      );
      if (record.aiProfileId != ai || record.id != generation) {
        throw const FormatException(_recordError);
      }
      return record;
    }, _recordError);
  }

  /// GET one completed generation's bounded, owner-only image bytes.
  Future<GeneratedImageAttachment> readGenerationAttachment(
    String aiProfileId,
    String generationId,
  ) async {
    final ai = _profileId(aiProfileId);
    final generation = _generationId(generationId);
    return _guard(() async {
      final json = await connection.getBoundedJson(
        _generationAttachmentPath(ai, generation),
        maxResponseBytes: GeneratedImageAttachment.maxResponseBytes,
      );
      return GeneratedImageAttachment.fromJson(json);
    }, '生图图片响应无效');
  }

  /// GET all current and revoked per-friend grants for one owned AI profile.
  Future<List<ImageGenerationFriendGrant>> listFriendGrants(
    String aiProfileId,
  ) async {
    final ai = _profileId(aiProfileId);
    return _guard(() async {
      final json = await _request('GET', _friendGrantsPath(ai));
      if (json.length != 1 || json['grants'] is! List) {
        throw const FormatException(_grantError);
      }
      final grants = <ImageGenerationFriendGrant>[
        for (final row in json['grants'] as List)
          ImageGenerationFriendGrant.fromJson(row),
      ];
      if (grants.any((grant) => grant.aiProfileId != ai)) {
        throw const FormatException(_grantError);
      }
      return List<ImageGenerationFriendGrant>.unmodifiable(grants);
    }, _grantError);
  }

  /// PUT an owner grant for exactly one AI/friend pair, with no request body.
  Future<ImageGenerationFriendGrant> grantFriend(
    String aiProfileId,
    String friendAccountId,
  ) => _writeFriendGrant('PUT', aiProfileId, friendAccountId);

  /// DELETE/revoke one AI/friend grant, with no request body or mutation replay.
  Future<ImageGenerationFriendGrant> revokeFriendGrant(
    String aiProfileId,
    String friendAccountId,
  ) => _writeFriendGrant('DELETE', aiProfileId, friendAccountId);

  /// Resolve or create the exact canonical AI↔friend direct conversation.
  /// Requires the owner's active grant; no body and no mutation replay.
  Future<ImageGenerationFriendConversation> openFriendConversation(
    String aiProfileId,
    String friendAccountId,
  ) async {
    final ai = _profileId(aiProfileId);
    final friend = _accountId(friendAccountId);
    return _guard(() async {
      final conversation = ImageGenerationFriendConversation.fromJson(
        await _request('POST', _friendConversationPath(ai, friend)),
        expectedFriendAccountId: friend,
      );
      return conversation;
    }, _conversationError);
  }

  Future<ImageGenerationFriendGrant> _writeFriendGrant(
    String method,
    String aiProfileId,
    String friendAccountId,
  ) async {
    final ai = _profileId(aiProfileId);
    final friend = _accountId(friendAccountId);
    return _guard(() async {
      final grant = ImageGenerationFriendGrant.fromJson(
        await _request(method, _friendGrantPath(ai, friend)),
      );
      if (grant.aiProfileId != ai || grant.friendAccountId != friend) {
        throw const FormatException(_grantError);
      }
      return grant;
    }, _grantError);
  }

  /// POST one generated image to a granted friend's canonical direct chat.
  /// The caller supplies a stable idempotency key; this adapter never replays.
  Future<GeneratedImageDeliveryResult> deliverGeneration(
    String aiProfileId,
    String generationId, {
    required String friendAccountId,
    required String conversationId,
    required String clientMsgId,
  }) async {
    final ai = _profileId(aiProfileId);
    final generation = _generationId(generationId);
    final friend = _accountId(friendAccountId);
    final conversation = _conversationId(conversationId);
    if (clientMsgId.isEmpty || clientMsgId.length > 64) {
      throw const FormatException('生图投递幂等标识非法');
    }
    return _guard(() async {
      final result = GeneratedImageDeliveryResult.fromJson(
        await _request(
          'POST',
          _deliveryPath(ai, generation),
          body: <String, Object?>{
            'friendAccountId': friend,
            'conversationId': conversation,
            'clientMsgId': clientMsgId,
          },
        ),
      );
      if (result.message.conversationId != conversation ||
          result.message.generationId != generation) {
        throw const FormatException(_deliveryError);
      }
      return result;
    }, _deliveryError);
  }

  Future<Map<String, Object?>> _request(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) =>
      connection.request(method, path, body: body, retryAuthentication: false);

  Future<T> _guard<T>(Future<T> Function() run, String error) async {
    try {
      return await run();
    } on FormatException {
      throw FormatException(error);
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  static String _settingsPath(String ai) => Routes.aiImageGenerationSettings
      .replaceFirst('{aiId}', Uri.encodeComponent(ai));

  static String _generationsPath(String ai) =>
      Routes.aiImageGenerations.replaceFirst('{aiId}', Uri.encodeComponent(ai));

  static String _generationPath(String ai, String generation) => Routes
      .aiImageGeneration
      .replaceFirst('{aiId}', Uri.encodeComponent(ai))
      .replaceFirst('{generationId}', Uri.encodeComponent(generation));

  static String _generationAttachmentPath(String ai, String generation) =>
      Routes.aiImageGenerationAttachment
          .replaceFirst('{aiId}', Uri.encodeComponent(ai))
          .replaceFirst('{generationId}', Uri.encodeComponent(generation));

  static String _friendGrantsPath(String ai) => Routes
      .aiImageGenerationFriendGrants
      .replaceFirst('{aiId}', Uri.encodeComponent(ai));

  static String _friendGrantPath(String ai, String friend) => Routes
      .aiImageGenerationFriendGrant
      .replaceFirst('{aiId}', Uri.encodeComponent(ai))
      .replaceFirst('{accountId}', Uri.encodeComponent(friend));

  static String _friendConversationPath(String ai, String friend) => Routes
      .aiImageGenerationFriendConversation
      .replaceFirst('{aiId}', Uri.encodeComponent(ai))
      .replaceFirst('{accountId}', Uri.encodeComponent(friend));

  static String _deliveryPath(String ai, String generation) => Routes
      .aiImageGenerationDelivery
      .replaceFirst('{aiId}', Uri.encodeComponent(ai))
      .replaceFirst('{generationId}', Uri.encodeComponent(generation));
}

String _profileId(String raw) {
  try {
    return AiId.parse(raw).value;
  } on FormatException {
    throw const FormatException('AI 档案标识非法');
  }
}

String _accountId(String raw) {
  try {
    return AccountId.parse(raw).value;
  } on FormatException {
    throw const FormatException('好友账户标识非法');
  }
}

String _conversationId(String raw) {
  try {
    return ConversationId.parse(raw).value;
  } on FormatException {
    throw const FormatException('会话标识非法');
  }
}

String _generationId(String raw) {
  try {
    return validateId(raw, kind: 'generation');
  } on FormatException {
    throw const FormatException('生图记录标识非法');
  }
}

String _responseId(Object? raw, String kind, String error) {
  if (raw is! String) throw FormatException(error);
  try {
    return validateId(raw, kind: kind);
  } on FormatException {
    throw FormatException(error);
  }
}

String _checkedRequestId(String raw, String error) {
  if (raw.isEmpty ||
      raw.length > 64 ||
      raw.trim() != raw ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(raw)) {
    throw FormatException(error);
  }
  return raw;
}

String _trimmedRequired(String raw, int maxLength) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > maxLength) {
    throw const FormatException(_requestError);
  }
  return trimmed;
}

void _checkDailyCap(int value) {
  if (value < 0 || value > ImageGenerationApi.maxDailyCap) {
    throw const FormatException('生图每日上限超出范围');
  }
}

DateTime _utc(Object? raw) {
  if (raw is! String) throw const FormatException(_recordError);
  final parsed = DateTime.tryParse(raw);
  if (parsed == null || !parsed.isUtc || !raw.endsWith('Z')) {
    throw const FormatException(_recordError);
  }
  return parsed;
}

bool _isDayKey(String value) =>
    RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value) &&
    DateTime.tryParse(value) != null;
