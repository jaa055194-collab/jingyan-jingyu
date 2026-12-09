import 'dart:io';

import 'package:client_flutter/features/model_center/local_model_catalog.dart';
import 'package:client_flutter/features/model_center/local_model_http.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('rejects a tampered catalog URL before creating an HTTP client', () async {
    // Break caught: turning the pinned downloader into an arbitrary-URL client.
    final original = localModelCatalog.single;
    final tampered = LocalModelSpec(
      id: original.id,
      displayName: original.displayName,
      url: 'https://example.com/model.gguf',
      sizeBytes: original.sizeBytes,
      sha256: original.sha256,
      license: original.license,
      contextSize: original.contextSize,
      recommendedThreads: original.recommendedThreads,
    );
    var clients = 0;

    await expectLater(
      streamCatalogModel(
        tampered,
        clientFactory: () {
          clients++;
          return HttpClient();
        },
      ),
      throwsA(isA<LocalModelCatalogException>()),
    );
    expect(clients, 0);
  });

  test('permits only bounded HTTPS Hugging Face redirect targets', () {
    // Break caught: redirecting a model request to loopback, HTTP or userinfo.
    final entry = Uri.parse(localModelCatalog.single.url);
    // The pinned entry lives on the mirror, and the mirror is intentionally not
    // a redirect-target allowlist entry: relative resolution must still land on
    // an allowlisted upstream host.
    final allowed = validateCatalogRedirect(
      entry.replace(host: 'huggingface.co'),
      '/download/file.gguf?signature=abc',
    );
    expect(
      allowed.toString(),
      'https://huggingface.co/download/file.gguf?signature=abc',
    );

    final cdn = validateCatalogRedirect(
      entry,
      'https://cas-bridge.xethub.hf.co/file?signature=abc',
    );
    expect(cdn.host, 'cas-bridge.xethub.hf.co');

    for (final rejected in [
      'http://huggingface.co/file',
      'https://127.0.0.1/file',
      'https://user:pass@huggingface.co/file',
      'https://huggingface.co:444/file',
      'https://example.com/file',
    ]) {
      expect(
        () => validateCatalogRedirect(entry, rejected),
        throwsA(isA<ModelDownloadException>()),
        reason: rejected,
      );
    }
  });

  test('accepts the mirror entry and its signed cas-bridge redirect', () {
    // Break caught: the mainland mirror's 302 to the signed CDN host being
    // rejected before any pinned byte flows, so 下载模型 never finished.
    final entry = Uri.parse(localModelCatalog.single.url);
    expect(entry.host, 'hf-mirror.com');

    final cdn = validateCatalogRedirect(
      entry,
      'https://cas-bridge.xethub.hf.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/'
      'resolve/9217f5db79a29953eb74d5343926648285ec7e67/'
      'qwen2.5-0.5b-instruct-q4_k_m.gguf'
      '?X-Amz-Signature=abc&X-Amz-Credential=def',
    );

    expect(cdn.scheme, 'https');
    expect(cdn.host, 'cas-bridge.xethub.hf.co');
    expect(cdn.port, 443);
    expect(cdn.userInfo, isEmpty);
  });

  test('absolute deadline stops a slow-drip response body', () async {
    // Break caught: one chunk per idle window keeping the download alive forever.
    final spec = localModelCatalog.single;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var serving = true;
    server.listen((request) async {
      try {
        request.response.contentLength = spec.sizeBytes;
        while (serving) {
          request.response.write([0]);
          await request.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      } on Object {
        // The deadline is expected to close the client connection.
      }
    });
    final transport = _LoopbackTransport(server);
    final watch = Stopwatch()..start();
    try {
      await HttpOverrides.runWithHttpOverrides(() async {
        final stream = await streamCatalogModel(
          spec,
          absoluteTimeout: const Duration(milliseconds: 80),
          clientFactory: HttpClient.new,
        );
        await expectLater(
          stream.drain<void>(),
          throwsA(isA<ModelDownloadException>()),
        );
      }, transport);
    } finally {
      serving = false;
      await server.close(force: true);
    }
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });
}

final class _LoopbackTransport extends HttpOverrides {
  _LoopbackTransport(this.server);

  final HttpServer server;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
}
