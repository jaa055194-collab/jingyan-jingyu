import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'semantic_memory.dart';

/// Owner-only CAS settings for bundled semantic retrieval. No memory text or
/// model output is accepted by this route.
final class OwnerSemanticMemoryModule extends HostModule {
  OwnerSemanticMemoryModule(this.semanticMemory, this.authenticate);
  final OwnerSemanticMemory semanticMemory;
  final Authenticator authenticate;

  @override
  String get name => 'owner_semantic_memory';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid semantic memory input'),
  );

  Future<HostResponse> _handle(
    HostRequest request, {
    required bool write,
  }) async {
    final current = await authenticate(request);
    final header = request.headers['authorization'];
    final bearer = header != null && header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    if (current == null ||
        bearer.isEmpty ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    final AiId ai;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return _invalid();
    }
    final owner = current.accountId;
    if (!write) {
      final length = request.headers['content-length'];
      if (request.body != null ||
          (length != null && int.tryParse(length) != 0) ||
          request.headers.containsKey('transfer-encoding')) {
        return _invalid();
      }
      return _response(
        await semanticMemory.read(
          owner: owner,
          device: current.deviceId,
          bearer: bearer,
          ai: ai,
        ),
      );
    }
    final body = request.jsonObject().valueOrNull;
    if (body == null ||
        body.length != 2 ||
        body['expectedRevision'] is! int ||
        (body['expectedRevision'] as int) < 0 ||
        body['semanticEnabled'] is! bool) {
      return _invalid();
    }
    return _response(
      await semanticMemory.setEnabled(
        owner: owner,
        device: current.deviceId,
        bearer: bearer,
        ai: ai,
        expectedRevision: body['expectedRevision'] as int,
        semanticEnabled: body['semanticEnabled'] as bool,
      ),
    );
  }

  HostResponse _response(Result<Map<String, Object?>> result) => result.isOk
      ? HostResponse(
          200,
          json: result.value,
          headers: const {'Cache-Control': 'no-store'},
        )
      : HostResponse.failure(result.failureOrNull!);

  @override
  void mount(Router router) {
    router.get(
      Routes.aiOwnerAutoMemorySemantic,
      (r) => _handle(r, write: false),
    );
    router.put(
      Routes.aiOwnerAutoMemorySemantic,
      (r) => _handle(r, write: true),
    );
  }
}
