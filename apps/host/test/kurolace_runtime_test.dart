import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_host/src/ai/memory/kurolace_assets.dart';
import 'package:jingyu_host/src/ai/memory/kurolace_runtime.dart';
import 'package:jingyu_host/src/brain/semantic_memory.dart';
import 'package:test/test.dart';

const _vocabText = '[PAD]\n[UNK]\n[CLS]\n[SEP]\n你\n好\n世\n界\na\nb\nc\nabc\n!\n';

final class _FakeTensor implements KurolaceTensor {
  _FakeTensor(this.shape, List<double> values)
    : values = Float32List.fromList(values);
  @override
  final List<int> shape;
  final Float32List values;
  int releases = 0;

  @override
  Float32List get float32s => Float32List.fromList(values);

  @override
  void release() => releases++;
}

final class _FakeSession implements KurolaceInferenceSession {
  _FakeSession({required this.inputNames, required this.outputNames});
  @override
  final List<String> inputNames;
  @override
  final List<String> outputNames;

  final List<Map<String, List<List<int>>>> calls = [];
  final List<_FakeTensor> tensors = [];
  Map<String, KurolaceTensor> Function(
    Map<String, List<List<int>>> feed,
    int call,
  )?
  respond;
  Object? throwOnRun;
  int releases = 0;

  @override
  Map<String, KurolaceTensor> run({
    required List<List<int>> inputIds,
    required List<List<int>> attentionMask,
    required List<List<int>> tokenTypeIds,
  }) {
    calls.add({
      'input_ids': inputIds,
      'attention_mask': attentionMask,
      'token_type_ids': tokenTypeIds,
    });
    final thrown = throwOnRun;
    if (thrown != null) throw thrown;
    final response = respond!(calls.last, calls.length - 1);
    for (final tensor in response.values) {
      tensors.add(tensor as _FakeTensor);
    }
    return response;
  }

  @override
  void release() => releases++;
}

_FakeTensor _vec(List<double> head) => _FakeTensor(
  const [1, 1, 512],
  [...head, ...List.filled(512 - head.length, 0.0)],
);

_FakeTensor _logits(List<double> logits) =>
    _FakeTensor([logits.length, 1], logits);

void main() {
  late Directory temp;
  late Map<String, _FakeSession> sessionsByPath;
  late List<String> openedPaths;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('kurolace-runtime-');
    sessionsByPath = {};
    openedPaths = [];
  });
  tearDown(() async {
    await temp.delete(recursive: true);
  });

  String embedModelDir({
    String model = 'model_quantized.onnx',
    String vocabText = _vocabText,
    bool vocab = true,
    String dirName = 'embed',
  }) {
    final dir = Directory('${temp.path}/$dirName')..createSync(recursive: true);
    File('${dir.path}/$model').writeAsStringSync('onnx');
    if (vocab) File('${dir.path}/vocab.txt').writeAsStringSync(vocabText);
    return dir.path;
  }

  String rerankerModelDir({String vocabText = _vocabText}) {
    final dir = Directory('${temp.path}/reranker')..createSync(recursive: true);
    File('${dir.path}/model_quantized.onnx').writeAsStringSync('onnx');
    File('${dir.path}/vocab.txt').writeAsStringSync(vocabText);
    return dir.path;
  }

  KurolaceSessionOpener openerReturning(_FakeSession session) => (path) {
    openedPaths.add(path);
    sessionsByPath[path] = session;
    return session;
  };

  _FakeSession embedSession({
    Map<String, KurolaceTensor> Function(
      Map<String, List<List<int>>> feed,
      int call,
    )?
    respond,
    List<List<double>> vectors = const [
      [1, 0],
    ],
    List<String> inputNames = const [
      'input_ids',
      'attention_mask',
      'token_type_ids',
    ],
    List<String> outputNames = const ['last_hidden_state'],
  }) {
    final session =
        _FakeSession(inputNames: inputNames, outputNames: outputNames)
          ..respond =
              respond ??
              (feed, call) => {
                if (outputNames.contains('last_hidden_state'))
                  'last_hidden_state': _vec(
                    vectors[call.clamp(0, vectors.length - 1)],
                  )
                else
                  outputNames.first: _vec(
                    vectors[call.clamp(0, vectors.length - 1)],
                  ),
              };
    return session;
  }

  _FakeSession rerankerSession({
    List<double> Function(Map<String, List<List<int>>> feed, int call)?
    logitsFor,
    List<String> outputNames = const ['logits'],
    List<String> inputNames = const [
      'input_ids',
      'attention_mask',
      'token_type_ids',
    ],
  }) {
    final session =
        _FakeSession(inputNames: inputNames, outputNames: outputNames)
          ..respond = (feed, call) {
            final rows = feed['input_ids']!.length;
            final logits =
                logitsFor?.call(feed, call) ??
                List<double>.generate(
                  rows,
                  (row) => ((call + 1) * 100 + row).toDouble(),
                );
            return {outputNames.first: _logits(logits)};
          };
    return session;
  }

  group('construction and lazy loading', () {
    test('opens no session until the first call', () {
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(embedSession()),
      );
      addTearDown(runtime.dispose);
      expect(runtime.isLoaded, isFalse);
      expect(openedPaths, isEmpty);
      expect(runtime.hasReranker, isFalse);
    });

    test('loads the embed model once and reuses the session', () {
      final session = embedSession(
        vectors: [
          [3, 4],
        ],
      );
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(session),
      );
      addTearDown(runtime.dispose);
      runtime.embed('你好');
      runtime.embed('你好');
      expect(openedPaths.length, 1);
      expect(openedPaths.single, endsWith('model_quantized.onnx'));
      expect(runtime.isLoaded, isTrue);
      expect(session.calls.length, 2);
    });

    test('prefers model_quantized.onnx and falls back to model_fp16.onnx', () {
      final quantized = embedModelDir();
      File(
        '${Directory(quantized).path}/model_fp16.onnx',
      ).writeAsStringSync('onnx');
      final onlyFp16 = embedModelDir(
        model: 'model_fp16.onnx',
        dirName: 'embed-fp16',
      );

      final withBoth = KurolaceRuntime(
        embedModelDir: quantized,
        openSession: openerReturning(embedSession()),
      );
      final withFp16 = KurolaceRuntime(
        embedModelDir: onlyFp16,
        openSession: openerReturning(embedSession()),
      );
      addTearDown(withBoth.dispose);
      addTearDown(withFp16.dispose);

      withBoth.embed('你好');
      withFp16.embed('你好');
      expect(openedPaths[0], endsWith('model_quantized.onnx'));
      expect(openedPaths[1], endsWith('model_fp16.onnx'));
    });

    test('fails as unavailable when the model or vocab file is missing', () {
      final noModel = KurolaceRuntime(
        embedModelDir: '${temp.path}/missing-model',
        openSession: openerReturning(embedSession()),
      );
      expect(
        () => noModel.embed('你好'),
        throwsA(isA<KurolaceRuntimeUnavailable>()),
      );
      expect(openedPaths, isEmpty);

      final noVocab = KurolaceRuntime(
        embedModelDir: embedModelDir(vocab: false),
        openSession: openerReturning(embedSession()),
      );
      expect(
        () => noVocab.embed('你好'),
        throwsA(isA<KurolaceRuntimeUnavailable>()),
      );
      expect(openedPaths, isEmpty);
    });

    test('loads the reranker only when a ranked call needs it', () {
      final embed = embedSession();
      final rerank = rerankerSession();
      final without = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: (path) {
          openedPaths.add(path);
          return embed;
        },
      );
      addTearDown(without.dispose);
      expect(without.rankIndices('你', ['好', '世']), [0, 1]);
      without.rankIndices('你', ['好', '世']);
      final withReranker = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: (path) {
          openedPaths.add(path);
          return path.contains('reranker') ? rerank : embed;
        },
      );
      addTearDown(withReranker.dispose);
      withReranker.rankIndices('你', ['好', '世']);
      expect(openedPaths.where((p) => p.contains('embed')), hasLength(2));
      expect(openedPaths.where((p) => p.contains('reranker')), hasLength(1));
      expect(withReranker.hasReranker, isTrue);
    });
  });

  group('embed', () {
    test('feeds the reference input names and normalizes the CLS vector', () {
      final session = embedSession(
        vectors: [
          [3, 4],
        ],
      );
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(session),
      );
      addTearDown(runtime.dispose);
      final vector = runtime.embed('你好');
      expect(vector.length, 512);
      expect(vector[0], closeTo(0.6, 1e-6));
      expect(vector[1], closeTo(0.8, 1e-6));
      final feed = session.calls.single;
      expect(feed.keys.toSet(), {
        'input_ids',
        'attention_mask',
        'token_type_ids',
      });
      expect(feed['input_ids']!.single, [2, 4, 5, 3]);
      expect(feed['attention_mask']!.single, [1, 1, 1, 1]);
      expect(feed['token_type_ids']!.single, [0, 0, 0, 0]);
    });

    test('truncates to the configured embed max length', () {
      final session = embedSession();
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(session),
        embedMaxLength: 6,
      );
      addTearDown(runtime.dispose);
      runtime.embed('你' * 100);
      expect(session.calls.single['input_ids']!.single, [2, 4, 4, 4, 4, 3]);
    });

    test('rejects a wrong embedding dimension', () {
      final session = embedSession()
        ..respond = (feed, call) => {
          'last_hidden_state': _FakeTensor(const [
            1,
            1,
            511,
          ], List.filled(511, 0.5)),
        };
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(session),
      );
      addTearDown(runtime.dispose);
      expect(
        () => runtime.embed('你好'),
        throwsA(isA<KurolaceRuntimeUnavailable>()),
      );
      expect(session.tensors.single.releases, 1);
    });

    test('rejects non-finite embeddings', () {
      final session = embedSession()
        ..respond = (feed, call) => {
          'last_hidden_state': _FakeTensor(
            const [1, 1, 512],
            [double.nan, ...List.filled(511, 0.0)],
          ),
        };
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(session),
      );
      addTearDown(runtime.dispose);
      expect(
        () => runtime.embed('你好'),
        throwsA(isA<KurolaceRuntimeUnavailable>()),
      );
      expect(session.tensors.single.releases, 1);
    });

    test('requires the reference input names', () {
      final session = embedSession(
        inputNames: const ['input_ids', 'attention_mask'],
      );
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(session),
      );
      expect(
        () => runtime.embed('你好'),
        throwsA(isA<KurolaceRuntimeUnavailable>()),
      );
    });

    test('uses the declared output when the model exposes several', () {
      final session =
          embedSession(
              outputNames: const ['last_hidden_state', 'sentence_embedding'],
            )
            ..respond = (feed, call) => {
              'last_hidden_state': _vec([1, 0]),
              'sentence_embedding': _FakeTensor(const [
                1,
                512,
              ], List.filled(512, 9.0)),
            };
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(session),
      );
      addTearDown(runtime.dispose);
      final vector = runtime.embed('你好');
      expect(vector[0], 1.0);
      expect(vector[1], 0.0);
    });

    test('fails when no recognizable output exists', () {
      final session = embedSession(outputNames: const ['hidden', 'other'])
        ..respond = (feed, call) => {
          'hidden': _vec([1, 0]),
          'other': _FakeTensor(const [1, 512], List.filled(512, 1.0)),
        };
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(session),
      );
      expect(
        () => runtime.embed('你好'),
        throwsA(isA<KurolaceRuntimeUnavailable>()),
      );
    });
  });

  group('rank without a reranker', () {
    test('orders candidates by cosine similarity', () {
      final session = embedSession(
        vectors: const [
          [1, 0], // query
          [1, 0], // candidate 0: cos 1
          [0.8, 0.6], // candidate 1: cos 0.8
          [0, 1], // candidate 2: cos 0
        ],
      );
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(session),
      );
      addTearDown(runtime.dispose);
      expect(runtime.rankIndices('你', ['好', '世', '界']), [0, 1, 2]);
      expect(runtime.rankTexts('你', ['好', '世', '界']), ['好', '世', '界']);
      // Query + three candidates, for each of the two calls above.
      expect(session.calls.length, 8);
    });

    test('breaks ties by candidate order', () {
      final session = embedSession(
        vectors: const [
          [1, 0],
        ],
      );
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(session),
      );
      addTearDown(runtime.dispose);
      expect(runtime.rankIndices('你', ['好', '世', '界']), [0, 1, 2]);
    });

    test('returns an empty order without loading anything', () {
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(embedSession()),
      );
      addTearDown(runtime.dispose);
      expect(runtime.rankIndices('你', const []), isEmpty);
      expect(runtime.rankTexts('你', const []), isEmpty);
      expect(openedPaths, isEmpty);
      expect(runtime.isLoaded, isFalse);
    });
  });

  group('rank with the reranker', () {
    test('blends cosine and reranker logits like the reference', () {
      final embed = embedSession(
        vectors: const [
          [1, 0], // query
          [1, 0], // candidate 0: cos 1
          [0.8, 0.6], // candidate 1: cos 0.8
          [0, 1], // candidate 2: cos 0
        ],
      );
      final rerank = rerankerSession(
        logitsFor: (feed, call) => const [-1, 0, 1],
      );
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: (path) => path.contains('reranker') ? rerank : embed,
      );
      addTearDown(runtime.dispose);
      // 0.4*z(cos)+0.6*z(logit) = [-0.365, 0.185, 0.179]: the reranker pulls
      // candidate 1 ahead of the cosine runner-up.
      expect(runtime.rankIndices('你', ['好', '世', '界']), [1, 2, 0]);
    });

    test('a single candidate keeps its index', () {
      final embed = embedSession(
        vectors: const [
          [1, 0],
        ],
      );
      final rerank = rerankerSession(logitsFor: (feed, call) => const [7]);
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: (path) => path.contains('reranker') ? rerank : embed,
      );
      addTearDown(runtime.dispose);
      expect(runtime.rankIndices('你', ['好']), [0]);
      expect(rerank.calls.single['input_ids']!.length, 1);
    });

    test('length-sorts candidates into micro-batches and maps scores back', () {
      final rerank = rerankerSession(
        logitsFor: (feed, call) {
          final rows = feed['input_ids']!.length;
          return List<double>.generate(rows, (row) => call * 1000 + row * 10);
        },
      );
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: openerReturning(rerank),
      );
      addTearDown(runtime.dispose);
      // Pair lengths: 你=5, 你好=6, 你好世界=8, a=5, abc=5.
      final scores = runtime.rerankScores('你', ['你', '你好', '你好世界', 'a', 'abc']);
      // Call 0 covers 你, a, abc, 你好 in length order with logits 0,10,20,30;
      // call 1 covers 你好世界 with logit 1000.
      expect(scores, [0, 30, 1000, 10, 20]);
      // First batch rows sorted by length: 你(5), a(5), 你好(6), abc(6).
      final first = rerank.calls[0];
      expect(first['input_ids']!.length, 4);
      for (final ids in first['input_ids']!) {
        expect(ids.length, 6);
      }
      // Row 0 is 你: [CLS] 你 [SEP] 你 [SEP] padded to 6 under a zero mask.
      expect(first['input_ids']![0], [2, 4, 3, 4, 3, 0]);
      expect(first['attention_mask']![0], [1, 1, 1, 1, 1, 0]);
      expect(first['token_type_ids']![0], [0, 0, 0, 1, 1, 0]);
      // Row 3 is 你好: full length, no padding (row 2 is the shorter abc).
      expect(first['input_ids']![3], [2, 4, 3, 4, 5, 3]);
      expect(first['attention_mask']![3], [1, 1, 1, 1, 1, 1]);
      expect(rerank.calls[1]['input_ids']!.length, 1);
      expect(rerank.calls[1]['input_ids']!.single.length, 8);
      expect(rerank.tensors.every((t) => t.releases >= 1), isTrue);
    });

    test('honors the configured reranker batch size', () {
      final rerank = rerankerSession();
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: openerReturning(rerank),
        rerankerBatchSize: 3,
      );
      addTearDown(runtime.dispose);
      runtime.rerankScores('你', ['你', '好', '世', '界']);
      expect(rerank.calls.map((c) => c['input_ids']!.length), [3, 1]);
    });

    test('honors the configured reranker max length', () {
      final rerank = rerankerSession();
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: openerReturning(rerank),
        rerankerMaxLength: 5,
      );
      addTearDown(runtime.dispose);
      runtime.rerankScores('你好', ['世界']);
      // Budget 2 pops down to one query token and one document token.
      expect(rerank.calls.single['input_ids']!.single, [2, 4, 3, 6, 3]);
      expect(rerank.calls.single['token_type_ids']!.single, [0, 0, 0, 1, 1]);
    });

    test('fails when the reranker is not configured', () {
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(embedSession()),
      );
      expect(
        () => runtime.rerankScores('你', ['好']),
        throwsA(isA<KurolaceRuntimeUnavailable>()),
      );
    });

    test('validates reranker logits against the batch size', () {
      final rerank = rerankerSession(logitsFor: (feed, call) => const [1, 2]);
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: (path) =>
            path.contains('reranker') ? rerank : embedSession(),
      );
      expect(
        () => runtime.rerankScores('你', ['好']),
        throwsA(isA<KurolaceRuntimeUnavailable>()),
      );
      expect(rerank.tensors.every((t) => t.releases >= 1), isTrue);
    });

    test('requires the reference input names on the reranker', () {
      final rerank = rerankerSession(
        inputNames: const ['input_ids', 'attention_mask'],
      );
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: (path) =>
            path.contains('reranker') ? rerank : embedSession(),
      );
      expect(
        () => runtime.rerankScores('你', ['好']),
        throwsA(isA<KurolaceRuntimeUnavailable>()),
      );
    });
  });

  group('failure semantics', () {
    test('wraps session-open failures without leaking content', () {
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: (path) => throw Exception('disk error'),
      );
      expect(
        () => runtime.embed('你好秘密内容'),
        throwsA(
          isA<KurolaceRuntimeUnavailable>().having(
            (e) => e.toString(),
            'toString',
            isNot(contains('秘密')),
          ),
        ),
      );
    });

    test('wraps run failures without leaking query or candidate text', () {
      final embed = embedSession()..throwOnRun = Exception('boom 记住我喜欢桂花');
      final rerank = rerankerSession()..throwOnRun = Exception('boom 记住我喜欢桂花');
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: (path) => path.contains('reranker') ? rerank : embed,
      );
      expect(
        () => runtime.rankIndices('记住我喜欢什么花', ['记住我喜欢桂花']),
        throwsA(
          isA<KurolaceRuntimeUnavailable>().having(
            (e) => e.toString(),
            'toString',
            isNot(contains('桂花')),
          ),
        ),
      );
    });

    test('satisfies the MemorySemanticRanker boundary as a Future', () async {
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        openSession: openerReturning(
          embedSession(
            vectors: const [
              [1, 0],
            ],
          ),
        ),
      );
      addTearDown(runtime.dispose);
      final MemorySemanticRanker ranker = runtime.rank;
      await expectLater(ranker('你', ['好', '世']), completion([0, 1]));
      final failing = KurolaceRuntime(
        embedModelDir: '${temp.path}/missing',
        openSession: openerReturning(embedSession()),
      );
      await expectLater(
        failing.rank('你', ['好']),
        throwsA(isA<KurolaceRuntimeUnavailable>()),
      );
    });
  });

  group('argument validation', () {
    test('rejects max lengths outside the model bounds', () {
      final dir = embedModelDir();
      expect(
        () => KurolaceRuntime(embedModelDir: dir, embedMaxLength: 1),
        throwsArgumentError,
      );
      expect(
        () => KurolaceRuntime(embedModelDir: dir, embedMaxLength: 513),
        throwsArgumentError,
      );
      expect(
        () => KurolaceRuntime(
          embedModelDir: dir,
          rerankerModelDir: dir,
          rerankerMaxLength: 2,
        ),
        throwsArgumentError,
      );
      expect(
        () => KurolaceRuntime(
          embedModelDir: dir,
          rerankerModelDir: dir,
          rerankerMaxLength: 513,
        ),
        throwsArgumentError,
      );
      expect(
        () => KurolaceRuntime(
          embedModelDir: dir,
          rerankerModelDir: dir,
          rerankerBatchSize: 0,
        ),
        throwsArgumentError,
      );
      expect(KurolaceRuntime(embedModelDir: dir).embedMaxLength, 512);
      expect(
        KurolaceRuntime(
          embedModelDir: dir,
          rerankerModelDir: dir,
        ).rerankerMaxLength,
        384,
      );
    });
  });

  group('release and dispose', () {
    test('releases every tensor after each call', () {
      final embed = embedSession(
        vectors: const [
          [1, 0],
        ],
      );
      final rerank = rerankerSession();
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: (path) => path.contains('reranker') ? rerank : embed,
      );
      addTearDown(runtime.dispose);
      runtime.rankIndices('你', ['好', '世']);
      expect(embed.tensors, isNotEmpty);
      expect(rerank.tensors, isNotEmpty);
      expect(embed.tensors.every((t) => t.releases >= 1), isTrue);
      expect(rerank.tensors.every((t) => t.releases >= 1), isTrue);
    });

    test('dispose releases sessions and makes later calls fail', () {
      final embed = embedSession();
      final rerank = rerankerSession();
      final runtime = KurolaceRuntime(
        embedModelDir: embedModelDir(),
        rerankerModelDir: rerankerModelDir(),
        openSession: (path) => path.contains('reranker') ? rerank : embed,
      );
      runtime.embed('你好');
      runtime.rerankScores('你', ['好']);
      runtime.dispose();
      expect(embed.releases, 1);
      expect(rerank.releases, 1);
      expect(runtime.isLoaded, isFalse);
      expect(() => runtime.embed('你好'), throwsStateError);
      expect(() => runtime.rankIndices('你', ['好']), throwsStateError);
      expect(() => runtime.dispose(), returnsNormally);
    });
  });

  test('bundled models smoke (real ONNX, no fakes)', () async {
    // Bundled assets only: no download path exists in the runtime.
    final root =
        Platform.environment['KUROLACE_TEST_ASSET_ROOT'] ??
        resolveKurolaceAssetRoot();
    final embedDir = '$root/kurolace-embed-small-zh-v1.1';
    final rerankerDir = '$root/kurolace-reranker-tiny-zh-v1';
    if (!File('$embedDir/model_quantized.onnx').existsSync()) {
      return; // No bundled assets in this checkout; nothing to verify.
    }
    final hasReranker = File('$rerankerDir/model_quantized.onnx').existsSync();
    final runtime = KurolaceRuntime(
      embedModelDir: embedDir,
      rerankerModelDir: hasReranker ? rerankerDir : null,
    );
    addTearDown(runtime.dispose);
    const query = '你好，世界';
    const candidates = ['用户老家书桌抽屉里收藏了一块外公留下的旧机械怀表', '用户最喜欢的饮品是半糖去冰茉莉奶绿'];
    final vector = runtime.embed(query);
    expect(vector.length, KurolaceRuntime.embeddingDimension);
    final norm = vector.fold<double>(0, (a, v) => a + v * v);
    expect(norm, closeTo(1, 1e-3));
    expect(vector.every((v) => v.isFinite), isTrue);
    final order = await runtime.rank(query, candidates);
    expect(order, hasLength(2));
    expect(order, unorderedEquals([0, 1]));
    if (hasReranker) {
      final scores = runtime.rerankScores(query, candidates);
      expect(scores, hasLength(2));
      expect(scores.every((s) => s.isFinite), isTrue);
      // Cross-checked against examples/quickstart_onnx.py on these weights:
      // logits [-1.814, -1.387], blended [-0.200, 0.200], order [1, 0].
      expect(scores[1], greaterThan(scores[0]));
      expect(order, [1, 0]);
    }
    expect(runtime.isLoaded, isTrue);
  }, timeout: const Timeout(Duration(minutes: 5)));
}
