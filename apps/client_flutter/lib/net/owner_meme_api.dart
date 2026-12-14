import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// One owner meme row with its frequency-control state.
final class MemeItem {
  const MemeItem({
    required this.memeId,
    required this.triggerTerms,
    required this.semanticDescription,
    required this.responseTemplate,
    required this.enabled,
    required this.revision,
    required this.reason,
    required this.eligible,
    this.nextEligibleAt,
  });

  final String memeId;
  final String triggerTerms;
  final String semanticDescription;
  final String responseTemplate;
  final bool enabled;
  final int revision;
  final String reason;
  final bool eligible;
  final String? nextEligibleAt;

  factory MemeItem.fromJson(Object? value) {
    final json = _map(value, '梗库条目响应无效');
    if (json['memeId'] is! String ||
        json['triggerTerms'] is! String ||
        json['semanticDescription'] is! String ||
        json['responseTemplate'] is! String ||
        json['enabled'] is! bool ||
        json['revision'] is! int ||
        json['reason'] is! String ||
        json['eligible'] is! bool) {
      throw const FormatException('梗库条目响应无效');
    }
    return MemeItem(
      memeId: json['memeId']! as String,
      triggerTerms: json['triggerTerms']! as String,
      semanticDescription: json['semanticDescription']! as String,
      responseTemplate: json['responseTemplate']! as String,
      enabled: json['enabled']! as bool,
      revision: json['revision']! as int,
      reason: json['reason']! as String,
      eligible: json['eligible']! as bool,
      nextEligibleAt: json['nextEligibleAt'] as String?,
    );
  }
}

/// Client for the owner meme library. Listing is a GET; the only write is the
/// explicit per-meme enable switch.
final class OwnerMemeApi {
  const OwnerMemeApi(this.connection);
  final HostConnection connection;

  String _path(String pattern, String aiId, {String? memeId}) {
    final base = pattern.replaceFirst(
      '{aiId}',
      Uri.encodeComponent(validateId(aiId, kind: 'ai')),
    );
    return memeId == null
        ? base
        : base.replaceFirst('{memeId}', Uri.encodeComponent(memeId));
  }

  Future<List<MemeItem>> list(String aiId) async {
    final json = await _get(_path(Routes.aiOwnerMeme, aiId));
    final rows = json['items'];
    if (rows is! List) throw const FormatException('梗库响应无效');
    return List<MemeItem>.unmodifiable(rows.map(MemeItem.fromJson));
  }

  Future<MemeItem> setEnabled(
    String aiId,
    String memeId, {
    required bool enabled,
    required int expectedRevision,
  }) async {
    final json = await connection.request(
      'PUT',
      _path(Routes.aiOwnerMemeItem, aiId, memeId: memeId),
      body: {'enabled': enabled, 'expectedRevision': expectedRevision},
      retryAuthentication: false,
    );
    if (json['memeId'] is! String ||
        json['enabled'] is! bool ||
        json['revision'] is! int) {
      throw const FormatException('梗库开关响应无效');
    }
    return MemeItem(
      memeId: json['memeId']! as String,
      triggerTerms: '',
      semanticDescription: '',
      responseTemplate: '',
      enabled: json['enabled']! as bool,
      revision: json['revision']! as int,
      reason: 'eligible',
      eligible: false,
    );
  }

  Future<Map<String, Object?>> _get(String path) async {
    try {
      return await connection.request('GET', path, retryAuthentication: false);
    } on FormatException {
      rethrow;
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
}

Map<String, Object?> _map(Object? value, String message) {
  if (value is! Map<String, Object?>) throw FormatException(message);
  return value;
}
