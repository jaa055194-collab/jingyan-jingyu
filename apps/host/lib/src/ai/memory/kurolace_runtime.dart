/// ONNX runtime ranker over the bundled Kurolace memory models.
///
/// Two models, exactly as the Kurolace reference `quickstart_onnx.py` drives
/// them:
///
/// - `kurolace-embed-small-zh-v1.1`: a BERT bi-encoder whose `[CLS]` row is
///   L2-normalized into the 512-dim memory/query embedding.
/// - `kurolace-reranker-tiny-zh-v1`: a cross-encoder scoring
///   `[CLS] query [SEP] document [SEP]` pairs, length-sorted into
///   micro-batches.
///
/// `rank` implements the host's [MemorySemanticRanker] boundary. It throws
/// [KurolaceRuntimeUnavailable] for every model/inference failure so the caller
/// falls back to latest-first ordering; it never logs model input or output
/// content. Nothing is opened at construction: sessions, vocabularies and the
/// ONNX Runtime itself are only touched on the first call, and
/// construction/paths never download anything — the models must already be
/// bundled on disk.
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:onnxruntime_core/onnxruntime_core.dart' as ort;

import 'kurolace_tokenizer.dart';

/// Thrown whenever the bundled Kurolace models cannot serve a request.
///
/// The message names the stage, never the text or tokens: model content stays
/// out of logs, exceptions and HTTP bodies.
final class KurolaceRuntimeUnavailable implements Exception {
  const KurolaceRuntimeUnavailable(this.message, [this.cause]);

  final String message;

  /// Original error, kept for debuggers; never embedded in [toString].
  final Object? cause;

  @override
  String toString() => message;
}

/// One tensor result, borrowed until [release].
abstract interface class KurolaceTensor {
  List<int> get shape;
  Float32List get float32s;
  void release();
}

/// One inference session, isolate-local until [release].
abstract interface class KurolaceInferenceSession {
  List<String> get inputNames;
  List<String> get outputNames;

  /// Runs a padded batch. Every row must have the same length.
  Map<String, KurolaceTensor> run({
    required List<List<int>> inputIds,
    required List<List<int>> attentionMask,
    required List<List<int>> tokenTypeIds,
  });

  void release();
}

typedef KurolaceSessionOpener =
    KurolaceInferenceSession Function(String modelPath);

/// The real ONNX Runtime session behind the [KurolaceInferenceSession] seam.
final class OnnxKurolaceSession implements KurolaceInferenceSession {
  OnnxKurolaceSession(this._session);

  final ort.Session _session;

  @override
  late final List<String> inputNames = List.unmodifiable([
    for (final input in _session.inputs) input.name,
  ]);

  @override
  late final List<String> outputNames = List.unmodifiable([
    for (final output in _session.outputs) output.name,
  ]);

  @override
  Map<String, KurolaceTensor> run({
    required List<List<int>> inputIds,
    required List<List<int>> attentionMask,
    required List<List<int>> tokenTypeIds,
  }) {
    final feeds = <String, ort.OrtTensor>{};
    try {
      feeds['input_ids'] = _tensor(inputIds);
      feeds['attention_mask'] = _tensor(attentionMask);
      feeds['token_type_ids'] = _tensor(tokenTypeIds);
      final outputs = _session.run(feeds);
      return {
        for (final entry in outputs.entries)
          entry.key: OnnxKurolaceTensor(entry.value),
      };
    } finally {
      for (final tensor in feeds.values) {
        tensor.release();
      }
    }
  }

  ort.OrtTensor _tensor(List<List<int>> rows) {
    final seq = rows.first.length;
    final flat = Int64List(rows.length * seq);
    var offset = 0;
    for (final row in rows) {
      if (row.length != seq) {
        throw ArgumentError('ragged batch rows are not allowed');
      }
      for (final id in row) {
        flat[offset++] = id;
      }
    }
    return ort.OrtTensor.fromData(ort.OrtElementType.int64, flat, [
      rows.length,
      seq,
    ]);
  }

  @override
  void release() => _session.release();
}

final class OnnxKurolaceTensor implements KurolaceTensor {
  OnnxKurolaceTensor(this._tensor);

  final ort.OrtTensor _tensor;

  @override
  late final List<int> shape = List.unmodifiable(_tensor.view.shape);

  @override
  Float32List get float32s {
    final view = _tensor.view;
    if (view.elementType != ort.OrtElementType.float32) {
      throw const KurolaceRuntimeUnavailable(
        'Kurolace model output is not float32',
      );
    }
    // Copy out, so the caller can release the tensor right after reading.
    return Float32List.fromList(view.float32s);
  }

  @override
  void release() => _tensor.release();
}

/// Opens a real ONNX Runtime session over the model file at [modelPath].
KurolaceInferenceSession openOnnxKurolaceSession(
  String modelPath, {
  int intraOpNumThreads = 2,
}) {
  try {
    final bytes = File(modelPath).readAsBytesSync();
    final session = ort.Session.fromBytes(
      bytes,
      options: ort.SessionOptions(
        intraOpNumThreads: intraOpNumThreads,
        optimizationLevel: ort.OrtOptimizationLevel.all,
        logLevel: ort.OrtLogLevel.error,
      ),
    );
    return OnnxKurolaceSession(session);
  } on KurolaceRuntimeUnavailable {
    rethrow;
  } on Object catch (error) {
    throw KurolaceRuntimeUnavailable(
      'cannot open the bundled Kurolace ONNX model',
      error,
    );
  }
}

final class KurolaceRuntime {
  KurolaceRuntime({
    required String embedModelDir,
    String? rerankerModelDir,
    KurolaceSessionOpener? openSession,
    this.embedMaxLength = 512,
    this.rerankerMaxLength = 384,
    this.rerankerBatchSize = 4,
    this.intraOpNumThreads = 2,
  }) : _embedModelDir = embedModelDir,
       _rerankerModelDir = rerankerModelDir,
       _openSession = openSession {
    if (embedModelDir.isEmpty) {
      throw ArgumentError.value(embedModelDir, 'embedModelDir', 'is empty');
    }
    if (rerankerModelDir != null && rerankerModelDir.isEmpty) {
      throw ArgumentError.value(
        rerankerModelDir,
        'rerankerModelDir',
        'is empty',
      );
    }
    if (embedMaxLength < 2 || embedMaxLength > 512) {
      throw ArgumentError.value(
        embedMaxLength,
        'embedMaxLength',
        'must be between 2 and 512',
      );
    }
    if (rerankerMaxLength < 3 || rerankerMaxLength > 512) {
      throw ArgumentError.value(
        rerankerMaxLength,
        'rerankerMaxLength',
        'must be between 3 and 512',
      );
    }
    if (rerankerBatchSize < 1) {
      throw ArgumentError.value(rerankerBatchSize, 'rerankerBatchSize');
    }
    if (intraOpNumThreads < 1) {
      throw ArgumentError.value(intraOpNumThreads, 'intraOpNumThreads');
    }
  }

  static const int embeddingDimension = 512;
  static const String _inputIds = 'input_ids';
  static const String _attentionMask = 'attention_mask';
  static const String _tokenTypeIds = 'token_type_ids';
  static const String _embedOutput = 'last_hidden_state';
  static const String _rerankerOutput = 'logits';
  static const List<String> _modelFileNames = [
    'model_quantized.onnx',
    'model_fp16.onnx',
  ];

  /// Reference hybrid weights for long-term-memory recall (config.json).
  static const double _cosineWeight = 0.4;
  static const double _rerankerWeight = 0.6;

  final String _embedModelDir;
  final String? _rerankerModelDir;
  final KurolaceSessionOpener? _openSession;

  final int embedMaxLength;
  final int rerankerMaxLength;
  final int rerankerBatchSize;
  final int intraOpNumThreads;

  KurolaceInferenceSession? _embedSession;
  KurolaceTokenizer? _embedTokenizer;
  String? _embedOutputName;
  KurolaceInferenceSession? _rerankerSession;
  KurolaceTokenizer? _rerankerTokenizer;
  String? _rerankerOutputName;
  bool _disposed = false;

  bool get hasReranker => _rerankerModelDir != null;

  /// Whether the embed model is open right now; always false before the first
  /// call and after [dispose].
  bool get isLoaded => !_disposed && _embedSession != null;

  /// Ordered candidate indices, best first. Ties keep candidate order.
  Future<List<int>> rank(String query, List<String> candidates) async =>
      rankIndices(query, candidates);

  /// Ordered candidate indices, best first. Ties keep candidate order.
  List<int> rankIndices(String query, List<String> candidates) {
    _ensureUsable();
    if (candidates.isEmpty) return const [];
    return _guard(() {
      final queryVector = embed(query);
      final scores = <double>[
        for (final candidate in candidates) _dot(queryVector, embed(candidate)),
      ];
      if (!hasReranker) return _order(scores);
      final logits = rerankScores(query, candidates);
      final blended = <double>[
        for (var i = 0; i < candidates.length; i++)
          _cosineWeight * _zscore(scores, i) +
              _rerankerWeight * _zscore(logits, i),
      ];
      return _order(blended);
    });
  }

  /// Candidates re-ordered by [rankIndices].
  List<String> rankTexts(String query, List<String> candidates) => [
    for (final index in rankIndices(query, candidates)) candidates[index],
  ];

  /// The normalized 512-dim embedding of [text].
  Float32List embed(String text) {
    _ensureUsable();
    return _guard(() {
      _ensureEmbedLoaded();
      final encoded = _embedTokenizer!.encode(text, maxLength: embedMaxLength);
      final outputs = _runSession(
        _embedSession!,
        batch: _singleBatch(encoded, padId: _embedTokenizer!.padId),
      );
      try {
        return _embeddingFrom(_require(outputs, _embedOutputName!));
      } finally {
        _releaseAll(outputs);
      }
    });
  }

  /// Raw reranker logits per candidate, query/candidate pairing included.
  List<double> rerankScores(String query, List<String> candidates) {
    _ensureUsable();
    return _guard(() {
      final dir = _rerankerModelDir;
      if (dir == null) {
        throw const KurolaceRuntimeUnavailable(
          'Kurolace reranker is not configured',
        );
      }
      if (candidates.isEmpty) return const <double>[];
      _ensureRerankerLoaded();
      final encoded = [
        for (final candidate in candidates)
          _rerankerTokenizer!.encodePair(
            query,
            candidate,
            maxLength: rerankerMaxLength,
          ),
      ];
      // Length-sorted micro-batching, exactly like the reference scorer.
      final order = [for (var i = 0; i < encoded.length; i++) i]
        ..sort((a, b) {
          final byLength = encoded[a].length.compareTo(encoded[b].length);
          return byLength != 0 ? byLength : a.compareTo(b);
        });
      final scores = List<double>.filled(candidates.length, 0);
      for (var start = 0; start < order.length; start += rerankerBatchSize) {
        final batch = order.sublist(
          start,
          math.min(start + rerankerBatchSize, order.length),
        );
        final outputs = _runSession(
          _rerankerSession!,
          batch: _paddedBatch([
            for (final index in batch) encoded[index],
          ], padId: _rerankerTokenizer!.padId),
        );
        try {
          final tensor = _require(outputs, _rerankerOutputName!);
          final values = tensor.float32s;
          final count = tensor.shape.fold<int>(1, (a, b) => a * b);
          if (count != batch.length || values.length < batch.length) {
            throw KurolaceRuntimeUnavailable(
              'Kurolace reranker returned ${values.length} scores for a '
              'batch of ${batch.length}',
            );
          }
          for (var row = 0; row < batch.length; row++) {
            final logit = values[row];
            if (!logit.isFinite) {
              throw const KurolaceRuntimeUnavailable(
                'Kurolace reranker returned a non-finite score',
              );
            }
            scores[batch[row]] = logit;
          }
        } finally {
          _releaseAll(outputs);
        }
      }
      return List.unmodifiable(scores);
    });
  }

  /// Releases both sessions. Safe to call twice; every later call throws.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _release(_embedSession);
    _release(_rerankerSession);
    _embedSession = null;
    _rerankerSession = null;
    _embedTokenizer = null;
    _rerankerTokenizer = null;
    _embedOutputName = null;
    _rerankerOutputName = null;
  }

  // ---- lazy loading --------------------------------------------------------

  void _ensureEmbedLoaded() {
    if (_embedSession != null) return;
    final modelPath = _resolveModelFile(_embedModelDir, 'embed');
    final tokenizer = KurolaceTokenizer.fromVocabText(
      _readVocab(_embedModelDir, 'embed'),
    );
    final loaded = _open(modelPath, 'embed');
    _embedSession = loaded.session;
    _embedTokenizer = tokenizer;
    _embedOutputName = loaded.outputName;
  }

  void _ensureRerankerLoaded() {
    if (_rerankerSession != null) return;
    final dir = _rerankerModelDir!;
    final modelPath = _resolveModelFile(dir, 'reranker');
    final tokenizer = KurolaceTokenizer.fromVocabText(
      _readVocab(dir, 'reranker'),
    );
    final loaded = _open(modelPath, 'reranker');
    _rerankerSession = loaded.session;
    _rerankerTokenizer = tokenizer;
    _rerankerOutputName = loaded.outputName;
  }

  String _resolveModelFile(String dir, String role) {
    for (final name in _modelFileNames) {
      final file = File('$dir/$name');
      if (file.existsSync()) return file.path;
    }
    throw KurolaceRuntimeUnavailable(
      'bundled Kurolace $role model is missing under the configured directory',
    );
  }

  String _readVocab(String dir, String role) {
    final file = File('$dir/vocab.txt');
    if (!file.existsSync()) {
      throw KurolaceRuntimeUnavailable(
        'bundled Kurolace $role vocab.txt is missing',
      );
    }
    try {
      return file.readAsStringSync();
    } on Object catch (error) {
      throw KurolaceRuntimeUnavailable(
        'cannot read the bundled Kurolace $role vocabulary',
        error,
      );
    }
  }

  ({KurolaceInferenceSession session, String outputName}) _open(
    String modelPath,
    String role,
  ) {
    KurolaceInferenceSession session;
    final opener = _openSession;
    try {
      if (opener != null) {
        session = opener(modelPath);
      } else {
        session = openOnnxKurolaceSession(
          modelPath,
          intraOpNumThreads: intraOpNumThreads,
        );
      }
    } on KurolaceRuntimeUnavailable {
      rethrow;
    } on Object catch (error) {
      throw KurolaceRuntimeUnavailable(
        'cannot open the bundled Kurolace $role session',
        error,
      );
    }
    try {
      final missing = {
        _inputIds,
        _attentionMask,
        _tokenTypeIds,
      }.difference(session.inputNames.toSet());
      if (missing.isNotEmpty) {
        throw KurolaceRuntimeUnavailable(
          'the bundled Kurolace $role model is missing required inputs',
        );
      }
      final expected = role == 'embed' ? _embedOutput : _rerankerOutput;
      final names = session.outputNames;
      final String outputName;
      if (names.contains(expected)) {
        outputName = expected;
      } else if (names.length == 1) {
        outputName = names.single;
      } else {
        throw KurolaceRuntimeUnavailable(
          'the bundled Kurolace $role model has no recognizable output',
        );
      }
      return (session: session, outputName: outputName);
    } on Object {
      session.release();
      rethrow;
    }
  }

  // ---- inference helpers ---------------------------------------------------

  Map<String, KurolaceTensor> _runSession(
    KurolaceInferenceSession session, {
    required Map<String, List<List<int>>> batch,
  }) {
    try {
      return session.run(
        inputIds: batch[_inputIds]!,
        attentionMask: batch[_attentionMask]!,
        tokenTypeIds: batch[_tokenTypeIds]!,
      );
    } on KurolaceRuntimeUnavailable {
      rethrow;
    } on Object catch (error) {
      throw KurolaceRuntimeUnavailable('Kurolace inference failed', error);
    }
  }

  Map<String, List<List<int>>> _singleBatch(
    KurolaceEncoding encoded, {
    required int padId,
  }) => _paddedBatch([encoded], padId: padId);

  /// Pads every row to the longest one in the batch, exactly like the
  /// reference scorer (ids get pad_id, masks and segment types get 0).
  Map<String, List<List<int>>> _paddedBatch(
    List<KurolaceEncoding> encoded, {
    required int padId,
  }) {
    final seq = encoded.map((row) => row.length).reduce(math.max);
    List<int> pad(List<int> row, int filler) => [
      ...row,
      ...List.filled(seq - row.length, filler),
    ];
    return {
      _inputIds: [for (final row in encoded) pad(row.inputIds, padId)],
      _attentionMask: [for (final row in encoded) pad(row.attentionMask, 0)],
      _tokenTypeIds: [for (final row in encoded) pad(row.tokenTypeIds, 0)],
    };
  }

  KurolaceTensor _require(Map<String, KurolaceTensor> outputs, String name) {
    final tensor = outputs[name];
    if (tensor == null) {
      throw KurolaceRuntimeUnavailable(
        'the Kurolace model produced no $name output',
      );
    }
    return tensor;
  }

  Float32List _embeddingFrom(KurolaceTensor tensor) {
    final shape = tensor.shape;
    if (shape.length != 3 ||
        shape[0] != 1 ||
        shape[1] < 1 ||
        shape[2] != embeddingDimension) {
      throw KurolaceRuntimeUnavailable(
        'unexpected Kurolace embed output shape',
      );
    }
    final values = tensor.float32s;
    final cls = Float32List.sublistView(values, 0, embeddingDimension);
    var norm = 0.0;
    for (final value in cls) {
      norm += value * value;
    }
    norm = math.sqrt(norm);
    if (!norm.isFinite) {
      throw const KurolaceRuntimeUnavailable(
        'Kurolace embed produced a non-finite vector',
      );
    }
    final scale = 1 / math.max(norm, 1e-12);
    final out = Float32List(embeddingDimension);
    for (var i = 0; i < embeddingDimension; i++) {
      out[i] = cls[i] * scale;
    }
    return out;
  }

  // ---- ranking math --------------------------------------------------------

  static double _dot(Float32List a, Float32List b) {
    var sum = 0.0;
    for (var i = 0; i < a.length && i < b.length; i++) {
      sum += a[i] * b[i];
    }
    return sum;
  }

  /// Population z-normalization with the reference's 1e-6 epsilon; a single
  /// value always lands on 0 so one candidate stays deterministic.
  static double _zscore(List<double> values, int index) {
    var mean = 0.0;
    for (final value in values) {
      mean += value;
    }
    mean /= values.length;
    var variance = 0.0;
    for (final value in values) {
      final delta = value - mean;
      variance += delta * delta;
    }
    final std = math.sqrt(variance / values.length);
    return (values[index] - mean) / (std + 1e-6);
  }

  /// Best first, ties by candidate order, never mutating the input.
  static List<int> _order(List<double> scores) {
    final indices = [for (var i = 0; i < scores.length; i++) i]
      ..sort((a, b) {
        final byScore = scores[b].compareTo(scores[a]);
        return byScore != 0 ? byScore : a.compareTo(b);
      });
    return List.unmodifiable(indices);
  }

  // ---- guards --------------------------------------------------------------

  void _ensureUsable() {
    if (_disposed) {
      throw StateError('KurolaceRuntime has been disposed');
    }
  }

  T _guard<T>(T Function() body) {
    try {
      return body();
    } on KurolaceRuntimeUnavailable {
      rethrow;
    } on StateError {
      rethrow;
    } on Object catch (error) {
      throw KurolaceRuntimeUnavailable('Kurolace inference failed', error);
    }
  }

  static void _release(KurolaceInferenceSession? session) {
    try {
      session?.release();
    } on Object {
      // A failed release must not mask the original failure.
    }
  }

  static void _releaseAll(Map<String, KurolaceTensor> outputs) {
    for (final tensor in outputs.values) {
      try {
        tensor.release();
      } on Object {
        // Best effort; a double release must not mask the real error.
      }
    }
  }
}
