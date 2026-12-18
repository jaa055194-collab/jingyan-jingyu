// R3/G3c local tool loop acceptance harness (PR2 public layer).
//
// Runs the real pieces on Windows without native code:
// * `LlamaLocalModelEngine` with a fake `LocalLlamaAdapter` that scripts
//   Qwen-format fixture output (clearly fixture output, not a real model);
// * the real `Qwen25HermesTemplate`, `OfficialLocalModelBudget`,
//   `OfficialLocalToolCallLedger` and `LocalEngineOfficialModelBackend`;
// * the real `OfficialModelRouter` (authorization/model revision/runtime
//   generation fences) with a counting fake online port/credential resolver;
// * a real temporary workspace and the real `read_file` tool (confined root,
//   `File.readAsString`, size cap, path/junction escape rejection);
// * test-only `create_document`/`modify_document` tools returning explicitly
//   synthetic receipts (`executionKind: synthetic`, `fixture-doc-01` v1→v2)
//   whose document IR is validated with `packages/jingyu_documents`
//   `validateDocumentIr` (no real document engine is built or claimed);
// * airplane mode: the whole loop runs under an `HttpOverrides` zone whose
//   `HttpClient` factory throws, and asserts zero HTTP creations, zero online
//   port calls and zero credential resolutions.
//
// Real GGUF inference, real Qwen tool success rate and G6 real-document
// re-modification remain device/integration work; nothing here claims them.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/model_center/android_local_model_engine.dart'
    show
        LlamaLocalModelEngine,
        LocalLlamaAdapter,
        LocalModelMessage,
        formatLocalChatMl;
import 'package:client_flutter/features/model_center/local_model_catalog.dart'
    show LocalModelSpec, localModelCatalog;
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_local_model_backend.dart';
import 'package:client_flutter/features/official_agent/official_local_model_template.dart';
import 'package:client_flutter/features/official_agent/official_model_binding.dart';
import 'package:client_flutter/features/official_agent/official_model_router.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_model.dart';

// `jingyu_documents` is a pure-Dart workspace package that `client_flutter` does
// not (yet) list in pubspec.yaml; PR2's write scope excludes pubspec changes.
// Importing the source directly lets the test validate the synthetic document
// IR with the real `validateDocumentIr` instead of re-implementing it. No files
// in `packages/jingyu_documents` are modified.
// ignore: avoid_relative_lib_imports
import '../../../packages/jingyu_documents/lib/jingyu_documents.dart'
    show validateDocumentIr;

const String _owner = 'owner-1';
const String _ai = 'ai-1';
const String _model = 'qwen2.5-0.5b-q4km';
const String _taskId = 'task-flight-01';
const String _persona = 'P0：测试人格：你是鲸言助手，回答简洁可靠。';
const String _note01 = '会议纪要：周五 18:00 发布 G3c 公开层验收。\n负责人：小鲸。';
const String _note02 = '待办：补充 G6 真实文档二次修改的证据。';
const String _artifactId = 'fixture-doc-01';

final String _taskHash = sha256
    .convert(utf8.encode(_taskId))
    .toString()
    .substring(0, 8);

String _repeat(String value, int times) =>
    List<String>.filled(times, value).join();

AgentModelTool get _readFileTool => AgentModelTool(
  name: 'read_file',
  description: 'Read a UTF-8 text file inside the allowed workspace.',
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'fileId': <String, Object?>{
        'type': 'string',
        'description': 'Workspace file identifier.',
      },
      'maxBytes': <String, Object?>{
        'type': 'integer',
        'description': 'Maximum number of bytes to return.',
      },
    },
    'required': <Object?>['fileId'],
    'additionalProperties': false,
  },
);

AgentModelTool get _createDocumentTool => AgentModelTool(
  name: 'create_document',
  description: 'Create a document in the test fixture store and return an explicitly synthetic receipt.',
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'title': <String, Object?>{'type': 'string'},
      'paragraphs': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'text': <String, Object?>{'type': 'string'},
            'style': <String, Object?>{'type': 'string'},
          },
          'required': <Object?>['text'],
          'additionalProperties': false,
        },
      },
    },
    'required': <Object?>['title', 'paragraphs'],
    'additionalProperties': false,
  },
);

AgentModelTool get _modifyDocumentTool => AgentModelTool(
  name: 'modify_document',
  description: 'Modify an existing fixture document by artifactId and baseVersion and return an explicitly synthetic receipt.',
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'artifactId': <String, Object?>{'type': 'string'},
      'baseVersion': <String, Object?>{'type': 'integer'},
      'paragraphs': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'text': <String, Object?>{'type': 'string'},
            'style': <String, Object?>{'type': 'string'},
          },
          'required': <Object?>['text'],
          'additionalProperties': false,
        },
      },
    },
    'required': <Object?>['artifactId', 'baseVersion', 'paragraphs'],
    'additionalProperties': false,
  },
);

// ---------------------------------------------------------------------------
// Scripted local engine (fixture model output, not a real model)
// ---------------------------------------------------------------------------

final class _Script {
  _Script({required this.chunks, this.hold});

  final List<String> chunks;
  final Completer<void>? hold;
}

final class _FakeLlamaAdapter implements LocalLlamaAdapter {
  final List<_Script> scripts = <_Script>[];
  final List<List<LocalModelMessage>> messageLog = <List<LocalModelMessage>>[];
  int loadCalls = 0;
  int generateCalls = 0;
  int stopCalls = 0;
  int? lastMaxTokens;
  double? lastTemperature;
  StreamController<String>? _active;

  void enqueue(String output, {int chunkSize = 0, Completer<void>? hold}) {
    final runes = output.runes.toList(growable: false);
    final chunks = <String>[];
    if (chunkSize <= 0) {
      chunks.add(output);
    } else {
      for (var i = 0; i < runes.length; i += chunkSize) {
        final end = i + chunkSize > runes.length ? runes.length : i + chunkSize;
        chunks.add(String.fromCharCodes(runes.sublist(i, end)));
      }
    }
    scripts.add(_Script(chunks: chunks, hold: hold));
  }

  @override
  Future<void> load(String path, int contextSize, int threads) async {
    loadCalls += 1;
  }

  @override
  Stream<String> generate(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    required double temperature,
  }) {
    generateCalls += 1;
    messageLog.add(List<LocalModelMessage>.of(messages));
    lastMaxTokens = maxTokens;
    lastTemperature = temperature;
    final script = scripts.isEmpty
        ? _Script(chunks: const <String>[])
        : scripts.removeAt(0);
    late final StreamController<String> controller;
    var consumerCancelled = false;
    controller = StreamController<String>();
    _active = controller;
    controller.onCancel = () {
      consumerCancelled = true;
      if (identical(_active, controller)) _active = null;
    };
    scheduleMicrotask(() async {
      for (final chunk in script.chunks) {
        if (consumerCancelled || controller.isClosed) return;
        controller.add(chunk);
        await Future<void>.delayed(Duration.zero);
      }
      final hold = script.hold;
      if (hold != null) await hold.future;
      if (consumerCancelled || controller.isClosed) return;
      await controller.close();
    });
    return controller.stream;
  }

  @override
  Future<void> stop() async {
    stopCalls += 1;
    final current = _active;
    _active = null;
    if (current != null && !current.isClosed) await current.close();
  }

  @override
  Future<void> dispose() async {
    await stop();
  }
}

final class _EngineRuntime implements LocalOfficialModelRuntime {
  _EngineRuntime(this.engine);

  final LlamaLocalModelEngine engine;
  @override
  bool supported = true;
  @override
  bool installed = true;
  @override
  bool selected = true;
  int ensureReadyCalls = 0;
  int cancelCalls = 0;
  int closeCalls = 0;

  @override
  LocalModelSpec get spec => localModelCatalog.single;

  @override
  Future<void> ensureReady() async {
    ensureReadyCalls += 1;
  }

  @override
  Stream<String> streamChat(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    double temperature = 0,
    Duration timeout = const Duration(seconds: 60),
    int maxReplyBytes = 64 * 1024,
  }) => engine.streamChat(
    messages,
    maxTokens: maxTokens,
    temperature: temperature,
    timeout: timeout,
    maxReplyBytes: maxReplyBytes,
  );

  @override
  Future<void> cancel() async {
    cancelCalls += 1;
    await engine.cancel();
  }

  @override
  Future<void> close() async {
    closeCalls += 1;
    try {
      await engine.cancel();
    } on Object {
      // Best effort; the harness disposes the engine afterwards.
    }
  }
}

// ---------------------------------------------------------------------------
// Counting network ports (must never be called)
// ---------------------------------------------------------------------------

final class _NetworkProbe {
  int httpClientAttempts = 0;
}

final class _CountingOnline implements OfficialModelOnlinePort {
  int streamCalls = 0;
  int completeCalls = 0;
  bool closed = false;

  @override
  Stream<AgentModelEvent> stream({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
  }) {
    streamCalls += 1;
    throw StateError('online port must not be used on the local route');
  }

  @override
  Future<AgentModelTurnResult> complete({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
  }) async {
    completeCalls += 1;
    throw StateError('online port must not be used on the local route');
  }

  @override
  void close() {
    closed = true;
  }
}

final class _CountingCredentials implements OfficialModelCredentialResolver {
  int resolveCalls = 0;

  @override
  Future<OfficialModelCredential?> resolve(AgentModelRoute route) async {
    resolveCalls += 1;
    return null;
  }
}

// ---------------------------------------------------------------------------
// Real read-only workspace tool
// ---------------------------------------------------------------------------

final class _WorkspaceReadTool {
  _WorkspaceReadTool(this.root);

  final Directory root;

  static final RegExp _safeFileId = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$',
  );
  static const int defaultMaxBytes = 4096;
  static const int maxLimitBytes = 8192;

  AgentToolResult _error(AgentToolCall call, String code) => AgentToolResult(
    toolCallId: call.id,
    name: call.name,
    content: jsonEncode(<String, Object?>{
      'executionKind': AgentToolResult.executionKindReal,
      'error': code,
    }),
    executionKind: AgentToolResult.executionKindReal,
    isError: true,
  );

  bool _insideRoot(String rootReal, String resolved) {
    final sep = Platform.pathSeparator;
    final prefix = rootReal.endsWith(sep) ? rootReal : '$rootReal$sep';
    if (Platform.isWindows) {
      return resolved.toLowerCase().startsWith(prefix.toLowerCase());
    }
    return resolved.startsWith(prefix);
  }

  /// Executes `read_file` against the confined [root].
  ///
  /// Rejects anything that is not a plain safe file name (absolute paths,
  /// separators, `..`, drive/stream colons), resolves symlinks/junctions and
  /// rejects any target outside the real root, rejects non-files and binary
  /// content, and caps the returned bytes with `maxBytes` (default 4096, at
  /// most 8192). Small files are read with `File.readAsString`.
  Future<AgentToolResult> execute(AgentToolCall call) async {
    final args = call.arguments();
    final fileId = args['fileId'];
    if (fileId is! String || !_safeFileId.hasMatch(fileId)) {
      return _error(call, 'invalid_file_id');
    }
    final rawMaxBytes = args['maxBytes'];
    final maxBytes = rawMaxBytes ?? defaultMaxBytes;
    if (maxBytes is! int || maxBytes < 1 || maxBytes > maxLimitBytes) {
      return _error(call, 'max_bytes_out_of_range');
    }
    final String rootReal;
    try {
      rootReal = await root.resolveSymbolicLinks();
    } on FileSystemException {
      return _error(call, 'workspace_unavailable');
    }
    final candidate = File(
      '${root.absolute.path}${Platform.pathSeparator}$fileId',
    );
    final String resolved;
    try {
      resolved = await candidate.resolveSymbolicLinks();
    } on FileSystemException {
      return _error(call, 'file_not_found');
    }
    if (!_insideRoot(rootReal, resolved)) return _error(call, 'path_escape');
    final FileSystemEntityType type;
    try {
      type = await FileSystemEntity.type(resolved);
    } on FileSystemException {
      return _error(call, 'file_not_found');
    }
    if (type != FileSystemEntityType.file) return _error(call, 'not_a_file');
    try {
      final file = File(resolved);
      final size = await file.length();
      String content;
      if (size <= maxBytes) {
        content = await file.readAsString();
      } else {
        final handle = await file.open();
        try {
          content = utf8.decode(
            await handle.read(maxBytes),
            allowMalformed: true,
          );
        } finally {
          await handle.close();
        }
      }
      if (content.contains('\u0000')) return _error(call, 'binary_file');
      return AgentToolResult(
        toolCallId: call.id,
        name: call.name,
        content: content,
        executionKind: AgentToolResult.executionKindReal,
      );
    } on FileSystemException {
      return _error(call, 'file_read_failed');
    } on FormatException {
      return _error(call, 'file_read_failed');
    }
  }
}

// ---------------------------------------------------------------------------
// Test-only synthetic document receipts
// ---------------------------------------------------------------------------

final class _SyntheticDocumentStore {
  final Map<String, ({int version, Map<String, Object?> ir})> _documents =
      <String, ({int version, Map<String, Object?> ir})>{};
  int createCalls = 0;
  int modifyCalls = 0;

  int? versionOf(String artifactId) => _documents[artifactId]?.version;
  Map<String, Object?>? irOf(String artifactId) => _documents[artifactId]?.ir;

  AgentToolResult _error(AgentToolCall call, String code) => AgentToolResult(
    toolCallId: call.id,
    name: call.name,
    content: jsonEncode(<String, Object?>{
      'executionKind': AgentToolResult.executionKindSynthetic,
      'note': 'test-only synthetic error receipt; nothing was written',
      'error': code,
    }),
    executionKind: AgentToolResult.executionKindSynthetic,
    isError: true,
  );

  AgentToolResult _receipt(
    AgentToolCall call, {
    required int version,
    int? baseVersion,
    required Map<String, Object?> ir,
  }) {
    final receipt = <String, Object?>{
      'executionKind': AgentToolResult.executionKindSynthetic,
      'note': 'test-only synthetic receipt; no real document engine or file was written',
      'artifactId': _artifactId,
      'version': version,
      'baseVersion': ?baseVersion,
      'format': 'docx',
      'documentIr': ir,
    };
    return AgentToolResult(
      toolCallId: call.id,
      name: call.name,
      content: jsonEncode(receipt),
      executionKind: AgentToolResult.executionKindSynthetic,
    );
  }

  Map<String, Object?> _docxIr(String title, Object? paragraphs) {
    if (title.isEmpty || paragraphs is! List) {
      throw const FormatException('invalid fixture document arguments');
    }
    final ir = <String, Object?>{
      'schemaVersion': 1,
      'kind': 'docx',
      'title': title,
      'paragraphs': <Object?>[
        for (final raw in paragraphs)
          if (raw is Map)
            <String, Object?>{
              'text': raw['text'],
              'style': raw['style'] ?? 'body',
            },
      ],
    };
    // The real shared document IR validator (no second document engine here).
    return validateDocumentIr(ir).toJson();
  }

  Future<AgentToolResult> createDocument(AgentToolCall call) async {
    createCalls += 1;
    final args = call.arguments();
    final Map<String, Object?> ir;
    try {
      ir = _docxIr(args['title'] as String, args['paragraphs']);
    } on Object {
      return _error(call, 'invalid_document_ir');
    }
    if (_documents.containsKey(_artifactId)) {
      return _error(call, 'artifact_exists');
    }
    _documents[_artifactId] = (version: 1, ir: ir);
    return _receipt(call, version: 1, ir: ir);
  }

  Future<AgentToolResult> modifyDocument(AgentToolCall call) async {
    modifyCalls += 1;
    final args = call.arguments();
    final id = args['artifactId'];
    final baseVersion = args['baseVersion'];
    final paragraphs = args['paragraphs'];
    if (id is! String || baseVersion is! int || paragraphs is! List) {
      return _error(call, 'invalid_arguments');
    }
    final existing = _documents[id];
    if (existing == null) return _error(call, 'artifact_unknown');
    if (existing.version != baseVersion) {
      return _error(call, 'version_conflict');
    }
    final Map<String, Object?> nextIr;
    try {
      nextIr = _docxIr(existing.ir['title']! as String, paragraphs);
    } on Object {
      return _error(call, 'invalid_document_ir');
    }
    final nextVersion = existing.version + 1;
    _documents[id] = (version: nextVersion, ir: nextIr);
    return _receipt(
      call,
      version: nextVersion,
      baseVersion: baseVersion,
      ir: nextIr,
    );
  }
}

final class _Toolbox {
  _Toolbox({required this.workspace, required this.documents});

  final _WorkspaceReadTool workspace;
  final _SyntheticDocumentStore documents;

  List<AgentModelTool> get tools => <AgentModelTool>[
    _readFileTool,
    _createDocumentTool,
    _modifyDocumentTool,
  ];

  Future<AgentToolResult> execute(AgentToolCall call) async {
    switch (call.name) {
      case 'read_file':
        return workspace.execute(call);
      case 'create_document':
        return documents.createDocument(call);
      case 'modify_document':
        return documents.modifyDocument(call);
      default:
        throw StateError('unexpected tool ${call.name}');
    }
  }
}

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

final class _FlightHarness {
  _FlightHarness({
    required this.temp,
    required this.weights,
    required this.workspaceDir,
    required this.outsideDir,
    required this.adapter,
    required this.engine,
    required this.runtime,
    required this.persistence,
    required this.ledger,
    required this.backend,
    required this.officialStore,
    required this.router,
    required this.binding,
    required this.online,
    required this.credentials,
    required this.toolbox,
  });

  final Directory temp;
  final Directory weights;
  final Directory workspaceDir;
  final Directory outsideDir;
  final _FakeLlamaAdapter adapter;
  final LlamaLocalModelEngine engine;
  final _EngineRuntime runtime;
  final InMemoryOfficialLocalToolCallLedgerPersistence persistence;
  final OfficialLocalToolCallLedger ledger;
  final LocalEngineOfficialModelBackend backend;
  final LocalAgentMaterialStore officialStore;
  final OfficialModelRouter router;
  final OfficialModelBinding binding;
  final _CountingOnline online;
  final _CountingCredentials credentials;
  final _Toolbox toolbox;

  AgentModelRequest request({
    required List<AgentModelMessage> messages,
    List<AgentModelTool>? tools,
    int maxOutputTokens = 256,
  }) => AgentModelRequest(
    model: _model,
    messages: messages,
    tools: tools ?? toolbox.tools,
    maxOutputTokens: maxOutputTokens,
    stream: true,
  );

  Stream<AgentModelEvent> complete(
    AgentModelRequest request, {
    required String requestId,
  }) => router.complete(
    ownerAccountId: _owner,
    aiAccountId: _ai,
    authGeneration: binding.authGeneration,
    modelRevision: binding.modelRevision,
    runtimeGeneration: 1,
    requestId: requestId,
    request: request,
  );

  Future<List<AgentModelEvent>> runTurn(
    AgentModelRequest request, {
    required String requestId,
  }) => complete(request, requestId: requestId).toList();

  Future<void> dispose() async {
    router.close();
    await pumpEventQueue();
    await engine.dispose();
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  }
}

Future<_FlightHarness> _createHarness({
  String taskId = _taskId,
  bool selected = true,
}) async {
  final temp = await Directory.systemTemp.createTemp('jingyu-g3c-flight-');
  final weights = Directory('${temp.path}${Platform.pathSeparator}weights');
  await weights.create();
  final modelFile = File(
    '${weights.path}${Platform.pathSeparator}qwen2.5-0.5b-q4km.gguf',
  );
  await modelFile.writeAsBytes(const <int>[71, 71, 85, 70, 1, 2, 3, 4]);
  final adapter = _FakeLlamaAdapter();
  final engine = LlamaLocalModelEngine(
    root: weights,
    adapterFactory: () => adapter,
  );
  await engine.load(modelFile, contextSize: 2048, threads: 4);
  final runtime = _EngineRuntime(engine)..selected = selected;

  final workspaceDir = Directory(
    '${temp.path}${Platform.pathSeparator}workspace',
  );
  await workspaceDir.create();
  final outsideDir = Directory('${temp.path}${Platform.pathSeparator}outside');
  await outsideDir.create();
  await File('${workspaceDir.path}${Platform.pathSeparator}note-01')
      .writeAsString(_note01, flush: true);
  await File('${workspaceDir.path}${Platform.pathSeparator}note-02')
      .writeAsString(_note02, flush: true);
  await File('${workspaceDir.path}${Platform.pathSeparator}long.txt')
      .writeAsString('0123456789abcdefghij', flush: true);
  await File('${outsideDir.path}${Platform.pathSeparator}secret.txt')
      .writeAsString('outside-secret-must-not-leak', flush: true);

  final documents = _SyntheticDocumentStore();
  final toolbox = _Toolbox(
    workspace: _WorkspaceReadTool(workspaceDir),
    documents: documents,
  );

  final persistence = InMemoryOfficialLocalToolCallLedgerPersistence();
  final ledger = await OfficialLocalToolCallLedger.load(persistence);
  final backend = LocalEngineOfficialModelBackend(
    runtime: runtime,
    ledger: ledger,
    taskId: taskId,
  );

  final online = _CountingOnline();
  final credentials = _CountingCredentials();
  final store = await LocalAgentMaterialStore.load(
    InMemoryLocalAgentMaterialPersistence(),
  );
  final profile = LocalAgentProfile.local(
    ownerAccountId: _owner,
    aiAccountId: _ai,
    aiDisplayName: '小鲸',
    persona: LocalPersonaSnapshot.fromText(version: 1, text: _persona),
  );
  store.upsertProfile(profile, nowMs: 1000);
  store.setAuthorization(
    LocalAgentAuthorization.local(
      ownerAccountId: _owner,
      aiAccountId: _ai,
      conversationId: 'conv-1',
      grantEnabled: true,
      grantRevision: 1,
    ),
    nowMs: 1000,
  );
  final router = OfficialModelRouter(
    store: store,
    localBackend: backend,
    online: online,
    credentials: credentials,
    runtimeGeneration: 1,
    now: () => DateTime.fromMillisecondsSinceEpoch(2000, isUtc: true),
  );
  router.authorizeModels(
    ownerAccountId: _owner,
    aiAccountId: _ai,
    pairs: const <AgentModelPair>[(providerId: 'local', modelId: _model)],
  );
  final binding = router.selectModel(
    ownerAccountId: _owner,
    aiAccountId: _ai,
    route: localOfficialModelRoute(),
  );
  return _FlightHarness(
    temp: temp,
    weights: weights,
    workspaceDir: workspaceDir,
    outsideDir: outsideDir,
    adapter: adapter,
    engine: engine,
    runtime: runtime,
    persistence: persistence,
    ledger: ledger,
    backend: backend,
    officialStore: store,
    router: router,
    binding: binding,
    online: online,
    credentials: credentials,
    toolbox: toolbox,
  );
}

Future<T> _inAirplaneMode<T>(_NetworkProbe probe, Future<T> Function() body) =>
    HttpOverrides.runZoned<Future<T>>(
      body,
      createHttpClient: (SecurityContext? context) {
        probe.httpClientAttempts += 1;
        throw StateError('airplane mode: network disabled');
      },
    );

/// Executes tool calls and back-fills them as `role: tool` messages in
/// completion order (deliberately not call order when [delays] differ).
Future<({List<AgentModelMessage> messages, List<int> completionOrder})>
_executeToolCalls(
  _Toolbox toolbox,
  List<AgentToolCall> calls, {
  List<Duration>? delays,
}) async {
  final completions = <(int, AgentToolResult)>[];
  await Future.wait(<Future<void>>[
    for (var i = 0; i < calls.length; i++)
      Future<void>(() async {
        final delay = delays == null || delays.isEmpty
            ? Duration.zero
            : delays[i];
        if (delay > Duration.zero) await Future<void>.delayed(delay);
        final result = await toolbox.execute(calls[i]);
        completions.add((i, result));
      }),
  ]);
  return (
    messages: <AgentModelMessage>[
      for (final completion in completions)
        AgentModelMessage.tool(
          toolCallId: completion.$2.toolCallId,
          content: completion.$2.content,
          name: completion.$2.name,
        ),
    ],
    completionOrder: <int>[for (final completion in completions) completion.$1],
  );
}

String _promptSentToEngine(_FlightHarness h, int turn) =>
    formatLocalChatMl(h.adapter.messageLog[turn]);

void _expectNoNetwork(_FlightHarness h, _NetworkProbe probe) {
  expect(probe.httpClientAttempts, 0);
  expect(h.online.streamCalls, 0);
  expect(h.online.completeCalls, 0);
  expect(h.credentials.resolveCalls, 0);
}

void main() {
  test('airplane-zone HttpClient factory throws and is counted', () {
    final probe = _NetworkProbe();
    expect(
      () => _inAirplaneMode<void>(probe, () async {
        HttpClient();
      }),
      throwsA(isA<StateError>()),
    );
  });

  test(
    'first visible delta from the fixture stream precedes the terminal event',
    () async {
      final probe = _NetworkProbe();
      await _inAirplaneMode<void>(probe, () async {
        final h = await _createHarness();
        addTearDown(h.dispose);
        h.adapter.enqueue('你好，世界！<|im_end|>', chunkSize: 1);
        final stopwatch = Stopwatch()..start();
        double? firstDeltaMs;
        final events = <AgentModelEvent>[];
        await for (final event in h.complete(
          h.request(
            messages: <AgentModelMessage>[
              AgentModelMessage.system(_persona),
              AgentModelMessage.user('你好。'),
            ],
            tools: const <AgentModelTool>[],
          ),
          requestId: 'req-first-delta',
        )) {
          if (event is AgentModelTextDelta && firstDeltaMs == null) {
            firstDeltaMs = stopwatch.elapsedMicroseconds / 1000.0;
          }
          events.add(event);
        }
        stopwatch.stop();
        final terminalMs = stopwatch.elapsedMicroseconds / 1000.0;
        expect(firstDeltaMs, isNotNull);
        final deltaMs = firstDeltaMs!;
        expect(deltaMs, lessThanOrEqualTo(terminalMs));
        expect(deltaMs, lessThan(1000));
        final completed = events.last as AgentModelCompleted;
        expect(completed.result.text, '你好，世界！');
        expect(completed.result.finishReason, AgentModelFinishReason.stop);
        _expectNoNetwork(h, probe);
      });
    },
  );

  group('airplane-mode local tool loop through OfficialModelRouter', () {
    test('real read_file -> synthetic document create -> modify by artifact ID/version, zero network', () async {
      final probe = _NetworkProbe();
      final harnessHolder = <_FlightHarness>[];
      final callIds = <String>[];
      var finalText = '';

      await _inAirplaneMode<void>(probe, () async {
        final h = await _createHarness();
        harnessHolder.add(h);
        addTearDown(h.dispose);

        final taskHash = _taskHash;
        // Turn 0: model fixture output asks to read note-01. Intermediate
        // text is emitted as deltas; the call markup is not.
        h.adapter.enqueue(
          '我先读取 note-01。\n'
          '<tool_call>\n'
          '{"name": "read_file", "arguments": {"fileId": "note-01"}}\n'
          '</tool_call>',
          chunkSize: 7,
        );
        final baseMessages = <AgentModelMessage>[
          AgentModelMessage.system(_persona),
          AgentModelMessage.user('请先读取 note-01 的会议纪要，再生成周报文档。'),
        ];
        final turn0 = await h.runTurn(
          h.request(messages: baseMessages),
          requestId: 'req-flight-0',
        );
        expect(turn0.whereType<AgentModelFailed>(), isEmpty);
        expect(
          turn0.whereType<AgentModelTextDelta>().map((e) => e.delta).join(),
          '我先读取 note-01。',
        );
        final completed0 = turn0.last as AgentModelCompleted;
        expect(
          completed0.result.finishReason,
          AgentModelFinishReason.toolCalls,
        );
        final readCall = completed0.result.toolCalls.single;
        expect(readCall.id, 'call_qwen_${taskHash}_t0_0');
        expect(readCall.name, 'read_file');
        expect(readCall.argumentsJson, '{"fileId":"note-01"}');
        callIds.add(readCall.id);
        expect(h.ledger.lookupById(readCall.id)?.turnIndex, 0);

        // Execute the real read-only tool; the actual file content comes back.
        final readResult = await h.toolbox.execute(readCall);
        expect(readResult.isError, isFalse);
        expect(readResult.executionKind, AgentToolResult.executionKindReal);
        expect(readResult.toolCallId, readCall.id);
        expect(readResult.name, 'read_file');
        expect(readResult.content, _note01);
        expect(
          await File('${h.workspaceDir.path}${Platform.pathSeparator}note-01')
              .readAsString(),
          _note01,
        );

        final afterRead = <AgentModelMessage>[
          ...baseMessages,
          AgentModelMessage.assistant('', toolCalls: <AgentToolCall>[readCall]),
          readResult.toMessage(),
        ];

        // Turn 1: create a document from the read content (synthetic receipt).
        h.adapter.enqueue(
          '<tool_call>\n'
          '{"name": "create_document", "arguments": {"title": "G3c 周报", "paragraphs": [{"text": "本机只读工具与合成回执闭环已接通。", "style": "body"}, {"text": "G6 待验：真实文档生成与按产物 ID 二次修改。", "style": "body"}]}}\n'
          '</tool_call>',
          chunkSize: 11,
        );
        final turn1 = await h.runTurn(
          h.request(messages: afterRead),
          requestId: 'req-flight-1',
        );
        final completed1 = turn1.last as AgentModelCompleted;
        expect(completed1.result.toolCalls, hasLength(1));
        final createCall = completed1.result.toolCalls.single;
        expect(createCall.id, 'call_qwen_${taskHash}_t1_0');
        expect(createCall.name, 'create_document');
        callIds.add(createCall.id);
        // The second request (turn 1 prompt) was back-filled with the real
        // file content inside a <tool_response> block.
        final prompt1 = _promptSentToEngine(h, 1);
        expect(
          prompt1,
          contains('<tool_response>\n$_note01\n</tool_response>'),
        );
        expect(
          prompt1,
          contains(
            '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-01"}}\n</tool_call>',
          ),
        );
        expect(prompt1.endsWith('<|im_start|>assistant\n'), isTrue);

        final createResult = await h.toolbox.execute(createCall);
        expect(createResult.isError, isFalse);
        expect(
          createResult.executionKind,
          AgentToolResult.executionKindSynthetic,
        );
        final receipt1 =
            jsonDecode(createResult.content) as Map<String, Object?>;
        expect(receipt1['executionKind'], 'synthetic');
        expect(receipt1['artifactId'], _artifactId);
        expect(receipt1['version'], 1);
        expect(receipt1['format'], 'docx');
        expect(h.toolbox.documents.versionOf(_artifactId), 1);
        final ir1 = (receipt1['documentIr']! as Map).cast<String, Object?>();
        expect(validateDocumentIr(ir1).kind, 'docx');
        expect((ir1['paragraphs']! as List).first, <String, Object?>{
          'text': '本机只读工具与合成回执闭环已接通。',
          'style': 'body',
        });

        final afterCreate = <AgentModelMessage>[
          ...afterRead,
          AgentModelMessage.assistant(
            '',
            toolCalls: <AgentToolCall>[createCall],
          ),
          createResult.toMessage(),
        ];

        // Turn 2: modify the created document by artifactId + baseVersion 1.
        h.adapter.enqueue(
          '<tool_call>\n'
          '{"name": "modify_document", "arguments": {"artifactId": "fixture-doc-01", "baseVersion": 1, "paragraphs": [{"text": "本机只读工具与合成回执闭环已接通。", "style": "body"}, {"text": "G6 待验：真实文档生成与按产物 ID 二次修改（已更新）。", "style": "body"}]}}\n'
          '</tool_call>',
          chunkSize: 13,
        );
        final turn2 = await h.runTurn(
          h.request(messages: afterCreate),
          requestId: 'req-flight-2',
        );
        final completed2 = turn2.last as AgentModelCompleted;
        final modifyCall = completed2.result.toolCalls.single;
        expect(modifyCall.id, 'call_qwen_${taskHash}_t2_0');
        expect(modifyCall.name, 'modify_document');
        callIds.add(modifyCall.id);
        final modifyArgs = modifyCall.arguments();
        expect(modifyArgs['artifactId'], _artifactId);
        expect(modifyArgs['baseVersion'], 1);
        // The request for this second modification round carries the first
        // round's synthetic receipt (same artifactId, version 1).
        final prompt2 = _promptSentToEngine(h, 2);
        expect(
          prompt2,
          contains('<tool_response>\n{"executionKind":"synthetic"'),
        );
        expect(prompt2, contains('"artifactId":"$_artifactId"'));
        expect(prompt2, contains('"version":1'));
        final createToolMessage = afterCreate.last;
        expect(createToolMessage.role, 'tool');
        expect(
          createToolMessage.content,
          contains('"artifactId":"$_artifactId"'),
        );
        expect(createToolMessage.content, contains('"version":1'));

        final modifyResult = await h.toolbox.execute(modifyCall);
        expect(modifyResult.isError, isFalse);
        expect(
          modifyResult.executionKind,
          AgentToolResult.executionKindSynthetic,
        );
        final receipt2 =
            jsonDecode(modifyResult.content) as Map<String, Object?>;
        expect(receipt2['executionKind'], 'synthetic');
        expect(receipt2['artifactId'], _artifactId);
        expect(receipt2['version'], 2);
        expect(receipt2['baseVersion'], 1);
        expect(h.toolbox.documents.versionOf(_artifactId), 2);
        final ir2 = (receipt2['documentIr']! as Map).cast<String, Object?>();
        expect(validateDocumentIr(ir2).kind, 'docx');
        expect((ir2['paragraphs']! as List).last, <String, Object?>{
          'text': 'G6 待验：真实文档生成与按产物 ID 二次修改（已更新）。',
          'style': 'body',
        });

        final afterModify = <AgentModelMessage>[
          ...afterCreate,
          AgentModelMessage.assistant(
            '',
            toolCalls: <AgentToolCall>[modifyCall],
          ),
          modifyResult.toMessage(),
        ];

        // Turn 3: final Chinese answer streamed in multi-rune-splitting chunks.
        h.adapter.enqueue(
          '已完成：已读取 note-01，基于 $_artifactId v1 生成 v2。<|im_end|>',
          chunkSize: 4,
        );
        final turn3 = await h.runTurn(
          h.request(messages: afterModify, tools: h.toolbox.tools),
          requestId: 'req-flight-3',
        );
        final deltas3 = <String>[
          for (final event in turn3)
            if (event is AgentModelTextDelta) event.delta,
        ];
        final completed3 = turn3.last as AgentModelCompleted;
        expect(completed3.result.finishReason, AgentModelFinishReason.stop);
        expect(completed3.result.toolCalls, isEmpty);
        expect(
          completed3.result.text,
          '已完成：已读取 note-01，基于 $_artifactId v1 生成 v2。',
        );
        expect(deltas3.join(), completed3.result.text);
        expect(deltas3.length, greaterThan(1));
        finalText = completed3.result.text;
        // The third prompt contains the v2 synthetic receipt inside
        // <tool_response>; the assistant/tool pair is back-filled in order.
        final prompt3 = _promptSentToEngine(h, 3);
        expect(prompt3, contains('"artifactId":"$_artifactId"'));
        expect(prompt3, contains('"version":2'));
        expect(prompt3, contains('"baseVersion":1'));
        expect(
          prompt3,
          contains('<tool_response>\n{"executionKind":"synthetic"'),
        );
        expect(prompt3.endsWith('<|im_start|>assistant\n'), isTrue);

        // Generated call IDs: stable, unique across turns, persisted and
        // addressable by toolCallId.
        expect(callIds, <String>[
          'call_qwen_${taskHash}_t0_0',
          'call_qwen_${taskHash}_t1_0',
          'call_qwen_${taskHash}_t2_0',
        ]);
        expect(callIds.toSet(), hasLength(3));
        expect(h.ledger.records, hasLength(3));
        expect(h.persistence.saveCalls, 3);
        for (var i = 0; i < callIds.length; i++) {
          final record = h.ledger.lookupById(callIds[i])!;
          expect(record.turnIndex, i);
          expect(record.callIndex, 0);
          expect(record.taskId, _taskId);
        }
        expect(h.ledger.lookupById(callIds[1])?.toolName, 'create_document');
        expect(h.ledger.lookupById(callIds[2])?.toolName, 'modify_document');
        // Fixture output went through the real engine adapter once per turn.
        expect(h.adapter.generateCalls, 4);
        expect(h.adapter.messageLog, hasLength(4));
        expect(h.runtime.ensureReadyCalls, greaterThanOrEqualTo(4));
        expect(h.online.streamCalls, 0);
        expect(h.online.completeCalls, 0);
        expect(h.credentials.resolveCalls, 0);
      });

      final h = harnessHolder.single;
      expect(h.online.streamCalls, 0);
      expect(h.online.completeCalls, 0);
      expect(h.credentials.resolveCalls, 0);
      expect(probe.httpClientAttempts, 0);
      expect(finalText, contains('fixture-doc-01'));
    });

    test('parallel tool completions resolve out of order and back-fill in call order, paired by ID', () async {
      final probe = _NetworkProbe();
      await _inAirplaneMode<void>(probe, () async {
        final h = await _createHarness();
        addTearDown(h.dispose);
        h.adapter.enqueue(
          '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-01"}}\n</tool_call>\n'
          '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-02"}}\n</tool_call>',
          chunkSize: 9,
        );
        final baseMessages = <AgentModelMessage>[
          AgentModelMessage.system(_persona),
          AgentModelMessage.user('同时读取 note-01 和 note-02。'),
        ];
        final turn0 = await h.runTurn(
          h.request(messages: baseMessages),
          requestId: 'req-parallel-0',
        );
        final calls = (turn0.last as AgentModelCompleted).result.toolCalls;
        expect(calls, hasLength(2));
        expect(calls.map((call) => call.id).toList(), <String>[
          'call_qwen_${_taskHash}_t0_0',
          'call_qwen_${_taskHash}_t0_1',
        ]);
        expect(calls.map((call) => call.name).toList(), <String>[
          'read_file',
          'read_file',
        ]);
        expect(calls.map((call) => call.argumentsJson).toList(), <String>[
          '{"fileId":"note-01"}',
          '{"fileId":"note-02"}',
        ]);

        // Execute concurrently: note-02 (index 1) finishes before note-01
        // (index 0), so completion order is [1, 0].
        final executed = await _executeToolCalls(
          h.toolbox,
          calls,
          delays: const <Duration>[
            Duration(milliseconds: 40),
            Duration(milliseconds: 5),
          ],
        );
        expect(executed.completionOrder, <int>[1, 0]);
        expect(executed.messages, hasLength(2));
        // Results were produced in completion order (note-02 first) and are
        // paired to their calls by toolCallId, not by list position.
        expect(executed.messages[0].toolCallId, calls[1].id);
        expect(executed.messages[0].content, _note02);
        expect(executed.messages[1].toolCallId, calls[0].id);
        expect(executed.messages[1].content, _note01);
        expect(h.ledger.lookupById(calls[0].id)?.callIndex, 0);
        expect(h.ledger.lookupById(calls[1].id)?.callIndex, 1);

        // Back-fill the completion-ordered tool messages as-is; the template
        // must re-order them by the assistant's call order.
        h.adapter.enqueue('两个文件都读完了。<|im_end|>');
        final turn1 = await h.runTurn(
          h.request(
            messages: <AgentModelMessage>[
              ...baseMessages,
              AgentModelMessage.assistant('', toolCalls: calls),
              ...executed.messages,
            ],
          ),
          requestId: 'req-parallel-1',
        );
        final completed1 = turn1.last as AgentModelCompleted;
        expect(completed1.result.text, '两个文件都读完了。');
        final prompt1 = _promptSentToEngine(h, 1);
        final firstIndex = prompt1.indexOf(
          '<tool_response>\n$_note01\n</tool_response>',
        );
        final secondIndex = prompt1.indexOf(
          '<tool_response>\n$_note02\n</tool_response>',
        );
        expect(firstIndex, greaterThan(0));
        expect(secondIndex, greaterThan(firstIndex));
        expect(
          prompt1,
          contains(
            '<|im_start|>user\n'
            '<tool_response>\n$_note01\n</tool_response>\n'
            '<tool_response>\n$_note02\n</tool_response><|im_end|>\n',
          ),
        );
        // The assistant call block carries both calls in call order.
        final callBlock1 = prompt1.indexOf(
          '{"name": "read_file", "arguments": {"fileId": "note-01"}}',
        );
        final callBlock2 = prompt1.indexOf(
          '{"name": "read_file", "arguments": {"fileId": "note-02"}}',
        );
        expect(callBlock1, greaterThan(0));
        expect(callBlock2, greaterThan(callBlock1));
        expect(prompt1, isNot(contains('call_qwen')));
        expect(probe.httpClientAttempts, 0);
        expect(h.online.streamCalls, 0);
        expect(h.credentials.resolveCalls, 0);
      });
    });

    test(
      'local unavailable fails with local_model_unavailable and zero network',
      () async {
        final probe = _NetworkProbe();
        await _inAirplaneMode<void>(probe, () async {
          final h = await _createHarness(selected: false);
          addTearDown(h.dispose);
          final events = await h.runTurn(
            h.request(
              messages: <AgentModelMessage>[
                AgentModelMessage.system(_persona),
                AgentModelMessage.user('读取 note-01'),
              ],
            ),
            requestId: 'req-unavailable',
          );
          expect(events, hasLength(1));
          final failed = events.single as AgentModelFailed;
          expect(failed.failure, AgentModelFailure.unsupported);
          expect(failed.code, 'local_model_unavailable');
          expect(h.adapter.generateCalls, 0);
          expect(h.ledger.records, isEmpty);
          _expectNoNetwork(h, probe);
        });
      },
    );

    test('malformed, unclosed, unknown and schema-invalid tool calls are explicit failures and never execute', () async {
      final probe = _NetworkProbe();
      final cases =
          <(String, AgentModelFailure, String?, AgentModelFinishReason?)>[
            (
              '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-01"}}',
              AgentModelFailure.truncated,
              'unclosed_tool_call',
              AgentModelFinishReason.length,
            ),
            (
              '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-01"}\n</tool_call>',
              AgentModelFailure.toolArgumentsInvalid,
              'tool_arguments_malformed',
              null,
            ),
            (
              '<tool_call>\n{"name": "delete_file", "arguments": {"fileId": "note-01"}}\n</tool_call>',
              AgentModelFailure.toolUnregistered,
              'tool_unregistered',
              null,
            ),
            (
              '<tool_call>\n{"name": "read_file", "arguments": {"fileId": 42}}\n</tool_call>',
              AgentModelFailure.toolArgumentsInvalid,
              'tool_arguments_schema',
              null,
            ),
            (
              '我先说一句。\n<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-01"}}\n</tool_call>\n</tool_call>',
              AgentModelFailure.invalidResponse,
              'stray_tool_close',
              null,
            ),
          ];
      for (final entry in cases) {
        await _inAirplaneMode<void>(probe, () async {
          final h = await _createHarness();
          addTearDown(h.dispose);
          h.adapter.enqueue(entry.$1, chunkSize: 8);
          final events = await h.runTurn(
            h.request(
              messages: <AgentModelMessage>[
                AgentModelMessage.system(_persona),
                AgentModelMessage.user('读取 note-01'),
              ],
            ),
            requestId: 'req-degrade',
          );
          expect(
            events.whereType<AgentModelCompleted>(),
            isEmpty,
            reason: entry.$1,
          );
          final failed = events.last as AgentModelFailed;
          expect(failed.failure, entry.$2, reason: entry.$1);
          expect(failed.code, entry.$3, reason: entry.$1);
          expect(failed.finishReason, entry.$4, reason: entry.$1);
          expect(h.adapter.generateCalls, 1);
          expect(h.toolbox.documents.createCalls, 0);
          expect(h.toolbox.documents.modifyCalls, 0);
          expect(h.ledger.records, isEmpty, reason: entry.$1);
          _expectNoNetwork(h, probe);
        });
      }
    });

    test('budget exceeded and over-cap maxOutputTokens fail before any local generation', () async {
      final probe = _NetworkProbe();
      await _inAirplaneMode<void>(probe, () async {
        final h = await _createHarness();
        addTearDown(h.dispose);
        final overBudget = await h.runTurn(
          h.request(
            messages: <AgentModelMessage>[
              AgentModelMessage.system(_repeat('P', 8000)),
              AgentModelMessage.user('读取 note-01'),
            ],
          ),
          requestId: 'req-budget',
        );
        expect(overBudget, hasLength(1));
        var failed = overBudget.single as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.budgetExceeded);
        expect(failed.code, 'context_budget_exceeded');
        expect(h.adapter.generateCalls, 0);

        final overCap = await h.runTurn(
          h.request(
            messages: <AgentModelMessage>[
              AgentModelMessage.system(_persona),
              AgentModelMessage.user('读取 note-01'),
            ],
            maxOutputTokens: 513,
          ),
          requestId: 'req-over-cap',
        );
        expect(overCap, hasLength(1));
        failed = overCap.single as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.budgetExceeded);
        expect(failed.code, 'max_output_tokens_exceeded');
        expect(h.adapter.generateCalls, 0);
        expect(h.ledger.records, isEmpty);
        _expectNoNetwork(h, probe);
      });
    });

    test('text output hitting the output limit is surfaced as truncated/length (not a final answer)', () async {
      final probe = _NetworkProbe();
      await _inAirplaneMode<void>(probe, () async {
        final h = await _createHarness();
        addTearDown(h.dispose);
        final cutOff = _repeat('This answer keeps going. ', 6).trimRight();
        h.adapter.enqueue(cutOff, chunkSize: 17);
        final events = await h.runTurn(
          h.request(
            messages: <AgentModelMessage>[
              AgentModelMessage.system(_persona),
              AgentModelMessage.user('写一段很长的说明。'),
            ],
            tools: const <AgentModelTool>[],
            maxOutputTokens: 12,
          ),
          requestId: 'req-length',
        );
        expect(events.whereType<AgentModelCompleted>(), isEmpty);
        final failed = events.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.truncated);
        expect(failed.finishReason, AgentModelFinishReason.length);
        expect(failed.code, 'length');
        expect(
          events.whereType<AgentModelTextDelta>().map((e) => e.delta).join(),
          cutOff,
        );
        expect(h.adapter.generateCalls, 1);
        expect(h.ledger.records, isEmpty);
        _expectNoNetwork(h, probe);
      });
    });

    test('cancel mid-stream through the router ends cancelled and a fresh turn succeeds', () async {
      final probe = _NetworkProbe();
      await _inAirplaneMode<void>(probe, () async {
        final h = await _createHarness();
        addTearDown(h.dispose);
        final hold = Completer<void>();
        h.adapter.enqueue('部分输出', chunkSize: 2, hold: hold);
        final events = <AgentModelEvent>[];
        final done = Completer<void>();
        h
            .complete(
              h.request(
                messages: <AgentModelMessage>[
                  AgentModelMessage.system(_persona),
                  AgentModelMessage.user('读取 note-01'),
                ],
              ),
              requestId: 'req-cancel',
            )
            .listen(events.add, onDone: done.complete);
        await pumpEventQueue();
        expect(
          events.whereType<AgentModelTextDelta>().map((e) => e.delta).join(),
          '部分输出',
        );
        await h.router.cancel('req-cancel');
        await done.future.timeout(const Duration(seconds: 5));
        expect(events.whereType<AgentModelCompleted>(), isEmpty);
        expect(events.last, isA<AgentModelCancelled>());
        expect(h.toolbox.documents.createCalls, 0);

        // A late chunk from the cancelled generation must not complete it.
        hold.complete();
        await pumpEventQueue();
        expect(events.last, isA<AgentModelCancelled>());

        // Fresh turn after cancellation works end to end.
        h.adapter.enqueue('恢复后的新回答<|im_end|>', chunkSize: 3);
        final fresh = await h.runTurn(
          h.request(
            messages: <AgentModelMessage>[
              AgentModelMessage.system(_persona),
              AgentModelMessage.user('重新读取 note-01'),
            ],
          ),
          requestId: 'req-after-cancel',
        );
        final completed = fresh.last as AgentModelCompleted;
        expect(completed.result.finishReason, AgentModelFinishReason.stop);
        expect(completed.result.text, '恢复后的新回答');
        expect(h.adapter.generateCalls, 2);
        _expectNoNetwork(h, probe);
      });
    });
  });

  group('real read_file tool confinement (real temporary directory)', () {
    test('reads real file content and rejects escapes, unknown/non-file targets and oversized limits', () async {
      final temp = await Directory.systemTemp.createTemp('jingyu-g3c-tools-');
      final workspace = Directory(
        '${temp.path}${Platform.pathSeparator}workspace',
      );
      final outside = Directory('${temp.path}${Platform.pathSeparator}outside');
      await workspace.create();
      await outside.create();
      final note = File(
        '${workspace.path}${Platform.pathSeparator}note-01.txt',
      );
      await note.writeAsString(_note01, flush: true);
      final longFile = File(
        '${workspace.path}${Platform.pathSeparator}long.txt',
      );
      await longFile.writeAsString('0123456789abcdefghij', flush: true);
      final outsideSecret = File(
        '${outside.path}${Platform.pathSeparator}secret.txt',
      );
      await outsideSecret.writeAsString(
        'outside-secret-must-not-leak',
        flush: true,
      );
      var linkPath = '';
      if (Platform.isWindows) {
        // A directory junction needs no symlink privilege on Windows.
        linkPath = '${workspace.path}${Platform.pathSeparator}linkdir';
        final result = await Process.run('cmd', <String>[
          '/c',
          'mklink',
          '/J',
          linkPath,
          outside.path,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
      }
      addTearDown(() async {
        if (linkPath.isNotEmpty) {
          try {
            await Directory(linkPath).delete();
          } on Object {
            // Already removed or never created.
          }
        }
        if (await temp.exists()) {
          await temp.delete(recursive: true);
        }
      });

      final tool = _WorkspaceReadTool(workspace);
      Future<AgentToolResult> read(Object? fileId, {int? maxBytes}) {
        final call = AgentToolCall(
          id: 'call_tool_test',
          name: 'read_file',
          argumentsJson: jsonEncode(<String, Object?>{
            'fileId': fileId,
            'maxBytes': ?maxBytes,
          }),
        );
        return tool.execute(call);
      }

      String errorCode(AgentToolResult result) =>
          ((jsonDecode(result.content) as Map)['error'] as String?) ?? '';

      // Real content flows out of the real file.
      final ok = await read('note-01.txt');
      expect(ok.isError, isFalse);
      expect(ok.executionKind, AgentToolResult.executionKindReal);
      expect(ok.toolCallId, 'call_tool_test');
      expect(ok.name, 'read_file');
      expect(ok.content, _note01);

      // Bounded byte/char limit: long.txt truncated to maxBytes.
      final bounded = await read('long.txt', maxBytes: 5);
      expect(bounded.isError, isFalse);
      expect(bounded.content, '01234');
      final full = await read('long.txt');
      expect(full.content, '0123456789abcdefghij');
      final tooLarge = await read('long.txt', maxBytes: 99999);
      expect(tooLarge.isError, isTrue);
      expect(errorCode(tooLarge), 'max_bytes_out_of_range');

      // Unknown file and directory targets.
      final missing = await read('missing.txt');
      expect(missing.isError, isTrue);
      expect(errorCode(missing), 'file_not_found');
      final directory = await read('sub');
      expect(directory.isError, isTrue);
      expect(
        errorCode(directory),
        isIn(<String>['invalid_file_id', 'file_not_found']),
      );
      await Directory('${workspace.path}${Platform.pathSeparator}sub').create();
      final existingDirectory = await read('sub');
      expect(existingDirectory.isError, isTrue);
      expect(errorCode(existingDirectory), 'not_a_file');

      // Escape attempts are rejected lexically before any file access and
      // never return the outside content.
      final escapes = <Object?>[
        '../outside/secret.txt',
        '..\\outside\\secret.txt',
        'C:\\Windows\\win.ini',
        '/etc/passwd',
        'sub/note-01.txt',
        '..',
        '.',
        '',
        'note-01.txt:stream',
        'note-01/../note-01.txt',
        '..%2Foutside%2Fsecret.txt',
        42,
        null,
      ];
      for (final raw in escapes) {
        final result = await read(raw);
        expect(result.isError, isTrue, reason: 'fileId=$raw');
        expect(errorCode(result), 'invalid_file_id', reason: 'fileId=$raw');
        expect(result.content, isNot(contains('outside-secret')));
      }

      // A junction/symlink inside the workspace pointing outside resolves
      // outside the confined root and is rejected.
      if (linkPath.isNotEmpty) {
        final junction = await read('linkdir');
        expect(junction.isError, isTrue);
        expect(errorCode(junction), 'path_escape');
        expect(junction.content, isNot(contains('outside-secret')));
      }
      // A file symlink needs SeCreateSymbolicLinkPrivilege on Windows; when
      // the host permits it, the same containment check rejects it.
      final linkFile = Link(
        '${workspace.path}${Platform.pathSeparator}linkfile.txt',
      );
      try {
        await linkFile.create(outsideSecret.path);
        final symlinked = await read('linkfile.txt');
        expect(symlinked.isError, isTrue);
        expect(errorCode(symlinked), 'path_escape');
        expect(symlinked.content, isNot(contains('outside-secret')));
      } on FileSystemException {
        // Host without symlink privilege: the junction assertion above still
        // exercises the resolved-path containment check.
      }
    });
  });

  group('synthetic document receipts', () {
    test('create returns fixture-doc-01 v1 and modify requires matching artifactId/baseVersion', () async {
      final documents = _SyntheticDocumentStore();
      final paragraphsV1 = <Map<String, Object?>>[
        <String, Object?>{'text': '第一段。', 'style': 'body'},
      ];
      final paragraphsV2 = <Map<String, Object?>>[
        <String, Object?>{'text': '第一段。', 'style': 'body'},
        <String, Object?>{'text': '第二段（已修改）。', 'style': 'heading1'},
      ];
      AgentToolCall call(String id, String name, Map<String, Object?> args) =>
          AgentToolCall(id: id, name: name, argumentsJson: jsonEncode(args));
      final created = await documents.createDocument(
        call('call_create', 'create_document', <String, Object?>{
          'title': 'G3c 周报',
          'paragraphs': paragraphsV1,
        }),
      );
      expect(created.executionKind, AgentToolResult.executionKindSynthetic);
      final receipt1 = jsonDecode(created.content) as Map<String, Object?>;
      expect(receipt1['executionKind'], 'synthetic');
      expect(receipt1['artifactId'], _artifactId);
      expect(receipt1['version'], 1);
      expect(documents.versionOf(_artifactId), 1);

      // Unknown artifact id.
      final unknown = await documents.modifyDocument(
        call('call_unknown', 'modify_document', <String, Object?>{
          'artifactId': 'fixture-doc-99',
          'baseVersion': 1,
          'paragraphs': paragraphsV2,
        }),
      );
      expect(unknown.isError, isTrue);
      expect(unknown.executionKind, AgentToolResult.executionKindSynthetic);
      expect((jsonDecode(unknown.content) as Map)['error'], 'artifact_unknown');
      expect(documents.versionOf(_artifactId), 1);

      // Wrong base version.
      final conflict = await documents.modifyDocument(
        call('call_conflict', 'modify_document', <String, Object?>{
          'artifactId': _artifactId,
          'baseVersion': 7,
          'paragraphs': paragraphsV2,
        }),
      );
      expect(conflict.isError, isTrue);
      expect(
        (jsonDecode(conflict.content) as Map)['error'],
        'version_conflict',
      );
      expect(documents.versionOf(_artifactId), 1);

      // Correct artifactId + baseVersion 1 -> version 2, IR validated.
      final modified = await documents.modifyDocument(
        call('call_modify', 'modify_document', <String, Object?>{
          'artifactId': _artifactId,
          'baseVersion': 1,
          'paragraphs': paragraphsV2,
        }),
      );
      expect(modified.isError, isFalse);
      expect(modified.executionKind, AgentToolResult.executionKindSynthetic);
      final receipt2 = jsonDecode(modified.content) as Map<String, Object?>;
      expect(receipt2['executionKind'], 'synthetic');
      expect(receipt2['artifactId'], _artifactId);
      expect(receipt2['version'], 2);
      expect(receipt2['baseVersion'], 1);
      expect(documents.versionOf(_artifactId), 2);
      final ir = (receipt2['documentIr']! as Map).cast<String, Object?>();
      expect(validateDocumentIr(ir).toJson(), ir);
      expect((ir['paragraphs']! as List).length, 2);
      expect((ir['paragraphs']! as List).last, <String, Object?>{
        'text': '第二段（已修改）。',
        'style': 'heading1',
      });
      // The document IR is stored only in the fixture map.
      expect(documents.irOf(_artifactId), ir);
    });
  });
}
