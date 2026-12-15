import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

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
      final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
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
        await body.timeout(totalTimeout, onTimeout: () {
          stop.cancel();
          throw TimeoutException('宿主响应超时');
        });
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
  Future<Result<MessageEventFrame?>> submitMessage(OutboxSubmission item) async {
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
  /// Each validated page is handed over exactly once — including a page with
  /// no visible row — so the receiver can merge its rows, its recorded deletions
  /// and the page's scanned cursor in one checkpoint. [deletedSeqs] are sequence
  /// numbers the host proved deleted (a departed account leaves real holes in a
  /// retained group); they advance the cursor without a row to merge.
  /// [applyRevisions] merges edit/recall rows for messages the cache already
  /// holds (P1-03); [revisionAfter] is this conversation's revision cursor,
  /// which lets a host send only revisions newer than what was already merged.
  /// [applyAccountRead] receives the optional account+conversation merged read
  /// upper bound (P2-01) that a newer host sends with every page; an older host
  /// omits the field and the callback is simply never called.
  Future<void> sync(
    SyncRequestFrame frame,
    Future<void> Function(
      List<MessageEventFrame> messages, {
      int? nextAfterSeq,
      List<int> deletedSeqs,
    })
    applyPage, {
    Future<void> Function(int firstVisibleSeq)? applyHistoryFloor,
    Future<void> Function(int accountReadSeq)? applyAccountRead,
    Future<void> Function(List<MessageEventFrame> rows)? applyRevisions,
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
      if (floor is int && applyHistoryFloor != null && floor - 1 > next) {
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

      if (floor is int && applyHistoryFloor != null) {
        await applyHistoryFloor(floor);
      }
      await applyPage(
        messages,
        nextAfterSeq: scannedCursor is int ? scannedCursor : null,
        deletedSeqs: deleted,
      );
      if (accountReadRaw is int && applyAccountRead != null) {
        await applyAccountRead(accountReadRaw);
      }
      // Revisions are merged only after the page rows exist in the cache.
      if (revisions.isNotEmpty && applyRevisions != null) {
        await applyRevisions(revisions);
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
