import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../accounts/db_authenticator.dart';
import 'moments_service.dart';

/// 由组合层实现：先校验动态可见性，再读取作者名下的有界图片字节。
typedef MomentImageBytes =
    Future<Result<({String mime, int size, String sha256, List<int> bytes})>>
    Function({required String viewerAccountId, required String momentId});

/// M·朋友圈（FR-26/FR-27）认证路由：身份只取 bearer principal，服务层再次
/// 校验账号活性与可见性；任何请求体里的 actor/owner 都会按非法字段 400 拒绝。
void mountMomentRoutes(
  Router router, {
  required MomentService moments,
  required AccountsDomain accounts,
  MomentImageBytes? imageBytes,
}) {
  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid moment input'),
  );
  HostResponse unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );

  String? validId(Object? value) {
    if (value is! String) return null;
    try {
      return validateId(value);
    } on FormatException {
      return null;
    }
  }

  Future<String?> actorId(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return null;
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    if ((await accounts.scope(bearer)).isErr) return null;
    final current = await accounts.authenticate(bearer);
    if (current == null ||
        current.accountId != principal.accountId ||
        current.deviceId != principal.deviceId) {
      return null;
    }
    return validId(principal.accountId);
  }

  bool emptyBody(HostRequest request) {
    final body = request.body;
    return body == null || (body is Map && body.isEmpty);
  }

  String? momentId(HostRequest request) =>
      validId(request.pathParams['momentId']);

  String? commentId(HostRequest request) =>
      validId(request.pathParams['commentId']);

  router.get(Routes.moments, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    if (request.body != null) return invalid();
    const allowed = {'afterSeq', 'limit', 'topic'};
    if (request.query.keys.any((key) => !allowed.contains(key))) {
      return invalid();
    }
    int? afterSeq;
    final rawAfter = request.query['afterSeq'];
    if (rawAfter != null) {
      afterSeq = int.tryParse(rawAfter);
      if (afterSeq == null || afterSeq < 0) return invalid();
    }
    var limit = 20;
    final rawLimit = request.query['limit'];
    if (rawLimit != null) {
      final parsed = int.tryParse(rawLimit);
      if (parsed == null) return invalid();
      limit = parsed;
    }
    final topic = request.query['topic'];
    return HostResponse.fromResult(
      await moments.feed(
        viewerAccountId: actor,
        afterSeq: afterSeq,
        limit: limit,
        topic: topic,
      ),
    );
  });

  router.get(Routes.momentAttachment, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final moment = momentId(request);
    if (moment == null ||
        request.body != null ||
        request.query.isNotEmpty ||
        request.headers.containsKey('transfer-encoding')) {
      return invalid();
    }
    final read = imageBytes;
    if (read == null) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'Moment attachment not found'),
      );
    }
    final result = await read(viewerAccountId: actor, momentId: moment);
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final image = result.value;
    return HostResponse(
      200,
      json: <String, Object?>{
        'mime': image.mime,
        'size': image.size,
        'sha256': image.sha256,
        'dataBase64': base64Encode(image.bytes),
      },
      headers: const <String, String>{
        'Cache-Control': 'no-store',
        'X-Content-Type-Options': 'nosniff',
      },
    );
  });

  router.post(Routes.moments, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    if (request.query.isNotEmpty) return invalid();
    final body = request.jsonObject().valueOrNull;
    if (body == null) return invalid();
    const required = {'text', 'visibility'};
    const allowed = {'text', 'visibility', 'topics', 'clientMomentId'};
    if (!required.every(body.containsKey) ||
        body.keys.any((key) => !allowed.contains(key)) ||
        body['text'] is! String ||
        body['visibility'] is! String ||
        (body['clientMomentId'] != null && body['clientMomentId'] is! String)) {
      return invalid();
    }
    final rawTopics = body['topics'];
    List<String> topics = [];
    if (rawTopics != null) {
      if (rawTopics is! List || rawTopics.any((value) => value is! String)) {
        return invalid();
      }
      topics = [for (final value in rawTopics) value as String];
    }
    return HostResponse.fromResult(
      await moments.publish(
        authorAccountId: actor,
        text: body['text'] as String,
        visibility: body['visibility'] as String,
        topics: topics,
        clientMomentId: body['clientMomentId'] as String?,
      ),
    );
  });

  router.delete(Routes.moment, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final moment = momentId(request);
    if (moment == null || !emptyBody(request) || request.query.isNotEmpty) {
      return invalid();
    }
    return HostResponse.fromResult(
      await moments.deleteMoment(actorAccountId: actor, momentId: moment),
    );
  });

  router.post(Routes.momentLikes, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final moment = momentId(request);
    if (moment == null || !emptyBody(request) || request.query.isNotEmpty) {
      return invalid();
    }
    return HostResponse.fromResult(
      await moments.like(actorAccountId: actor, momentId: moment),
    );
  });

  router.delete(Routes.momentLikes, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final moment = momentId(request);
    if (moment == null || !emptyBody(request) || request.query.isNotEmpty) {
      return invalid();
    }
    return HostResponse.fromResult(
      await moments.unlike(actorAccountId: actor, momentId: moment),
    );
  });

  router.get(Routes.momentComments, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final moment = momentId(request);
    if (moment == null || request.body != null || request.query.isNotEmpty) {
      return invalid();
    }
    return HostResponse.fromResult(
      await moments.listComments(actorAccountId: actor, momentId: moment),
    );
  });

  router.post(Routes.momentComments, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final moment = momentId(request);
    if (moment == null || request.query.isNotEmpty) return invalid();
    final body = request.jsonObject().valueOrNull;
    if (body == null || body.length != 1 || body['text'] is! String) {
      return invalid();
    }
    return HostResponse.fromResult(
      await moments.addComment(
        actorAccountId: actor,
        momentId: moment,
        text: body['text'] as String,
      ),
    );
  });

  router.delete(Routes.momentComment, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final moment = momentId(request);
    final comment = commentId(request);
    if (moment == null ||
        comment == null ||
        !emptyBody(request) ||
        request.query.isNotEmpty) {
      return invalid();
    }
    return HostResponse.fromResult(
      await moments.deleteComment(
        actorAccountId: actor,
        momentId: moment,
        commentId: comment,
      ),
    );
  });
}

/// 动态域模块：只负责登记路由；服务与密钥由宿主装配提供。
final class MomentsModule extends HostModule {
  MomentsModule({
    required this.moments,
    required this.accounts,
    this.imageBytes,
  });

  final MomentService moments;
  final AccountsDomain accounts;
  final MomentImageBytes? imageBytes;

  @override
  String get name => 'moments';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  void mount(Router router) => mountMomentRoutes(
    router,
    moments: moments,
    accounts: accounts,
    imageBytes: imageBytes,
  );
}
