import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_owner_files.dart';

const ownerFilesRoute = '/api/v1/owner-files';
const ownerFileRoute = '/api/v1/owner-files/{attachmentId}';
const ownerFileContentRoute = '/api/v1/owner-files/{attachmentId}/content';

/// Owner-only file management. Bytes use a bounded base64 JSON envelope; no
/// generic binary download or model-provided owner identity is introduced.
void mountAgentOwnerFileRoutes(
  Router router, {
  required AgentOwnerFileService service,
  required Authenticator authenticate,
}) {
  Future<HostResponse?> denied(HostRequest request) async {
    final current = await authenticate(request);
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Authentication required'),
      );
    }
    return null;
  }

  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid owner file input'),
  );

  router.get(ownerFilesRoute, (request) async {
    final failure = await denied(request);
    if (failure != null) return failure;
    if (request.body != null ||
        request.query.keys.any((key) => key != 'limit')) {
      return invalid();
    }
    final raw = request.query['limit'];
    final limit = raw == null ? 20 : int.tryParse(raw);
    if (limit == null) return invalid();
    return HostResponse.fromResult(
      await service.list(ownerId: request.principal!.accountId, limit: limit),
      (files) => {
        'files': [for (final file in files) file.toJson()],
      },
    );
  });

  router.get(ownerFileContentRoute, (request) async {
    final failure = await denied(request);
    if (failure != null) return failure;
    if (request.body != null || request.query.isNotEmpty) return invalid();
    return HostResponse.fromResult(
      await service.read(
        ownerId: request.principal!.accountId,
        attachmentId: request.pathParams['attachmentId'] ?? '',
      ),
      (content) => {
        'attachmentId': content.item.attachmentId,
        'name': content.item.name,
        'mime': content.item.mime,
        'size': content.item.size,
        'sha256': content.sha256,
        'dataBase64': base64Encode(content.bytes),
      },
    );
  });

  router.delete(ownerFileRoute, (request) async {
    final failure = await denied(request);
    if (failure != null) return failure;
    if (request.body != null || request.query.isNotEmpty) return invalid();
    return HostResponse.fromResult(
      await service.delete(
        ownerId: request.principal!.accountId,
        attachmentId: request.pathParams['attachmentId'] ?? '',
      ),
      (_) => {'deleted': true},
    );
  });
}
