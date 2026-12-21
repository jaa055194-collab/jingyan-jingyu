import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'push_service.dart';

/// R3/N2 push routes. Identity (account + device) always comes from the
/// authenticated principal set by the host pipeline; clients never choose whose
/// binding or delivery they touch. [mountPushRoutes] deliberately depends only
/// on [PushService] so the `push` module adds no cross-module import edge.
///
/// * `PUT    /api/v1/push/devices/current` — register/rotate this device's
///   vendor binding (`PushDeviceRegistration` body, no unknown fields).
/// * `DELETE /api/v1/push/devices/current` — unregister this device binding.
/// * `POST   /api/v1/push/receipts` — bounded batch of hint/received/displayed/
///   read facts (`PushReceiptBatch` body); per-item recorded/duplicate/rejected.
/// * `GET    /api/v1/push/deliveries/{deliveryId}` — account-scoped timeline.
void mountPushRoutes(Router router, {required PushService service}) {
  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid push input'),
  );
  HostResponse unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );

  Principal? principalOf(HostRequest request) => request.principal;

  router.put(Routes.pushDeviceCurrent, (request) async {
    final principal = principalOf(request);
    if (principal == null) return unauthenticated();
    if (request.query.isNotEmpty) return invalid();
    final PushDeviceRegistration registration;
    try {
      registration = PushDeviceRegistration.parse(request.body);
    } on FormatException {
      return invalid();
    }
    final result = await service.registerDevice(
      principal.accountId,
      principal.deviceId,
      registration,
    );
    return HostResponse.fromResult(
      result,
      (binding) => {'binding': binding.toJson()},
    );
  });

  router.delete(Routes.pushDeviceCurrent, (request) async {
    final principal = principalOf(request);
    if (principal == null) return unauthenticated();
    if (request.query.isNotEmpty || request.body != null) return invalid();
    final result = await service.unregisterDevice(
      principal.accountId,
      principal.deviceId,
    );
    return HostResponse.fromResult(
      result,
      (binding) => {'binding': binding?.toJson()},
    );
  });

  router.post(Routes.pushReceipts, (request) async {
    final principal = principalOf(request);
    if (principal == null) return unauthenticated();
    if (request.query.isNotEmpty) return invalid();
    final PushReceiptBatch batch;
    try {
      batch = PushReceiptBatch.parse(request.body);
    } on FormatException {
      return invalid();
    }
    final result = await service.applyReceipts(
      accountId: principal.accountId,
      deviceId: principal.deviceId,
      facts: batch.receipts,
    );
    return HostResponse.fromResult(
      result,
      (items) => {
        'results': [for (final item in items) item.toJson()],
      },
    );
  });

  router.get(Routes.pushDelivery, (request) async {
    final principal = principalOf(request);
    if (principal == null) return unauthenticated();
    if (request.query.isNotEmpty || request.body != null) return invalid();
    final deliveryId = request.pathParams['deliveryId'] ?? '';
    final result = await service.getDelivery(principal.accountId, deliveryId);
    return HostResponse.fromResult(result, (timeline) => timeline.toJson());
  });
}
