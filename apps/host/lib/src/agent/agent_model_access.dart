import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide Err, Ok, Result, SqliteDatabase;
import 'package:http/http.dart' as http;
import 'package:jingyu_core/jingyu_core.dart';

import '../models/binding_matrix.dart';
import '../models/binding_params.dart';
import '../models/openai_chat_adapter.dart';
import '../models/provider_registry.dart';
import '../security/process_http.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'agent_broker.dart';
import 'agent_core_supervisor.dart';

/// Adapts the host's existing guarded streaming worker transport to the
/// harness `http.Client` seam. No redirect, no proxy and no unguarded socket.
final class AgentGuardedStreamClient extends http.BaseClient {
  AgentGuardedStreamClient(this._request);

  final GuardedChatStreamRequest _request;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = await request.finalize().toBytes();
    final result = await _request(
      request.method,
      request.url,
      headers: request.headers,
      body: body,
    );
    if (result case Err<GuardedStreamResponse>()) {
      throw http.ClientException('Provider request blocked', request.url);
    }
    final response = result.value;
    final length = int.tryParse(
      response.headers['content-length']?.first ?? '',
    );
    return http.StreamedResponse(
      response.body,
      response.statusCode,
      contentLength: length,
      request: request,
      headers: {
        for (final entry in response.headers.entries)
          if (entry.value.isNotEmpty) entry.key: entry.value.join(', '),
      },
      isRedirect: false,
    );
  }
}

/// Resolves the caller's own chat binding and provider credential per run.
/// No agent-specific model binding exists.
final class AgentModelAccess {
  AgentModelAccess({
    required Database database,
    required ColumnCipher cipher,
    required UrlGuard urlGuard,
    required Clock clock,
    required String workerExecutable,
    required String workerPath,
  }) : _database = database,
       _cipher = cipher,
       _urlGuard = urlGuard,
       _clock = clock,
       _transport = ProcessHttpTransport(
         executable: workerExecutable,
         workerPath: workerPath,
         timeout: const Duration(seconds: 180),
         maxResponseBytes: 8 * 1024 * 1024,
         autoUncompress: true,
       );

  final Database _database;
  final ColumnCipher _cipher;
  final UrlGuard _urlGuard;
  final Clock _clock;
  final ProcessHttpTransport _transport;

  Future<AgentModelConnection> resolve(AgentRunLaunch launch) async {
    final binding = await BindingMatrix.forOwner(
      launch.ownerId,
      _database,
    ).resolve(launch.ai, ProviderCapability.chat);
    if (binding case Err<ResolvedBinding>()) {
      throw StateError('Agent model binding unavailable');
    }
    final resolved = binding.value;
    final credential = await ProviderRegistry.forOwner(
      ownerId: launch.ownerId,
      db: _database,
      cipher: _cipher,
      urlGuard: _urlGuard,
      clock: _clock,
    ).credentialForGateway(resolved.providerId);
    if (credential case Err<ProviderGatewayConfig>()) {
      throw StateError('Agent provider unavailable');
    }
    final provider = credential.value;
    final Uri endpoint;
    if (provider.kind == ProviderKind.local) {
      final port = provider.localPort;
      if (port == null) {
        throw StateError('Agent local provider unavailable');
      }
      await _urlGuard.checkLocalEndpoint(provider.baseUrl, port: port);
      // The guarded worker intentionally refuses loopback targets. Local model
      // runs fail closed in this slice instead of using an unguarded socket.
      throw StateError('Agent local model streaming is unavailable');
    } else {
      final checked = await _urlGuard.check(provider.baseUrl);
      if (checked case Err<Uri>()) {
        throw StateError('Agent provider endpoint unavailable');
      }
      endpoint = checked.value;
    }
    final slot = CustomProviderRegistry.keyNameFor(endpoint.toString());
    final stream = providerStreamFunction(
      'openai-completions',
      provider.apiKey,
      httpClient: AgentGuardedStreamClient(_transport.streamRequest),
      sessionId: () => launch.id,
      cacheRetention: 'short',
    );
    final keyResolver = HostKeyResolver(
      envRead: (_) => null,
      storeRead: (name) => name == slot ? provider.apiKey : null,
      knownSlotNames: [slot],
    );
    final params = resolved.params;
    return AgentModelConnection(
      model: Model(
        id: resolved.model,
        api: 'openai-completions',
        provider: 'jingyu-owner',
        baseUrl: endpoint.toString(),
        contextWindow: 32768,
        maxTokens:
            params.maxTokens ??
            BindingParams.defaultsFor(ProviderCapability.chat).maxTokens ??
            1024,
      ),
      stream: stream,
      keyResolver: keyResolver,
    );
  }
}
