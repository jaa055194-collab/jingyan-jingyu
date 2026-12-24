import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// One fully validated differential-sync page (M2 双游标原子入快照).
///
/// The host can prove deleted/hidden sequence holes ([deletedSeqs] and
/// [nextAfterSeq]), replay edit/recall revisions newer than the client's
/// revision cursor ([revisions]), report the history visibility floor
/// ([firstVisibleSeq]) and the account merged read bound ([accountReadSeq]).
/// Everything the page covers is handed over exactly once so the receiver can
/// commit rows, both cursors, applied revisions and pending revisions in a
/// single persistence checkpoint. Older hosts simply leave the optional
/// fields empty: [revisions] is empty and [accountReadSeq]/[firstVisibleSeq]
/// are null. [revisionCursor] is the revision the next request must resume
/// after (the highest revision in this page, or the incoming cursor when the
/// page carries no revisions).
class SyncPage {
  const SyncPage({
    required this.conversationId,
    required this.messages,
    required this.deletedSeqs,
    required this.nextAfterSeq,
    required this.revisions,
    required this.revisionCursor,
    required this.firstVisibleSeq,
    required this.accountReadSeq,
  });

  final String conversationId;
  final List<MessageEventFrame> messages;
  final List<int> deletedSeqs;
  final int? nextAfterSeq;
  final List<MessageEventFrame> revisions;
  final int revisionCursor;
  final int? firstVisibleSeq;
  final int? accountReadSeq;
}

/// HTTP adapter for the currently implemented host routes. WebSocket frames use
/// the shared strict codec, while HTTP sync is retained when stream is absent.
class HostConnection {
  HostConnection(this.base, this._token, {this.onUnauthorized});
  final Uri base;
  String _token;
  final Future<bool> Function()? onUnauthorized;
  void updateAccessToken(String token) {
    _token = token;
  }

  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10);
  WebSocket? socket;
  Uri route(String path, [Map<String, String>? query]) =>
      base.replace(path: path, queryParameters: query, fragment: '');
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    // Opt in only for routes whose successful response has no JSON entity.
    bool allowEmptySuccess = false,
  }) async {
    final decoded = await _requestJson(
      method,
      path,
      body: body,
      query: query,
      retryAuthentication: retryAuthentication,
      allowEmptySuccess: allowEmptySuccess,
    );
    if (decoded is! Map<String, dynamic>) throw const FormatException('宿主响应无效');
    return decoded.cast<String, Object?>();
  }

  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    final decoded = await _requestJson(
      method,
      path,
      body: body,
      query: query,
      retryAuthentication: retryAuthentication,
    );
    if (decoded is! List) throw const FormatException('宿主列表响应无效');
    return List<Object?>.unmodifiable(decoded);
  }

  /// One explicit request with a response byte limit and exact HTTP success
  /// status. No redirect, auth renewal or retry; a write may already be applied
  /// when its response fails validation or times out.
  Future<Map<String, Object?>> requestBoundedObject(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    required int maxResponseBytes,
    required int expectedStatus,
    HostReadCancellation? cancellation,
  }) => _getBoundedJson(
    path,
    method: method,
    body: body,
    query: query,
    maxResponseBytes: maxResponseBytes,
    expectedStatus: expectedStatus,
    cancellation: cancellation,
  );

  /// A one-shot GET with a wire-body limit, before UTF-8 or JSON decoding.
  /// Explicit media reads never renew/replay authentication or follow redirects.
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) => _getBoundedJson(
    path,
    maxResponseBytes: maxResponseBytes,
    cancellation: cancellation,
  );

  /// The same one-shot bounded read with separately encoded query parameters.
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) => _getBoundedJson(
    path,
    query: query,
    maxResponseBytes: maxResponseBytes,
    cancellation: cancellation,
  );

  /// Opens one authenticated server-sent-event stream without redirect or
  /// authentication replay. Closing the returned stream only unsubscribes the
  /// client; it never issues a run/tool cancellation.
  Future<Stream<String>> openTextEventStream(
    String path, {
    Map<String, String>? query,
  }) async {
    final attemptedToken = _token;
    final request = await client
        .openUrl('GET', route(path, query))
        .timeout(const Duration(seconds: 15));
    request
      ..followRedirects = false
      ..headers.set(HttpHeaders.authorizationHeader, 'Bearer $attemptedToken')
      ..headers.set(HttpHeaders.acceptHeader, 'text/event-stream')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache')
      ..headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final response = await request.close().timeout(const Duration(seconds: 15));
    final mediaType = response.headers.contentType?.mimeType.toLowerCase();
    if (response.statusCode != HttpStatus.ok ||
        mediaType != 'text/event-stream') {
      try {
        await response.drain<void>();
      } on Object {
        // Only the status/media type crosses this boundary; upstream text does
        // not become an Agent UI error or log entry.
      }
      final code = switch (response.statusCode) {
        400 => FailureCode.invalidArgument,
        401 => FailureCode.unauthenticated,
        403 => FailureCode.forbidden,
        404 => FailureCode.notFound,
        409 => FailureCode.conflict,
        429 => FailureCode.rateLimited,
        _ => FailureCode.unavailable,
      };
      throw HostRequestException(
        Failure(code, 'Agent 事件流不可用 (${response.statusCode})'),
      );
    }
    return response.transform(utf8.decoder);
  }

  /// One authenticated GET whose raw response body is handed to the caller.
  ///
  /// The in-app updater streams this body straight to disk, so it must not be
  /// JSON-decoded, redirected or replayed with a renewed token. A non-200
  /// response is drained and mapped to a [HostRequestException] with the same
  /// failure classification the JSON routes use.
  Future<HttpClientResponse> openDownload(String path) async {
    final request = await client
        .openUrl('GET', route(path))
        .timeout(const Duration(seconds: 15));
    request
      ..followRedirects = false
      ..headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token')
      ..headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final response = await request.close().timeout(const Duration(seconds: 15));
    if (response.statusCode == HttpStatus.ok) return response;
    final code = switch (response.statusCode) {
      400 => FailureCode.invalidArgument,
      401 => FailureCode.unauthenticated,
      403 => FailureCode.forbidden,
      404 => FailureCode.notFound,
      _ => FailureCode.unavailable,
    };
    try {
      await response.drain<void>();
    } on Object {
      // The failure classification matters; the body does not.
    }
    throw HostRequestException(
      Failure(code, '安装包下载失败 (${response.statusCode})'),
    );
  }

  /// One authenticated GET whose raw body is handed to the caller in bounded
  /// pieces (no JSON decoding, no redirect, no authentication replay).
  ///
  /// [onHeaders] sees the lower-cased response headers before any body byte, so
  /// the caller can reject a response without reading it; a non-2xx response is
  /// drained and mapped to [HostRequestException] like the JSON routes.
  /// [maxResponseBytes] bounds the whole body. [idleTimeout] restarts on every
  /// received piece (a transfer that keeps moving is not cut off; a stalled one
  /// is), and [totalTimeout] additionally bounds the whole exchange.
  Future<void> streamBoundedBinary(
    String path, {
    Map<String, String>? query,
    required int maxResponseBytes,
    Duration idleTimeout = const Duration(seconds: 15),
    Duration? totalTimeout,
    HostReadCancellation? cancellation,
    required void Function(Map<String, String> headers) onHeaders,
    required Future<void> Function(List<int> chunk) onData,
  }) async {
    if (maxResponseBytes < 1) {
      throw ArgumentError.value(maxResponseBytes, 'maxResponseBytes');
    }
    final stop = cancellation ?? HostReadCancellation();
    stop._check();
    if (stop._signal != null) throw StateError('Read already started');
    final signal = Completer<void>();
    stop._signal = signal;

    Future<void> transfer() async {
      final request = await client.openUrl('GET', route(path, query));
      if (stop._cancelled) {
        request.done.ignore();
        request.abort(HostReadCancellation._error);
        throw HostReadCancellation._error;
      }
      request
        ..followRedirects = false
        ..headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..headers.set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..headers.set(HttpHeaders.acceptHeader, 'application/octet-stream');
      stop._abort = () => request.abort(HostReadCancellation._error);
      final response = await request.close().timeout(idleTimeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final failure = HostRequestException(
          Failure(
            _failureCodeForStatus(response.statusCode),
            '宿主请求失败 (${response.statusCode})',
          ),
        );
        try {
          await response.drain<void>();
        } on Object {
          // The failure classification matters; the body does not.
        }
        throw failure;
      }
      final encoding = response.headers.value(
        HttpHeaders.contentEncodingHeader,
      );
      if ((encoding != null && encoding.toLowerCase() != 'identity') ||
          response.contentLength > maxResponseBytes) {
        await response.listen(null).cancel();
        throw const FormatException('宿主响应过大或编码不受支持');
      }
      final headers = <String, String>{};
      response.headers.forEach(
        (name, values) => headers[name.toLowerCase()] = values.join(','),
      );
      try {
        onHeaders(headers);
      } on Object {
        await response.listen(null).cancel();
        rethrow;
      }
      final chunks = StreamIterator<List<int>>(response);
      stop._abort = () => chunks.cancel().ignore();
      var received = 0;
      try {
        while (await chunks.moveNext().timeout(idleTimeout)) {
          stop._check();
          final chunk = chunks.current;
          if (chunk.length > maxResponseBytes - received) {
            throw const FormatException('宿主响应过大');
          }
          received += chunk.length;
          await onData(chunk);
        }
        stop._check();
      } finally {
        await chunks.cancel();
      }
    }

    try {
      final body = Future.any<void>([
        transfer(),
        signal.future.then<void>((_) => throw HostReadCancellation._error),
      ]);
      if (totalTimeout == null) {
        await body;
      } else {
        await body.timeout(
          totalTimeout,
          onTimeout: () {
            stop.cancel();
            throw TimeoutException('宿主响应超时');
          },
        );
      }
    } finally {
      stop._abort = null;
      if (!signal.isCompleted) signal.complete();
    }
  }

  static FailureCode _failureCodeForStatus(int status) => switch (status) {
    400 => FailureCode.invalidArgument,
    401 => FailureCode.unauthenticated,
    403 => FailureCode.forbidden,
    404 => FailureCode.notFound,
    409 => FailureCode.conflict,
    429 => FailureCode.rateLimited,
    _ => FailureCode.unavailable,
  };

  Future<Map<String, Object?>> _getBoundedJson(
    String path, {
    String method = 'GET',
    Map<String, Object?>? body,
    Map<String, String>? query,
    required int maxResponseBytes,
    int? expectedStatus,
    HostReadCancellation? cancellation,
  }) async {
    if (maxResponseBytes < 1) {
      throw ArgumentError.value(maxResponseBytes, 'maxResponseBytes');
    }
    final stop = cancellation ?? HostReadCancellation();
    stop._check();
    if (stop._signal != null) throw StateError('Read already started');
    final signal = Completer<void>();
    stop._signal = signal;
    try {
      final decoded =
          await Future.any<Object?>([
            _requestJson(
              method,
              path,
              body: body,
              query: query,
              retryAuthentication: false,
              maxResponseBytes: maxResponseBytes,
              expectedStatus: expectedStatus,
              cancellation: stop,
            ),
            signal.future.then<Object?>(
              (_) => throw HostReadCancellation._error,
            ),
          ]).timeout(
            const Duration(seconds: 15),
            onTimeout: () {
              stop.cancel();
              throw TimeoutException('宿主响应超时');
            },
          );
      stop._check();
      if (decoded is! Map<String, Object?>) {
        throw const FormatException('宿主响应无效');
      }
      return decoded;
    } finally {
      stop._abort = null;
      if (!signal.isCompleted) signal.complete();
    }
  }

  Future<Object?> _requestJson(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
    int? maxResponseBytes,
    int? expectedStatus,
    HostReadCancellation? cancellation,
  }) async {
    final attemptedToken = _token;
    // The image provider transport allows 60s; retain the ordinary 15s budget
    // for every other route while allowing one explicit generation to finish.
    final requestTimeout =
        method == 'POST' &&
            path.startsWith('/api/v1/ai-profiles/') &&
            path.endsWith('/image-generations')
        ? const Duration(seconds: 75)
        : const Duration(seconds: 15);
    final opening = client.openUrl(method, route(path, query));
    final req = cancellation == null
        ? await opening.timeout(requestTimeout)
        : await opening;
    if (cancellation?._cancelled == true) {
      // A cancelled caller may have been waiting for a socket. Abort it
      // without sending the request as soon as Dart hands it to us.
      req.done.ignore();
      req.abort(HostReadCancellation._error);
      throw HostReadCancellation._error;
    }
    req.followRedirects = false;
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $attemptedToken');
    req.headers.contentType = ContentType.json;
    if (cancellation != null) {
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      cancellation._abort = () => req.abort(HostReadCancellation._error);
    }
    if (body != null) req.write(jsonEncode(body));
    final closing = req.close();
    final response = cancellation == null
        ? await closing.timeout(requestTimeout)
        : await closing;
    final text = maxResponseBytes == null
        ? await response.transform(utf8.decoder).join().timeout(requestTimeout)
        : await _boundedText(response, maxResponseBytes, cancellation!);
    var renewalFailed = false;
    if (response.statusCode == 401 &&
        retryAuthentication &&
        onUnauthorized != null) {
      final renewed = _token != attemptedToken || await onUnauthorized!();
      renewalFailed = !renewed;
      if (renewed) {
        return _requestJson(
          method,
          path,
          body: body,
          query: query,
          retryAuthentication: false,
          allowEmptySuccess: allowEmptySuccess,
        );
      }
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      ErrorCode? code;
      Map<Object?, Object?>? errorBody;
      try {
        final body = jsonDecode(text);
        if (body is Map && body['error'] is String) {
          final parsed = ErrorCode.tryParse(body['error'] as String);
          if (parsed?.httpStatus == response.statusCode) code = parsed;
          errorBody = body;
        }
      } on FormatException {
        // A proxy may return HTML; retain the HTTP failure classification.
      }
      final failureCode = code == null
          ? switch (response.statusCode) {
              400 => FailureCode.invalidArgument,
              401 => FailureCode.unauthenticated,
              403 => FailureCode.forbidden,
              404 => FailureCode.notFound,
              409 => FailureCode.conflict,
              429 => FailureCode.rateLimited,
              _ => FailureCode.unavailable,
            }
          : FailureCode.values.byName(code.name);
      final details = <String, Object?>{
        if (renewalFailed && failureCode == FailureCode.unauthenticated)
          'authenticationRenewalFailed': true,
        // AC-12's host response intentionally exposes only these two sanitized
        // policy details. Copy neither prompt text nor provider diagnostics.
        if (errorBody?['category'] is String)
          'category': errorBody!['category'] as String,
        if (errorBody?['dailyCap'] is int)
          'dailyCap': errorBody!['dailyCap'] as int,
        // R3/W5: 固定交互动作/门/入室的机器可读拒绝字段（白名单、只读原始值，
        // 由各 DTO 再做类型/取值校验）。绝不透传 error 之外的正文/路径/token。
        for (final key in const [
          'reason',
          'state',
          'claimId',
          'slotId',
          'objectId',
          'action',
          'landing',
          'duplicate',
        ])
          if (errorBody?[key] != null) key: errorBody![key],
        if (errorBody?['objectRevision'] is int)
          'objectRevision': errorBody!['objectRevision'] as int,
        if (errorBody?['layoutVersion'] is int)
          'layoutVersion': errorBody!['layoutVersion'] as int,
        // R3/E1 PR2 Q5: an import mapping version above the host's max needs an
        // explicit copy confirmation. Only these two bounded scalars are
        // surfaced (bool / int), never any other body field.
        if (errorBody?['willCreateCopy'] is bool)
          'willCreateCopy': errorBody!['willCreateCopy'] as bool,
        if (errorBody?['mappingVersion'] is int)
          'mappingVersion': errorBody!['mappingVersion'] as int,
      };
      throw HostRequestException(
        Failure(
          failureCode,
          '宿主请求失败 (${response.statusCode})',
          details: details,
        ),
      );
    }
    if (expectedStatus != null && response.statusCode != expectedStatus) {
      throw const FormatException('宿主响应状态未知');
    }
    if (allowEmptySuccess && text.isEmpty) return <String, Object?>{};
    return jsonDecode(text);
  }

  static Future<String> _boundedText(
    HttpClientResponse response,
    int limit,
    HostReadCancellation stop,
  ) async {
    // Do not accept compressed bodies: checking Content-Length alone would
    // not bound the bytes the decoder actually receives.
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    if (stop._cancelled ||
        response.contentLength > limit ||
        (encoding != null && encoding.toLowerCase() != 'identity')) {
      await response.listen(null).cancel();
      stop._check();
      throw const FormatException('宿主响应过大或编码不受支持');
    }
    final chunks = StreamIterator<List<int>>(response);
    stop._abort = () => chunks.cancel().ignore();
    final body = BytesBuilder(copy: false);
    try {
      while (await chunks.moveNext()) {
        stop._check();
        final chunk = chunks.current;
        if (chunk.length > limit - body.length) {
          throw const FormatException('宿主响应过大');
        }
        body.add(chunk);
      }
      stop._check();
      return utf8.decode(body.takeBytes());
    } finally {
      await chunks.cancel();
    }
  }

  Future<Result<void>> submit(OutboxSubmission item) async {
    final result = await submitMessage(item);
    if (result.isOk) return const Ok(null);
    return Err(result.failureOrNull!);
  }

  /// The same submit, keeping the canonical row the host returns with its
  /// acknowledgement. The acknowledgement only proves acceptance; the row lets
  /// the caller merge the message locally without a second history read. A host
  /// that answers without a usable row yields null and the caller falls back to
  /// the ordinary sync.
  Future<Result<MessageEventFrame?>> submitMessage(
    OutboxSubmission item,
  ) async {
    try {
      final response = await request(
        'POST',
        Routes.messages.replaceAll(
          '{conversationId}',
          Uri.encodeComponent(item.conversationId),
        ),
        body: item.payload,
      );
      final raw = response['message'];
      if (raw is! Map) return const Ok(null);
      try {
        return Ok(decodeMessage(Map<String, Object?>.from(raw)));
      } on FormatException {
        // An accepted send stays accepted; the next sync reads the row back.
        return const Ok(null);
      }
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.unauthenticated) {
        return const Err(Failure(FailureCode.unavailable, '需要重新验证登录，消息保留待发送'));
      }
      return Err(error.failure);
    } on HttpException {
      return const Err(Failure(FailureCode.unavailable, '宿主暂不可用'));
    } on SocketException {
      return const Err(Failure(FailureCode.unavailable, '离线'));
    } on FormatException {
      return const Err(Failure(FailureCode.internal, '宿主响应无效'));
    }
  }

  MessageEventFrame decodeMessage(Map<String, Object?> payload) {
    final decoded = decodeFrameMap({
      'v': protocolVersion,
      'type': FrameType.messageEvent.wire,
      'id': payload['messageId'],
      'at': payload['sentAt'],
      'payload': payload,
    });
    if (!decoded.isOk || decoded.value is! MessageEventFrame) {
      throw const FormatException('消息响应无效');
    }
    return decoded.value as MessageEventFrame;
  }

  /// Validate each page before applying its authorized floor or any rows.
  /// Legacy hosts can omit the floor; they still have to send contiguous rows.
  ///
  /// Each validated page is handed over exactly once as a [SyncPage] —
  /// including a page with no visible row — so the receiver can merge its rows,
  /// its recorded deletions, its scanned cursor, its applied/pending revisions
  /// and the revision cursor in ONE persistence checkpoint (M2). [revisionAfter]
  /// is this conversation's revision cursor, which lets a host send only
  /// revisions newer than what was already merged; the returned page carries
  /// the cursor to resume from on the next page/request.
  Future<void> sync(
    SyncRequestFrame frame,
    Future<void> Function(SyncPage page) applyPage, {
    int revisionAfter = 0,
    void Function()? checkActive,
  }) async {
    var after = frame.afterSeq;
    var revisionCursor = revisionAfter;
    while (true) {
      checkActive?.call();
      final page = await request(
        'GET',
        Routes.sync.replaceAll(
          '{conversationId}',
          Uri.encodeComponent(frame.conversationId),
        ),
        // `readState=1` 是新客户端的能力声明：旧宿主忽略它，旧客户端不传时
        // 响应保持原字段集合（P2-01）。
        query: {
          'afterSeq': '$after',
          'afterRevision': '$revisionCursor',
          'readState': '1',
        },
      );
      checkActive?.call();
      final floor = page['firstVisibleSeq'];
      final rows = page['messages'];
      final hasMore = page['hasMore'];
      final scannedCursor = page['nextAfterSeq'];
      final accountReadRaw = page['accountReadSeq'];
      if ((page.containsKey('firstVisibleSeq') &&
              (floor is! int || floor < 1)) ||
          (page.containsKey('nextAfterSeq') &&
              (scannedCursor is! int || scannedCursor < after)) ||
          (page.containsKey('accountReadSeq') &&
              (accountReadRaw is! int || accountReadRaw < 0)) ||
          rows is! List ||
          hasMore is! bool ||
          (hasMore && scannedCursor is int && scannedCursor == after) ||
          (hasMore && rows.isEmpty && scannedCursor == null)) {
        throw const FormatException('差集响应无效');
      }

      var next = after;
      if (floor is int && floor - 1 > next) {
        next = floor - 1;
      }
      if (scannedCursor is int && scannedCursor < next) {
        throw const FormatException('差集响应无效');
      }
      // Recorded deletions fill real sequence holes: strictly ascending, after
      // the current position and never past the scanned upper bound.
      final deleted = <int>[];
      if (page.containsKey('deletedSeqs')) {
        final rawDeleted = page['deletedSeqs'];
        if (rawDeleted is! List) {
          throw const FormatException('差集响应无效');
        }
        for (final value in rawDeleted) {
          if (value is! int || value < 1) {
            throw const FormatException('差集响应无效');
          }
          deleted.add(value);
        }
        deleted.sort();
        for (var i = 0; i < deleted.length; i++) {
          if (deleted[i] <= next ||
              (i > 0 && deleted[i] == deleted[i - 1]) ||
              (scannedCursor is int && deleted[i] > scannedCursor)) {
            throw const FormatException('差集响应无效');
          }
        }
      }
      final messages = <MessageEventFrame>[];
      var deletedIndex = 0;
      for (final row in rows) {
        if (row is! Map<String, Object?>) {
          throw const FormatException('消息响应无效');
        }
        final message = decodeMessage(row);
        // 已证明删除的序号也要算进连续判定：缺号只能由删除记录解释。
        while (deletedIndex < deleted.length &&
            deleted[deletedIndex] < message.seq) {
          final deletedSeq = deleted[deletedIndex];
          if (scannedCursor == null && deletedSeq != next + 1) {
            throw const FormatException('差集会话或序号不匹配');
          }
          next = deletedSeq;
          deletedIndex++;
        }
        if (message.conversationId != frame.conversationId ||
            message.seq <= next ||
            (scannedCursor == null && message.seq != next + 1) ||
            (scannedCursor is int && message.seq > scannedCursor)) {
          throw const FormatException('差集会话或序号不匹配');
        }
        // Parsed numeric overflow can be non-finite; the snapshot cannot
        // encode it. Reject the entire page before applying its floor or rows.
        try {
          jsonEncode(message.body);
        } on JsonUnsupportedObjectError {
          throw const FormatException('消息正文无效');
        }
        messages.add(message);
        next = message.seq;
      }
      while (deletedIndex < deleted.length) {
        final deletedSeq = deleted[deletedIndex++];
        if (scannedCursor == null && deletedSeq != next + 1) {
          throw const FormatException('差集会话或序号不匹配');
        }
        next = deletedSeq;
      }

      // Revisions are merged only after the page rows exist in the cache.
      final revisions = <MessageEventFrame>[];
      if (page.containsKey('revisions')) {
        final rawRevisions = page['revisions'];
        if (rawRevisions is! List) {
          throw const FormatException('差集响应无效');
        }
        var lastRevision = 0;
        for (final raw in rawRevisions) {
          if (raw is! Map<String, Object?>) {
            throw const FormatException('修订响应无效');
          }
          final revision = decodeMessage(raw);
          if (revision.conversationId != frame.conversationId ||
              revision.revision < 1 ||
              revision.revision < lastRevision) {
            throw const FormatException('修订响应无效');
          }
          try {
            jsonEncode(revision.body);
          } on JsonUnsupportedObjectError {
            throw const FormatException('消息正文无效');
          }
          revisions.add(revision);
          lastRevision = revision.revision;
        }
      }

      // One handoff per validated page: the receiver commits the rows, the
      // deleted/scanned seq cursor, the applied and pending revisions and the
      // revision cursor in a single checkpoint (M2), so a restart can never
      // observe one cursor without the state it covers.
      await applyPage(
        SyncPage(
          conversationId: frame.conversationId,
          messages: List<MessageEventFrame>.unmodifiable(messages),
          deletedSeqs: List<int>.unmodifiable(deleted),
          nextAfterSeq: scannedCursor is int ? scannedCursor : null,
          revisions: List<MessageEventFrame>.unmodifiable(revisions),
          revisionCursor:
              revisions.isNotEmpty && revisions.last.revision > revisionCursor
              ? revisions.last.revision
              : revisionCursor,
          firstVisibleSeq: floor is int ? floor : null,
          accountReadSeq: accountReadRaw is int ? accountReadRaw : null,
        ),
      );
      if (revisions.isNotEmpty && revisions.last.revision > revisionCursor) {
        revisionCursor = revisions.last.revision;
      }
      if (!hasMore) return;
      after = scannedCursor is int ? scannedCursor : next;
    }
  }

  /// Reads visible rows strictly after [afterSeq] without advancing any local
  /// cursor. Used to backfill rows an older build skipped below its committed
  /// cursor; the host still applies this account's visibility floor and flash
  /// filtering, so the backfill never leaves the authorized history.
  Future<List<MessageEventFrame>> fetchVisibleRows(
    String conversationId, {
    required int afterSeq,
    required int limit,
  }) async {
    if (limit < 1 || limit > 1000) {
      throw ArgumentError.value(limit, 'limit', 'must be within 1..1000');
    }
    final page = await request(
      'GET',
      Routes.sync.replaceAll(
        '{conversationId}',
        Uri.encodeComponent(conversationId),
      ),
      query: {'afterSeq': '$afterSeq', 'limit': '$limit'},
    );
    final rows = page['messages'];
    if (rows is! List) throw const FormatException('消息响应无效');
    final result = <MessageEventFrame>[];
    for (final row in rows) {
      if (row is! Map<String, Object?>) {
        throw const FormatException('消息响应无效');
      }
      final message = decodeMessage(row);
      if (message.conversationId != conversationId || message.seq <= afterSeq) {
        throw const FormatException('差集会话或序号不匹配');
      }
      result.add(message);
    }
    return result;
  }

  /// Opens the host event stream. [receive] gets every frame the shared strict
  /// codec understands; [onUndecoded] gets the parsed envelope of a text frame
  /// the codec rejects, so a frame type this build does not know yet can still
  /// be handled by wire name without weakening the decoder itself.
  Future<void> connectStream(
    void Function(Frame) receive,
    void Function() disconnected, {
    void Function(Map<String, Object?> envelope)? onUndecoded,
  }) async {
    final uri = route(Routes.stream)
        .replace(scheme: base.scheme == 'https' ? 'wss' : 'ws');
    final open = await WebSocket.connect(
      uri.toString(),
      headers: {HttpHeaders.authorizationHeader: 'Bearer $_token'},
    ).timeout(const Duration(seconds: 10));
    socket = open;
    open.pingInterval = const Duration(seconds: 20);
    open.listen(
      (raw) {
        if (raw is! String) return;
        final result = decodeFrame(raw);
        if (result.isOk) {
          receive(result.value);
          return;
        }
        final envelope = _envelopeOf(raw);
        if (envelope != null) onUndecoded?.call(envelope);
      },
      onDone: disconnected,
      onError: (Object _) => disconnected(),
    );
  }

  /// True while this connection's event stream is usable.
  bool get streamOpen => socket?.readyState == WebSocket.open;

  /// Sends one frame on the open event stream; a closed or broken stream drops
  /// it, since the caller reconnects and re-syncs over HTTP instead.
  void sendStreamFrame(Frame frame) {
    final open = socket;
    if (open == null || open.readyState != WebSocket.open) return;
    try {
      open.add(encodeFrame(frame));
    } on Object {
      // The disconnect callback owns recovery; a write race is not an error.
    }
  }

  /// Closes only the event stream, keeping the HTTP session usable.
  Future<void> closeStream() async {
    final open = socket;
    socket = null;
    if (open == null) return;
    try {
      await open.close();
    } on Object {
      // An already broken socket needs no further teardown.
    }
  }

  static Map<String, Object?>? _envelopeOf(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final envelope = Map<String, Object?>.from(decoded);
      final type = envelope['type'];
      final payload = envelope['payload'];
      if (type is! String || type.isEmpty) return null;
      if (payload != null && payload is! Map) return null;
      return envelope;
    } on FormatException {
      return null;
    }
  }

  Future<void> close() async {
    await socket?.close();
    client.close(force: true);
  }
}

/// Cancels one bounded read without closing the rest of the host session.
class HostReadCancellation {
  static const _error = HttpException('读取已取消');
  Completer<void>? _signal;
  void Function()? _abort;
  bool _cancelled = false;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _abort?.call();
    final signal = _signal;
    if (signal != null && !signal.isCompleted) signal.complete();
  }

  void _check() {
    if (_cancelled) throw _error;
  }
}

class HostRequestException implements Exception {
  const HostRequestException(this.failure);
  final Failure failure;
  @override
  String toString() => failure.message;
}

class OutboxSubmission {
  const OutboxSubmission(this.conversationId, this.payload);
  final String conversationId;
  final Map<String, Object?> payload;
}
