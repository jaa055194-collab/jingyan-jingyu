import 'package:jingyu_core/jingyu_core.dart';

import '../security/guarded_http.dart';
import '../security/process_http.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'budget_configuration.dart';
import 'model_gateway.dart';
import 'openai_chat_adapter.dart';
import 'usage_meter.dart';

/// Host service for chat calls using owner-persisted budget configuration.
///
/// The host resolves [TrustedChatContext] from authenticated conversation state.
/// This service has no HTTP entry point and accepts no caller-selected budget
/// day or timezone. The injected adapter is a trusted transport boundary.
final class ModelRuntime {
  ModelRuntime({
    required Database db,
    required ColumnCipher cipher,
    required UrlGuard urlGuard,
    required Clock clock,
    required OpenAiCompatibleChatAdapter adapter,
    OpenAiCompatibleChatAdapter? localAdapter,
    bool allowLocalEndpoints = false,
    Duration localTransportTimeout = const Duration(seconds: 15),
    int localTransportMaxResponseBytes = 4 * 1024 * 1024,
  }) : _db = db,
       _cipher = cipher,
       _guard = urlGuard,
       _clock = clock,
       _adapter = adapter,
       _localAdapter = localAdapter,
       _allowLocalEndpoints = allowLocalEndpoints,
       _localTransportTimeout = localTransportTimeout,
       _localTransportMaxResponseBytes = localTransportMaxResponseBytes;

  /// Production composition: deployer supplies both trusted absolute paths.
  /// Each outbound cloud request runs through the bounded guarded worker process.
  /// Local-model requests use a separate in-process guarded transport restricted
  /// to the current owner's registered loopback ports (the worker rejects all
  /// loopback addresses by design; see NFR-05 exception list).
  factory ModelRuntime.withProcess({
    required Database db,
    required ColumnCipher cipher,
    required UrlGuard urlGuard,
    required Clock clock,
    required String executable,
    required String workerPath,
    Duration timeout = const Duration(seconds: 15),
    int maxResponseBytes = 4 * 1024 * 1024,
  }) {
    final transport = ProcessHttpTransport(
      executable: executable,
      workerPath: workerPath,
      timeout: timeout,
      maxResponseBytes: maxResponseBytes,
      autoUncompress: true,
    );
    return ModelRuntime(
      db: db,
      cipher: cipher,
      urlGuard: urlGuard,
      clock: clock,
      adapter: OpenAiCompatibleChatAdapter.withRequests(
        request: transport.request,
        streamRequest: transport.streamRequest,
      ),
      allowLocalEndpoints: true,
      localTransportTimeout: timeout,
      localTransportMaxResponseBytes: maxResponseBytes,
    );
  }

  final Database _db;
  final ColumnCipher _cipher;
  final UrlGuard _guard;
  final Clock _clock;
  final OpenAiCompatibleChatAdapter _adapter;
  final OpenAiCompatibleChatAdapter? _localAdapter;
  final bool _allowLocalEndpoints;
  final Duration _localTransportTimeout;
  final int _localTransportMaxResponseBytes;

  /// Builds a per-call local adapter whose loopback allow-list is exactly the
  /// current owner's enabled `local_model_configs` ports. Default is empty, so
  /// an unregistered owner gets no local exception at all.
  Future<OpenAiCompatibleChatAdapter?> _localAdapterFor(String ownerId) async {
    if (_localAdapter != null) return _localAdapter;
    if (!_allowLocalEndpoints) return null;
    final table = await _db.query(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'local_model_configs'",
    );
    if (table.isEmpty) return null;
    final rows = await _db.query(
      'SELECT DISTINCT endpoint_port FROM local_model_configs WHERE owner_id = ? AND enabled = 1',
      [ownerId],
    );
    final ports = {for (final row in rows) row['endpoint_port'] as int};
    if (ports.isEmpty) return null;
    return OpenAiCompatibleChatAdapter(
      GuardedHttpTransport(
        timeout: _localTransportTimeout,
        maxResponseBytes: _localTransportMaxResponseBytes,
        autoUncompress: true,
        allowedLocalPorts: ports,
      ),
    );
  }

  Future<Result<ChatCompletion>> chat({
    required String ownerId,
    required AiId ai,
    required List<ChatTurn> turns,
    required String requestId,
    required BudgetLayer layer,
    required TrustedChatContext context,
    int? maxTokens,
    String? expectedProviderId,
    String? expectedModel,
  }) => _dispatch(
    ownerId: ownerId,
    ai: ai,
    turns: turns,
    requestId: requestId,
    layer: layer,
    context: context,
    maxTokens: maxTokens,
    expectedProviderId: expectedProviderId,
    expectedModel: expectedModel,
    onDelta: null,
  );

  /// Streaming sibling of [chat]. The same owner budget configuration, local
  /// adapter resolution and gateway pipeline apply; [onDelta] receives
  /// incremental assistant text and settlement is unchanged at the end.
  ///
  /// A local (loopback) binding has no streaming transport in this slice: its
  /// guarded in-process transport buffers, so the whole reply arrives as one
  /// final delta.
  Future<Result<ChatCompletion>> streamChat({
    required String ownerId,
    required AiId ai,
    required List<ChatTurn> turns,
    required String requestId,
    required BudgetLayer layer,
    required TrustedChatContext context,
    int? maxTokens,
    String? expectedProviderId,
    String? expectedModel,
    required void Function(String delta) onDelta,
  }) => _dispatch(
    ownerId: ownerId,
    ai: ai,
    turns: turns,
    requestId: requestId,
    layer: layer,
    context: context,
    maxTokens: maxTokens,
    expectedProviderId: expectedProviderId,
    expectedModel: expectedModel,
    onDelta: onDelta,
  );

  Future<Result<ChatCompletion>> _dispatch({
    required String ownerId,
    required AiId ai,
    required List<ChatTurn> turns,
    required String requestId,
    required BudgetLayer layer,
    required TrustedChatContext context,
    required int? maxTokens,
    required String? expectedProviderId,
    required String? expectedModel,
    required void Function(String delta)? onDelta,
  }) async {
    final config = await BudgetConfiguration.forOwner(
      ownerId: ownerId,
      db: _db,
      clock: _clock,
    ).get(ai);
    if (config case Err<BudgetConfigurationView>(:final failure)) {
      return Err(failure);
    }
    final localAdapter = await _localAdapterFor(ownerId);
    final gateway = ModelGateway.forOwner(
      ownerId: ownerId,
      db: _db,
      cipher: _cipher,
      urlGuard: _guard,
      clock: _clock,
      dayForClock: (clock) =>
          BudgetDay.fromClock(clock, offsetMinutes: config.value.offsetMinutes),
      adapter: _adapter,
      localAdapter: localAdapter,
    );
    if (onDelta == null) {
      return gateway.chat(
        ai,
        turns,
        requestId: requestId,
        layer: layer,
        context: context,
        maxTokens: maxTokens,
        expectedProviderId: expectedProviderId,
        expectedModel: expectedModel,
      );
    }
    return gateway.streamChat(
      ai,
      turns,
      requestId: requestId,
      layer: layer,
      context: context,
      maxTokens: maxTokens,
      expectedProviderId: expectedProviderId,
      expectedModel: expectedModel,
      onDelta: onDelta,
    );
  }
}
