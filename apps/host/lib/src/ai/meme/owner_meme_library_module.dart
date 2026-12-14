import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'owner_meme_library.dart';

/// Owner-only meme library: read-only list and candidates plus the explicit
/// per-meme enable switch and the explicit use recording entry point.
///
/// Every response is `Cache-Control: no-store`; nothing here injects into any
/// reply chain and no global switch is touched.
final class OwnerMemeLibraryModule extends HostModule {
  OwnerMemeLibraryModule(this.library, this.authenticate);
  final OwnerMemeLibrary library;
  final Authenticator authenticate;

  @override
  String get name => 'owner_meme_library';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  static final _memeId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid meme library input'),
  );

  Future<({String owner, String aiId})?> _identity(HostRequest request) async {
    final current = await authenticate(request);
    final header = request.headers['authorization'];
    final bearer = header != null && header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    if (current == null ||
        bearer.isEmpty ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return null;
    }
    try {
      return (
        owner: current.accountId,
        aiId: validateId(request.pathParams['aiId'] ?? '', kind: 'ai'),
      );
    } on FormatException {
      return null;
    }
  }

  bool _bodyless(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body == null &&
        (length == null || int.tryParse(length) == 0) &&
        !request.headers.containsKey('transfer-encoding');
  }

  HostResponse _respond(Result<Map<String, Object?>> result) => result.isOk
      ? HostResponse(
          200,
          json: result.value,
          headers: const {'Cache-Control': 'no-store'},
        )
      : HostResponse.failure(result.failureOrNull!);

  HostResponse _unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );

  Future<HostResponse> _list(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) return _unauthenticated();
    if (!_bodyless(request) || request.query.isNotEmpty) return _invalid();
    return _respond(
      await library.list(owner: identity.owner, aiId: identity.aiId),
    );
  }

  Future<HostResponse> _candidates(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) return _unauthenticated();
    if (!_bodyless(request) || request.query.isNotEmpty) return _invalid();
    return _respond(
      await library.candidates(owner: identity.owner, aiId: identity.aiId),
    );
  }

  Future<HostResponse> _setEnabled(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final memeId = request.pathParams['memeId'] ?? '';
    if (!_memeId.hasMatch(memeId)) return _invalid();
    final body = request.body;
    if (body is! Map ||
        body.length != 2 ||
        body['enabled'] is! bool ||
        body['expectedRevision'] is! int) {
      return _invalid();
    }
    return _respond(
      await library.setEnabled(
        owner: identity.owner,
        aiId: identity.aiId,
        memeId: memeId,
        expectedRevision: body['expectedRevision']! as int,
        enabled: body['enabled']! as bool,
      ),
    );
  }

  Future<HostResponse> _used(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final memeId = request.pathParams['memeId'] ?? '';
    if (!_memeId.hasMatch(memeId)) return _invalid();
    final body = request.body;
    if (body != null && (body is! Map || body.isNotEmpty)) return _invalid();
    return _respond(
      await library.recordUse(
        owner: identity.owner,
        aiId: identity.aiId,
        memeId: memeId,
      ),
    );
  }

  @override
  void mount(Router router) {
    router.get(Routes.aiOwnerMemeCandidates, _candidates);
    router.get(Routes.aiOwnerMeme, _list);
    router.put(Routes.aiOwnerMemeItem, _setEnabled);
    router.post(Routes.aiOwnerMemeUsed, _used);
  }
}
