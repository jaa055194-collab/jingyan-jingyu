import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'owner_memory_library.dart';

/// Owner-only, **read-only** projection of one AI's memory library.
///
/// Only GET routes are mounted: this module never registers a write method and
/// never mutates state. A missing or revoked memory grant is 403 and the
/// response carries no entry, count or cursor.
final class OwnerMemoryLibraryModule extends HostModule {
  OwnerMemoryLibraryModule(this.library, this.authenticate);
  final OwnerMemoryLibrary library;
  final Authenticator authenticate;

  @override
  String get name => 'owner_memory_library';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid memory library input'),
  );

  Future<HostResponse> _handle(
    HostRequest request, {
    required bool paged,
    String? itemId,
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
    final length = request.headers['content-length'];
    if (request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding')) {
      return _invalid();
    }
    final String aiId;
    try {
      aiId = validateId(request.pathParams['aiId'] ?? '', kind: 'ai');
    } on FormatException {
      return _invalid();
    }
    final owner = current.accountId;

    String? after;
    int? limit;
    if (paged) {
      final allowed = itemId == null
          ? const {'after', 'limit'}
          : const <String>{};
      if (request.query.keys.any((key) => !allowed.contains(key))) {
        return _invalid();
      }
      final rawAfter = request.query['after'];
      if (rawAfter != null) {
        if (rawAfter.length > 200) return _invalid();
        after = rawAfter;
      }
      final rawLimit = request.query['limit'];
      if (rawLimit != null) {
        final parsed = int.tryParse(rawLimit);
        if (parsed == null || parsed < 1 || parsed > OwnerMemoryLibrary.maxLimit) {
          return _invalid();
        }
        limit = parsed;
      }
    } else if (request.query.isNotEmpty) {
      return _invalid();
    }

    final Result<Map<String, Object?>> result;
    if (itemId != null) {
      final id = request.pathParams[itemId] ?? '';
      if (id.isEmpty || id.length > 64) return _invalid();
      result = itemId == 'memoryId'
          ? await library.memory(owner: owner, aiId: aiId, id: id)
          : await library.summary(owner: owner, aiId: aiId, id: id);
    } else if (paged) {
      result = request.path.endsWith('/memories')
          ? await library.memories(
              owner: owner,
              aiId: aiId,
              after: after,
              limit: limit,
            )
          : await library.summaries(
              owner: owner,
              aiId: aiId,
              after: after,
              limit: limit,
            );
    } else {
      result = request.path.endsWith('/context')
          ? await library.context(owner: owner, aiId: aiId)
          : await library.health(owner: owner, aiId: aiId);
    }
    return result.isOk
        ? HostResponse(
            200,
            json: result.value,
            headers: const {'Cache-Control': 'no-store'},
          )
        : HostResponse.failure(result.failureOrNull!);
  }

  @override
  void mount(Router router) {
    router.get(
      Routes.aiMemoryLibraryContext,
      (request) => _handle(request, paged: false),
    );
    router.get(
      Routes.aiMemoryLibraryHealth,
      (request) => _handle(request, paged: false),
    );
    router.get(
      Routes.aiMemoryLibraryMemories,
      (request) => _handle(request, paged: true),
    );
    router.get(
      Routes.aiMemoryLibraryMemoryItem,
      (request) => _handle(request, paged: true, itemId: 'memoryId'),
    );
    router.get(
      Routes.aiMemoryLibrarySummaries,
      (request) => _handle(request, paged: true),
    );
    router.get(
      Routes.aiMemoryLibrarySummaryItem,
      (request) => _handle(request, paged: true, itemId: 'summaryId'),
    );
  }
}
