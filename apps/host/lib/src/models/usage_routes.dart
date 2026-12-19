import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../accounts/db_authenticator.dart';
import '../storage/database.dart';
import 'usage_attempts_reader.dart';
import 'usage_summary.dart';

void mountUsageRoutes(
  Router router, {
  required Database db,
  required Clock clock,
  required AccountsDomain accounts,
}) {
  router.get(Routes.aiUsage, (request) async {
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    final scoped = await accounts.scope(bearer);
    final current = scoped.isOk ? await accounts.authenticate(bearer) : null;
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    final AiId ai;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'Invalid AI profile'),
      );
    }
    if (request.query.isNotEmpty) {
      return HostResponse.failure(
        const Failure(
          FailureCode.invalidArgument,
          'Usage day is server derived',
        ),
      );
    }
    final result = await UsageSummary.forOwner(
      ownerId: current.accountId,
      db: db,
      clock: clock,
    ).today(ai);
    if (result.failureOrNull?.details['configurationRequired'] == true) {
      return HostResponse.ok({'configurationRequired': true});
    }
    return HostResponse.fromResult(result);
  });

  // --- R3/T4 owner-scoped usage attempts and reconciliation reads -----------
  //
  // Mounted from this existing module file so the route layer keeps its
  // published import edges (accounts/db_authenticator.dart is already an edge
  // of this source). Query/body strictness is enforced before any storage
  // read; owner scope is always the authenticated principal's own account.
  HostResponse attemptsUnauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );
  HostResponse attemptsInvalid([String message = 'Invalid usage attempts request']) =>
      HostResponse.failure(Failure(FailureCode.invalidArgument, message));

  Future<String?> attemptsOwner(HostRequest request) async {
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    final scoped = await accounts.scope(bearer);
    final current = scoped.isOk ? await accounts.authenticate(bearer) : null;
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return null;
    }
    return current.accountId;
  }

  ({String owner, AiId ai})? attemptsTarget(HostRequest request) {
    final owner = request.principal?.accountId;
    if (owner == null) return null;
    try {
      return (owner: owner, ai: AiId.parse(request.pathParams['aiId'] ?? ''));
    } on FormatException {
      return null;
    }
  }

  router.get(Routes.aiUsageAttempts, (request) async {
    final owner = await attemptsOwner(request);
    if (owner == null) return attemptsUnauthenticated();
    final target = attemptsTarget(request);
    if (target == null) return attemptsInvalid('Invalid AI profile');
    if (request.body != null) return attemptsInvalid();
    final result = await UsageAttemptsReader.forOwner(
      ownerId: owner,
      ai: target.ai,
      db: db,
      clock: clock,
    ).read(request.query);
    if (result.failureOrNull?.details['configurationRequired'] == true) {
      return HostResponse.ok({'configurationRequired': true});
    }
    return HostResponse.fromResult(result);
  });

  router.get(Routes.aiUsageAttempt, (request) async {
    final owner = await attemptsOwner(request);
    if (owner == null) return attemptsUnauthenticated();
    final target = attemptsTarget(request);
    if (target == null) return attemptsInvalid('Invalid AI profile');
    if (request.body != null || request.query.isNotEmpty) {
      return attemptsInvalid();
    }
    final result = await UsageAttemptsReader.forOwner(
      ownerId: owner,
      ai: target.ai,
      db: db,
      clock: clock,
    ).detail(request.pathParams['publicId'] ?? '');
    return HostResponse.fromResult(result);
  });
}
