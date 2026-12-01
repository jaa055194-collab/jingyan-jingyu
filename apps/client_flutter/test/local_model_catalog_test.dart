import 'package:client_flutter/features/model_center/local_model_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

const _immutableUrl =
    'https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/'
    '9217f5db79a29953eb74d5343926648285ec7e67/'
    'qwen2.5-0.5b-instruct-q4_k_m.gguf';

LocalModelSpec _withUrl(LocalModelSpec spec, String url) => LocalModelSpec(
  id: spec.id,
  displayName: spec.displayName,
  url: url,
  sizeBytes: spec.sizeBytes,
  sha256: spec.sha256,
  license: spec.license,
  contextSize: spec.contextSize,
  recommendedThreads: spec.recommendedThreads,
);

void main() {
  test('catalog exposes only the pinned Qwen model', () {
    expect(localModelCatalog, hasLength(1));
    final spec = localModelCatalog.single;
    expect(spec.id, 'qwen2.5-0.5b-q4km');
    expect(spec.displayName, 'Qwen2.5 0.5B Instruct (Q4_K_M)');
    expect(spec.url, _immutableUrl);
    expect(spec.sizeBytes, 491400032);
    expect(
      spec.sha256,
      '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db',
    );
    expect(spec.license, 'apache-2.0');
    expect(spec.contextSize, 2048);
    expect(spec.recommendedThreads, 4);
    expect(validateLocalModelSpec(spec), same(spec));
  });

  test('catalog validation rejects path host and query changes', () {
    final spec = localModelCatalog.single;
    final uri = Uri.parse(spec.url);
    final changedPath = uri.replace(path: '${uri.path}.changed').toString();
    final changedHost = uri.replace(host: 'example.com').toString();
    final changedQuery = uri.replace(query: 'download=true').toString();

    for (final url in [changedPath, changedHost, changedQuery]) {
      expect(
        () => validateLocalModelSpec(_withUrl(spec, url)),
        throwsA(
          isA<LocalModelCatalogException>().having(
            (error) => error.rejectedUrl,
            'rejectedUrl',
            url,
          ),
        ),
        reason: 'accepted unpinned URL: $url',
      );
    }
  });
}
