import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../runtime_auth_test.dart';
import 'offline_phase_fixture.dart';

/// Synthetic host for the onboarding room step (初次设置 · 创建你的房间).
///
/// The account starts without a villa, so the first confirmed layout is created
/// with `expectedVersion: 0`. The layout PUT enforces the same CAS the real
/// host does and records every body, so a test can compare what the user was
/// shown with what was actually saved.
class OnboardingRoomHost {
  OnboardingRoomHost(this.fixture);

  static const String selfId = 'alice';

  final Fixture fixture;

  /// When false every route answers 503, which is how the client sees "offline".
  bool online = true;

  /// When true every route answers 401, so token renewal fails and the client
  /// must treat the session as rejected.
  bool rejectSession = false;

  /// When set, a layout PUT is answered with this status instead of being saved.
  int? putStatus;

  /// When set, a layout PUT is held until this completer completes.
  Completer<void>? holdPut;

  /// The host-stored own layout, or null while the account has no villa.
  Map<String, Object?>? layout;

  /// Every layout PUT body, in order.
  final puts = <Map<String, Object?>>[];

  static Future<OnboardingRoomHost> start({bool onboarded = false}) async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = OnboardingRoomHost(fixture);
    fixture.secure = jsonEncode({...fixture.session(), 'onboarded': onboarded});
    fixture.serve = host.serve;
    return host;
  }

  Future<void> serve(HttpRequest request) async {
    final method = request.method;
    final path = request.uri.path;
    String? body;
    if (method == 'POST' || method == 'PUT') {
      body = await utf8.decoder.bind(request).join();
    } else {
      await request.drain<void>();
    }
    if (!online) {
      return replyJson(request, {'error': 'unavailable'}, status: 503);
    }
    if (rejectSession) {
      return replyJson(request, {'error': 'unauthenticated'}, status: 401);
    }
    if (method == 'GET' && path == Routes.hostInfo) {
      return replyJson(request, {'error': 'forbidden'}, status: 403);
    }
    if (method == 'GET' && path == Routes.conversations) {
      return replyJson(request, {'conversations': <Object?>[]});
    }
    if (method == 'GET' && path == Routes.directConversations) {
      return replyJson(request, {'conversations': <Object?>[]});
    }
    if (method == 'GET' && path == Routes.ownAiAccounts) {
      return replyJson(request, <Object?>[]);
    }
    if (method == 'GET' && path == Routes.friends) {
      return replyJson(request, <Object?>[]);
    }

    final layoutPath = RegExp(r'^/api/v1/world/spaces/([^/]+)/layout$')
        .firstMatch(path);
    if (layoutPath != null) {
      final spaceId = layoutPath.group(1)!;
      if (method == 'GET') {
        final stored = layout;
        if (stored == null || spaceId != selfId) {
          return replyJson(request, {'error': 'not_found'}, status: 404);
        }
        return replyJson(request, stored);
      }
      if (method == 'PUT') {
        final json = (jsonDecode(body!) as Map).cast<String, Object?>();
        puts.add(json);
        final hold = holdPut;
        if (hold != null) await hold.future;
        final status = putStatus;
        if (status != null) {
          return replyJson(request, {'error': 'rejected'}, status: status);
        }
        if (spaceId != selfId) {
          return replyJson(request, {'error': 'not_found'}, status: 404);
        }
        final current = layout?['version'] as int? ?? 0;
        if (json['expectedVersion'] != current) {
          return replyJson(request, {'error': 'conflict'}, status: 409);
        }
        final next = <String, Object?>{
          ...json,
          'spaceId': selfId,
          'version': current + 1,
          'updatedAt': DateTime.now().toUtc().toIso8601String(),
        };
        layout = next;
        return replyJson(request, next);
      }
    }

    // 形象登记/启用：初次设置的第 2 步（选择你的形象）走这两条路由。
    if (method == 'POST' && path == Routes.worldAvatars) {
      final json = (jsonDecode(body!) as Map).cast<String, Object?>();
      return replyJson(request, {
        'avatarId': 'avatar-1',
        'ownerId': selfId,
        'kind': json['kind'],
        'modelId': json['modelId'],
        'profileRev': 1,
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
      });
    }
    final enable = RegExp(r'^/api/v1/world/avatars/([^/]+)/enable$')
        .firstMatch(path);
    if (method == 'POST' && enable != null) {
      return replyJson(request, {
        'avatarId': enable.group(1),
        'ownerId': selfId,
        'kind': 'vrm',
        'modelId': 'whale',
        'profileRev': 1,
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
      });
    }

    return replyJson(request, {'error': 'not_found'}, status: 404);
  }
}
