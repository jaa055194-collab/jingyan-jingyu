// Public constructor parameter names stay public while the backing fields are
// private; each field is captured once at construction.
// ignore_for_file: prefer_initializing_formals

/// R3/G3c on-device llama backend for the official Agent model router.
///
/// [LocalEngineOfficialModelBackend] implements [OfficialLocalModelBackend]
/// for the catalog model `qwen2.5-0.5b-q4km` (Qwen2.5-0.5B-Instruct Q4_K_M,
/// 2048 context, at most 512 output tokens):
///
/// * [isAvailable] checks the injected [LocalOfficialModelRuntime] (the
///   controller/engine seam): route is local, route model is the catalog model
///   the runtime is configured for, runtime supported + installed + selected,
///   and the route declares the `qwen25-hermes` template. It never goes online.
/// * [complete] fits the request into the budget ([OfficialLocalModelBudget]),
///   renders the Qwen2.5 Hermes prompt ([Qwen25HermesTemplate]), streams model
///   chunks from the runtime's `streamChat`, emits safe text deltas outside
///   `<tool_call>` blocks ([Qwen25HermesOutputFilter]) and ends with exactly
///   one terminal event: [AgentModelCompleted] (`stop` / `tool_calls` /
///   `length`), [AgentModelFailed] or [AgentModelCancelled].
/// * Qwen output carries no call IDs; stable IDs come from
///   [OfficialLocalToolCallLedger] keyed by logical `(taskId, turnIndex,
///   callIndex)`.
/// * No retries, no model/provider fallback, no network, no prompt/secret
///   logging. Errors are sanitized categories/short codes only.
///
/// The runtime seam keeps tests on Windows native-free:
/// [AndroidLocalOfficialModelRuntime] adapts the Android controller's public
/// selection state plus a [LocalOfficialChatEngine] (wrapping the app's shared
/// [LlamaLocalModelEngine]); tests inject a fake runtime with scripted chunks.
/// Handing the shared engine to that adapter is part of the G4a/G6 wiring
/// because `AndroidLocalModelController` keeps its engine private — this PR
/// does not modify the controller or engine files.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:jingyu_core/agent_model.dart';

import '../model_center/android_local_model_controller.dart'
    show AndroidLocalModelController, DeviceLocalBackend;
import '../model_center/android_local_model_engine.dart'
    show
        LlamaLocalModelEngine,
        LocalModelEngineException,
        LocalModelEngineFailure,
        LocalModelMessage;
import '../model_center/local_model_catalog.dart'
    show
        LocalModelCatalogException,
        LocalModelSpec,
        localModelCatalog,
        validateLocalModelSpec;
import 'official_local_model_budget.dart';
import 'official_local_model_template.dart';
import 'official_model_ports.dart';

/// Catalog id of the pinned local model.
const String localOfficialModelId = 'qwen2.5-0.5b-q4km';

/// Context window of the pinned catalog model (2048 tokens).
const int localOfficialModelContextTokens = 2048;

/// Maximum output tokens for one local turn (512), also the model's generation
/// cap.
const int localOfficialModelMaxOutputTokens = 512;

/// Capabilities of a local Qwen2.5 Hermes route. Greedy decoding only; the
/// template id is `qwen25-hermes`.
AgentModelCapabilities localOfficialModelCapabilities({
  bool toolCalls = true,
}) => AgentModelCapabilities(
  text: true,
  streaming: true,
  toolCalls: toolCalls,
  contextTokens: localOfficialModelContextTokens,
  maxOutputTokens: localOfficialModelMaxOutputTokens,
  template: AgentModelCapabilities.qwenToolTemplate,
);

/// Builds a local route for the catalog model with matching capabilities.
AgentModelRoute localOfficialModelRoute({
  int modelRevision = 1,
  String modelId = localOfficialModelId,
  bool toolCalls = true,
  bool streaming = true,
}) => AgentModelRoute.local(
  modelId: modelId,
  modelRevision: modelRevision,
  capabilities: AgentModelCapabilities(
    text: true,
    streaming: streaming,
    toolCalls: toolCalls,
    contextTokens: localOfficialModelContextTokens,
    maxOutputTokens: localOfficialModelMaxOutputTokens,
    template: AgentModelCapabilities.qwenToolTemplate,
  ),
);

/// Controller/engine seam consumed by [LocalEngineOfficialModelBackend].
///
/// The production implementation is [AndroidLocalOfficialModelRuntime]; tests
/// provide a fake with scripted `streamChat` chunks so the full template,
/// streaming, budget, call-ID/back-fill and failure logic runs without native
/// code.
abstract interface class LocalOfficialModelRuntime {
  /// Catalog model the runtime is configured for.
  LocalModelSpec get spec;

  /// Whether the platform/runtime is supported (Android ARM64 in production).
  bool get supported;

  /// Whether the catalog weights are installed and verified.
  bool get installed;

  /// Whether local model use is currently selected (not remote/disabled).
  bool get selected;

  /// Initializes/refreshes local selection state (never downloads or loads
  /// weights on its own).
  Future<void> ensureReady();

  /// Streams decoded text chunks from the local engine. Mirrors
  /// `LlamaLocalModelEngine.streamChat`.
  Stream<String> streamChat(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    double temperature,
    Duration timeout,
    int maxReplyBytes,
  });

  /// Cancels the active generation (best effort).
  Future<void> cancel();

  /// Releases runtime claims; does not unload a shared model by itself.
  Future<void> close();
}

/// Engine-level chat seam for the Android runtime adapter. The production
/// implementation wraps the app's shared [LlamaLocalModelEngine]; tests can
/// substitute a fake without touching native code.
abstract interface class LocalOfficialChatEngine {
  Stream<String> streamChat(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    double temperature,
    Duration timeout,
    int maxReplyBytes,
  });

  Future<void> cancel();

  Future<void> close();
}

/// Wraps a [LlamaLocalModelEngine] for [AndroidLocalOfficialModelRuntime].
///
/// [close] cancels any active generation but does not unload/dispose the
/// shared engine; model loading and weight lifecycle stay with the app's
/// controller.
final class LlamaOfficialChatEngine implements LocalOfficialChatEngine {
  LlamaOfficialChatEngine(this.engine);

  final LlamaLocalModelEngine engine;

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
  Future<void> cancel() => engine.cancel();

  @override
  Future<void> close() async {
    try {
      await engine.cancel();
    } on Object {
      // Best effort; the controller owns the shared engine.
    }
  }
}

/// Production runtime adapter over the Android controller's public selection
/// state and an engine chat seam.
///
/// Wiring note (G4a/G6 integration): `AndroidLocalModelController` owns its
/// `LlamaLocalModelEngine` privately, so the app must hand that same shared
/// engine (or an equivalent [LocalOfficialChatEngine]) to this adapter when it
/// wires the official runtime. No model is downloaded, loaded or unloaded
/// here; [ensureReady] only refreshes the controller's selection state and the
/// engine's own lazy load happens on first `streamChat` when the app supports
/// it.
final class AndroidLocalOfficialModelRuntime
    implements LocalOfficialModelRuntime {
  AndroidLocalOfficialModelRuntime({
    required AndroidLocalModelController controller,
    required LocalOfficialChatEngine engine,
  }) : _controller = controller,
       _engine = engine;

  final AndroidLocalModelController _controller;
  final LocalOfficialChatEngine _engine;

  @override
  LocalModelSpec get spec => _controller.spec;

  @override
  bool get supported => _controller.supported;

  @override
  bool get installed => _controller.installed;

  @override
  bool get selected => _controller.backend == DeviceLocalBackend.local;

  @override
  Future<void> ensureReady() => _controller.ensureReady();

  @override
  Stream<String> streamChat(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    double temperature = 0,
    Duration timeout = const Duration(seconds: 60),
    int maxReplyBytes = 64 * 1024,
  }) => _engine.streamChat(
    messages,
    maxTokens: maxTokens,
    temperature: temperature,
    timeout: timeout,
    maxReplyBytes: maxReplyBytes,
  );

  @override
  Future<void> cancel() => _engine.cancel();

  @override
  Future<void> close() => _engine.close();
}

/// Local llama backend for the official Agent router (PR2).
///
/// Emits text deltas for safe visible text outside tool-call blocks, then one
/// terminal event. A single active turn at a time (the local engine has one
/// generation); a concurrent turn fails explicitly with
/// `unavailable/local_model_busy`. Failures never fall back to an online model.
final class LocalEngineOfficialModelBackend
    implements OfficialLocalModelBackend {
  LocalEngineOfficialModelBackend({
    required LocalOfficialModelRuntime runtime,
    OfficialLocalToolCallLedger? ledger,
    OfficialLocalModelBudget budget = const OfficialLocalModelBudget(),
    LocalTokenCounter tokenCounter = const ApproximateLocalTokenCounter(),
    Qwen25HermesTemplate template = const Qwen25HermesTemplate(),
    String? taskId,
    Duration generationTimeout = const Duration(seconds: 60),
    int maxReplyBytes = 64 * 1024,
  }) : _runtime = runtime,
       _ledger = ledger ?? OfficialLocalToolCallLedger.inMemory(),
       _budget = budget,
       _tokenCounter = tokenCounter,
       _template = template,
       _taskId = taskId,
       _generationTimeout = generationTimeout,
       _maxReplyBytes = maxReplyBytes {
    if (generationTimeout <= Duration.zero ||
        generationTimeout > const Duration(minutes: 5)) {
      throw ArgumentError.value(generationTimeout, 'generationTimeout');
    }
    if (maxReplyBytes < 1 || maxReplyBytes > 64 * 1024) {
      throw ArgumentError.value(maxReplyBytes, 'maxReplyBytes');
    }
    if (taskId != null) _validateTaskId(taskId);
  }

  final LocalOfficialModelRuntime _runtime;
  final OfficialLocalToolCallLedger _ledger;
  final OfficialLocalModelBudget _budget;
  final LocalTokenCounter _tokenCounter;
  final Qwen25HermesTemplate _template;
  final Duration _generationTimeout;
  final int _maxReplyBytes;

  String? _taskId;
  bool _closed = false;
  _LocalTurn? _activeTurn;

  /// Ledger used for stable call IDs (exposed for evidence/tests).
  OfficialLocalToolCallLedger get ledger => _ledger;

  /// Currently bound logical task/session id, if any.
  String? get taskId => _taskId;

  /// Binds the logical task/session id used to derive call IDs. The app
  /// runtime should call this when a task/session starts (or pass `taskId` to
  /// [completeForTask]); the fallback derived from the first message is only
  /// for convenience and can collide across sessions.
  void bindTask(String? taskId) {
    if (taskId != null) _validateTaskId(taskId);
    _taskId = taskId;
  }

  static void _validateTaskId(String taskId) {
    if (taskId.isEmpty ||
        taskId.length > 256 ||
        taskId.contains('\u0000') ||
        taskId.contains('\n')) {
      throw ArgumentError.value(taskId, 'taskId');
    }
  }

  @override
  Future<bool> isAvailable(AgentModelRoute route) async {
    if (_closed) return false;
    if (route.backend != AgentModelBackend.local) return false;
    if (route.capabilities.template != qwen25HermesTemplateId) return false;
    try {
      await _runtime.ensureReady();
    } on Object {
      return false;
    }
    if (_closed) return false;
    if (!_runtime.supported || !_runtime.installed || !_runtime.selected) {
      return false;
    }
    final spec = _runtime.spec;
    try {
      validateLocalModelSpec(spec);
    } on LocalModelCatalogException {
      return false;
    }
    return route.modelId == spec.id;
  }

  @override
  Stream<AgentModelEvent> complete(
    AgentModelRequest request, {
    required AgentModelRoute route,
  }) => completeForTask(request, route: route);

  /// Runs one local turn with an explicit logical task id / turn index.
  ///
  /// The router path uses [complete] and the bound [taskId]; direct callers
  /// and tests may pass them per turn. The returned stream is single
  /// subscription and ends in exactly one terminal event.
  Stream<AgentModelEvent> completeForTask(
    AgentModelRequest request, {
    required AgentModelRoute route,
    String? taskId,
    int? turnIndex,
  }) {
    late final StreamController<AgentModelEvent> controller;
    _LocalTurn? turn;
    controller = StreamController<AgentModelEvent>(
      onListen: () {
        if (_closed) {
          controller.add(
            const AgentModelFailed(
              AgentModelFailure.unavailable,
              code: 'backend_closed',
            ),
          );
          unawaited(controller.close());
          return;
        }
        if (_activeTurn != null) {
          controller.add(
            const AgentModelFailed(
              AgentModelFailure.unavailable,
              code: 'local_model_busy',
            ),
          );
          unawaited(controller.close());
          return;
        }
        final active = _LocalTurn._(
          backend: this,
          request: request,
          route: route,
          taskId: taskId,
          turnIndex: turnIndex,
          controller: controller,
        );
        turn = active;
        _activeTurn = active;
        unawaited(active.start());
      },
      onCancel: () {
        final active = turn;
        if (active != null) unawaited(active.consumerCancelled());
      },
    );
    return controller.stream;
  }

  @override
  Future<void> cancel() async {
    final turn = _activeTurn;
    if (turn == null) {
      try {
        await _runtime.cancel();
      } on Object {
        // Cancellation is best effort when no turn is active.
      }
      return;
    }
    turn._cancelRequested = true;
    try {
      await _runtime.cancel();
    } on Object {
      // The turn still terminates explicitly as cancelled below.
    }
    if (turn._consumerGone) {
      turn._clearActive();
      return;
    }
    await turn._abortEngine();
    turn._terminateCancelled();
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_shutdown());
  }

  Future<void> _shutdown() async {
    final turn = _activeTurn;
    if (turn != null) {
      turn._cancelRequested = true;
      await turn._abortEngine();
      turn._terminateCancelled();
    }
    try {
      await _runtime.cancel();
    } on Object {
      // Best effort during close.
    }
    try {
      await _runtime.close();
    } on Object {
      // Best effort during close.
    }
  }

  /// Resolves and validates everything needed before opening a generation.
  Future<({OfficialLocalModelBudgetPlan plan, String taskId, int turnIndex})>
  _prepare(
    AgentModelRequest request,
    AgentModelRoute route,
    String? taskId,
    int? turnIndex,
  ) async {
    if (_closed) {
      throw const AgentModelException(
        AgentModelFailure.unavailable,
        code: 'backend_closed',
      );
    }
    if (route.backend != AgentModelBackend.local) {
      throw const AgentModelException(
        AgentModelFailure.unsupported,
        code: 'local_route_required',
      );
    }
    if (route.capabilities.template != qwen25HermesTemplateId) {
      throw const AgentModelException(
        AgentModelFailure.unsupported,
        code: 'local_template_unsupported',
      );
    }
    if (request.model != route.modelId) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'model_mismatch',
      );
    }
    if (request.tools.isNotEmpty && !route.capabilities.toolCalls) {
      throw const AgentModelException(
        AgentModelFailure.unsupported,
        code: 'tool_calls_unsupported',
      );
    }
    if (request.temperature != 0) {
      // The 0.5B local runtime is greedy-only (PluginLlamaAdapter rejects
      // non-zero temperature); fail explicitly instead of falling back.
      throw const AgentModelException(
        AgentModelFailure.unsupported,
        code: 'temperature_unsupported',
      );
    }
    final available = await isAvailable(route);
    if (_closed) {
      throw const AgentModelException(
        AgentModelFailure.unavailable,
        code: 'backend_closed',
      );
    }
    if (!available) {
      throw const AgentModelException(
        AgentModelFailure.unsupported,
        code: 'local_model_unavailable',
      );
    }
    final spec = _runtime.spec;
    final effectiveContext = math.min(
      route.capabilities.contextTokens,
      math.min(spec.contextSize, localOfficialModelContextTokens),
    );
    final effectiveMaxOutput = math.min(
      route.capabilities.maxOutputTokens,
      localOfficialModelMaxOutputTokens,
    );
    if (effectiveContext < 256 || effectiveMaxOutput < 1) {
      throw const AgentModelException(
        AgentModelFailure.unsupported,
        code: 'local_model_unsupported',
      );
    }
    final effectiveRoute = route.copyWith(
      capabilities: route.capabilities.copyWith(
        contextTokens: effectiveContext,
        maxOutputTokens: effectiveMaxOutput,
      ),
    );
    final plan = _budget.plan(
      request: request,
      route: effectiveRoute,
      tokenCounter: _tokenCounter,
    );
    final resolvedTaskId = taskId ?? _taskId ?? qwen25FallbackTaskId(request);
    if (resolvedTaskId.isEmpty ||
        resolvedTaskId.length > 256 ||
        resolvedTaskId.contains('\u0000') ||
        resolvedTaskId.contains('\n')) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'task_id_invalid',
      );
    }
    final resolvedTurnIndex = turnIndex ?? qwen25TurnIndexFor(request);
    if (resolvedTurnIndex < 0 || resolvedTurnIndex > 100000) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'turn_index_invalid',
      );
    }
    // Render once more to surface renderer input errors before opening the
    // engine (the budget plan already rendered successfully).
    _template.renderPrompt(plan.request);
    return (plan: plan, taskId: resolvedTaskId, turnIndex: resolvedTurnIndex);
  }
}

final class _LocalTurn {
  _LocalTurn._({
    required LocalEngineOfficialModelBackend backend,
    required this.request,
    required this.route,
    required this.taskId,
    required this.turnIndex,
    required StreamController<AgentModelEvent> controller,
  }) : _backend = backend,
       _controller = controller;

  final LocalEngineOfficialModelBackend _backend;
  final AgentModelRequest request;
  final AgentModelRoute route;
  final String? taskId;
  final int? turnIndex;
  final StreamController<AgentModelEvent> _controller;
  final Qwen25HermesOutputFilter _filter = Qwen25HermesOutputFilter();

  StreamSubscription<String>? _engineSub;
  OfficialLocalModelBudgetPlan? _plan;
  String _resolvedTaskId = '';
  int _resolvedTurnIndex = 0;
  bool _started = false;
  bool _terminal = false;
  bool _consumerGone = false;
  bool _cancelRequested = false;
  bool _finalizing = false;

  Future<void> start() async {
    if (_started) return;
    _started = true;
    try {
      final prepared = await _backend._prepare(
        request,
        route,
        taskId,
        turnIndex,
      );
      _plan = prepared.plan;
      _resolvedTaskId = prepared.taskId;
      _resolvedTurnIndex = prepared.turnIndex;
      if (_terminal || _consumerGone) {
        _clearActive();
        return;
      }
      if (_cancelRequested) {
        _terminateCancelled();
        return;
      }
      final Stream<String> stream;
      try {
        stream = _backend._runtime.streamChat(
          prepared.plan.engineMessages,
          maxTokens: prepared.plan.request.maxOutputTokens,
          temperature: 0,
          timeout: _backend._generationTimeout,
          maxReplyBytes: _backend._maxReplyBytes,
        );
      } on Object catch (error) {
        _onEngineError(error, StackTrace.current);
        return;
      }
      _engineSub = stream.listen(
        _onChunk,
        onError: _onEngineError,
        onDone: _onEngineDone,
        cancelOnError: false,
      );
      if (_cancelRequested || _consumerGone) {
        unawaited(_abortEngine());
        if (_consumerGone) {
          _clearActive();
        } else {
          _terminateCancelled();
        }
      }
    } on AgentModelException catch (error) {
      _terminateFailed(
        AgentModelFailed(
          error.kind,
          finishReason: error.kind == AgentModelFailure.truncated
              ? AgentModelFinishReason.length
              : null,
          code: error.code,
        ),
      );
    } on Object {
      _terminateFailed(
        const AgentModelFailed(
          AgentModelFailure.unavailable,
          code: 'local_backend_error',
        ),
      );
    }
  }

  void _onChunk(String chunk) {
    if (_terminal || _consumerGone || _finalizing) return;
    final deltas = _filter.add(chunk);
    for (final delta in deltas) {
      if (!_controller.isClosed) _controller.add(AgentModelTextDelta(delta));
    }
    if (_filter.stopped) {
      unawaited(_abortEngine());
      unawaited(_finalize());
    }
  }

  void _onEngineDone() {
    if (_terminal || _consumerGone) return;
    unawaited(_finalize());
  }

  void _onEngineError(Object error, StackTrace stackTrace) {
    if (_terminal || _consumerGone) return;
    if (_cancelRequested ||
        (error is LocalModelEngineException &&
            error.kind == LocalModelEngineFailure.cancelled)) {
      _terminateCancelled();
      return;
    }
    _terminateFailed(_mapEngineError(error));
  }

  Future<void> _finalize() async {
    if (_terminal || _consumerGone || _finalizing) return;
    _finalizing = true;
    final Qwen25HermesFilterResult result;
    try {
      result = _filter.finish();
    } on Object {
      _terminateFailed(
        const AgentModelFailed(
          AgentModelFailure.invalidResponse,
          code: 'local_filter_failed',
        ),
      );
      return;
    }
    // A trailing marker prefix (for example a final '<') is flushed as literal
    // text at end of stream; deliver it before the terminal event so the
    // concatenated deltas always equal the final text.
    for (final delta in result.finalDeltas) {
      if (!_controller.isClosed) _controller.add(AgentModelTextDelta(delta));
    }
    final plan = _plan;
    if (plan == null) {
      _terminateFailed(
        const AgentModelFailed(
          AgentModelFailure.unavailable,
          code: 'local_backend_error',
        ),
      );
      return;
    }
    try {
      final outputTokens = _backend._tokenCounter.count(result.rawOutput);
      final outcome = await finalizeQwen25HermesTurn(
        filter: result,
        request: plan.request,
        taskId: _resolvedTaskId,
        turnIndex: _resolvedTurnIndex,
        outputTokens: outputTokens,
        maxOutputTokens: plan.request.maxOutputTokens,
        ledger: _backend._ledger,
      );
      if (_terminal || _consumerGone) return;
      if (_cancelRequested) {
        _terminateCancelled();
        return;
      }
      final completionTokens = result.rawOutput.isEmpty ? 0 : outputTokens;
      final usage = AgentModelUsage(
        promptTokens: plan.promptTokens,
        completionTokens: completionTokens,
        totalTokens: plan.promptTokens + completionTokens,
      );
      _terminate(
        AgentModelCompleted(
          AgentModelTurnResult(
            text: outcome.text,
            toolCalls: outcome.toolCalls,
            finishReason: outcome.finishReason,
            usage: usage,
          ),
        ),
      );
    } on AgentModelException catch (error) {
      if (_terminal || _consumerGone) return;
      if (_cancelRequested) {
        _terminateCancelled();
        return;
      }
      _terminateFailed(
        AgentModelFailed(
          error.kind,
          finishReason: error.kind == AgentModelFailure.truncated
              ? AgentModelFinishReason.length
              : null,
          code: error.code,
        ),
      );
    } on Object {
      if (_terminal || _consumerGone) return;
      _terminateFailed(
        const AgentModelFailed(
          AgentModelFailure.unavailable,
          code: 'local_ledger_failed',
        ),
      );
    }
  }

  AgentModelFailed _mapEngineError(Object error) {
    if (error is AgentModelException) {
      return AgentModelFailed(error.kind, code: error.code);
    }
    if (error is LocalModelEngineException) {
      switch (error.kind) {
        case LocalModelEngineFailure.notLoaded:
        case LocalModelEngineFailure.unavailable:
          return const AgentModelFailed(
            AgentModelFailure.unsupported,
            code: 'local_model_unavailable',
          );
        case LocalModelEngineFailure.disposed:
          return const AgentModelFailed(
            AgentModelFailure.unavailable,
            code: 'local_model_disposed',
          );
        case LocalModelEngineFailure.busy:
          return const AgentModelFailed(
            AgentModelFailure.unavailable,
            code: 'local_model_busy',
          );
        case LocalModelEngineFailure.invalidModel:
          return const AgentModelFailed(
            AgentModelFailure.unsupported,
            code: 'local_model_invalid',
          );
        case LocalModelEngineFailure.invalidInput:
          return const AgentModelFailed(
            AgentModelFailure.invalidInput,
            code: 'local_invalid_input',
          );
        case LocalModelEngineFailure.timeout:
          return const AgentModelFailed(
            AgentModelFailure.timeout,
            code: 'local_timeout',
          );
        case LocalModelEngineFailure.invalidResponse:
          return const AgentModelFailed(
            AgentModelFailure.invalidResponse,
            code: 'local_invalid_response',
          );
        case LocalModelEngineFailure.cancelled:
          return const AgentModelFailed(
            AgentModelFailure.cancelled,
            code: 'local_cancelled',
          );
      }
    }
    return const AgentModelFailed(
      AgentModelFailure.unavailable,
      code: 'local_engine_unavailable',
    );
  }

  Future<void> consumerCancelled() async {
    if (_consumerGone) return;
    _consumerGone = true;
    _cancelRequested = true;
    await _abortEngine();
    try {
      await _backend._runtime.cancel();
    } on Object {
      // The consumer is gone; cancellation remains best effort.
    }
    _clearActive();
    if (!_controller.isClosed) unawaited(_controller.close());
  }

  Future<void> _abortEngine() async {
    final subscription = _engineSub;
    _engineSub = null;
    if (subscription == null) return;
    try {
      await subscription.cancel();
    } on Object {
      // Aborting is best effort; the turn terminates explicitly.
    }
  }

  void _terminate(AgentModelEvent terminal) {
    if (_terminal) return;
    _terminal = true;
    _clearActive();
    final subscription = _engineSub;
    _engineSub = null;
    if (subscription != null) unawaited(subscription.cancel());
    if (!_consumerGone && !_controller.isClosed) {
      _controller.add(terminal);
      unawaited(_controller.close());
    }
  }

  void _terminateFailed(AgentModelFailed failed) {
    if (_terminal) return;
    if (_cancelRequested) {
      _terminateCancelled();
      return;
    }
    _terminate(failed);
  }

  void _terminateCancelled() {
    _cancelRequested = true;
    _terminate(const AgentModelCancelled());
  }

  void _clearActive() {
    if (identical(_backend._activeTurn, this)) _backend._activeTurn = null;
  }
}

/// Exposes the catalog's pinned model spec (used by evidence/tests).
LocalModelSpec get localOfficialModelSpec => localModelCatalog.single;
