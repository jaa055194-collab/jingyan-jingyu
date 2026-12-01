import 'dart:async';
import 'dart:io';

import 'local_model_catalog.dart';

final class ModelDownloadException implements Exception {
  const ModelDownloadException([this.message = 'Model download failed']);

  final String message;

  @override
  String toString() => 'ModelDownloadException: $message';
}

bool _allowedHost(String host) {
  final normalized = host.toLowerCase();
  return normalized == 'huggingface.co' ||
      normalized.endsWith('.huggingface.co') ||
      normalized == 'hf.co' ||
      normalized.endsWith('.hf.co');
}

/// Validates one redirect without logging its signed query or user info.
Uri validateCatalogRedirect(Uri current, String location) {
  try {
    final next = current.resolve(location);
    if (next.scheme != 'https' ||
        !_allowedHost(next.host) ||
        next.userInfo.isNotEmpty ||
        next.hasFragment ||
        next.port != 443) {
      throw const ModelDownloadException('Rejected model redirect');
    }
    return next;
  } on ModelDownloadException {
    rethrow;
  } on Object {
    throw const ModelDownloadException('Invalid model redirect');
  }
}

/// Streams a pinned model without ambient proxy, cookies, host bearer tokens,
/// compression, automatic redirects or arbitrary caller URLs. The store still
/// enforces the exact delivered byte count and SHA-256 independently.
Future<Stream<List<int>>> streamCatalogModel(
  LocalModelSpec spec, {
  int fromByte = 0,
  HttpClient Function()? clientFactory,
  Duration absoluteTimeout = const Duration(minutes: 15),
}) async {
  validateLocalModelSpec(spec);
  if (fromByte != 0) {
    throw const ModelDownloadException('Download resume is not supported');
  }
  var uri = Uri.parse(spec.url);
  final makeClient = clientFactory ?? HttpClient.new;
  if (absoluteTimeout <= Duration.zero) {
    throw const ModelDownloadException('Invalid absolute download timeout');
  }
  HttpClient? activeClient;
  var streamReturned = false;
  final deadline = Timer(absoluteTimeout, () {
    activeClient?.close(force: true);
  });

  try {
    for (var redirect = 0; redirect < 4; redirect++) {
      final client = makeClient();
      activeClient = client;
      client.findProxy = (_) => 'DIRECT';
      client
        ..autoUncompress = false
        ..connectionTimeout = const Duration(seconds: 20)
        ..idleTimeout = const Duration(seconds: 30);
      try {
        final request = await client
            .getUrl(uri)
            .timeout(const Duration(seconds: 20));
        request
          ..followRedirects = false
          ..maxRedirects = 0
          ..persistentConnection = false;
        request.headers
          ..set(HttpHeaders.acceptHeader, 'application/octet-stream')
          ..set(HttpHeaders.acceptEncodingHeader, 'identity')
          ..set(HttpHeaders.userAgentHeader, 'Jingyu-Local-Model/1');
        final response = await request.close().timeout(
          const Duration(seconds: 20),
        );
        if (_isRedirect(response.statusCode)) {
          if (redirect == 3) {
            client.close(force: true);
            throw const ModelDownloadException('Too many model redirects');
          }
          final location = response.headers.value(HttpHeaders.locationHeader);
          if (location == null) {
            client.close(force: true);
            throw const ModelDownloadException('Redirect location missing');
          }
          uri = validateCatalogRedirect(uri, location);
          client.close(force: true);
          continue;
        }
        final encoding = response.headers.value(
          HttpHeaders.contentEncodingHeader,
        );
        if (response.statusCode != HttpStatus.ok ||
            (encoding != null && encoding.toLowerCase() != 'identity') ||
            response.contentLength > spec.sizeBytes ||
            (response.contentLength >= 0 &&
                response.contentLength != spec.sizeBytes)) {
          client.close(force: true);
          throw const ModelDownloadException('Rejected model response');
        }

        final controller = StreamController<List<int>>();
        late final StreamSubscription<List<int>> subscription;
        var finished = false;
        void finish() {
          if (finished) return;
          finished = true;
          deadline.cancel();
          client.close();
        }

        subscription = response
            .timeout(const Duration(seconds: 30))
            .listen(
              controller.add,
              onError: (Object _) {
                finish();
                if (!controller.isClosed) {
                  controller.addError(const ModelDownloadException());
                  controller.close();
                }
              },
              onDone: () {
                finish();
                if (!controller.isClosed) controller.close();
              },
              cancelOnError: true,
            );
        controller.onCancel = () async {
          deadline.cancel();
          await subscription.cancel();
          client.close(force: true);
        };
        streamReturned = true;
        return controller.stream;
      } on ModelDownloadException {
        client.close(force: true);
        rethrow;
      } on Object {
        client.close(force: true);
        throw const ModelDownloadException();
      }
    }
    throw const ModelDownloadException('Too many model redirects');
  } finally {
    if (!streamReturned) deadline.cancel();
  }
}

bool _isRedirect(int status) =>
    status == HttpStatus.movedPermanently ||
    status == HttpStatus.found ||
    status == HttpStatus.seeOther ||
    status == HttpStatus.temporaryRedirect ||
    status == HttpStatus.permanentRedirect;
