import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/database.dart';
import 'brain_liveness_settings.dart';
import 'meme_library.dart';
import 'meme_store.dart';
import 'owner_reply_liveness.dart';

/// M07 brain module: registers the liveness settings capability, the persisted
/// three-layer meme library, and the owner-facing switches and meme routes.
///
/// The module owns no timer and performs no model call. The automatic reply
/// path is the existing owner-direct observer; this module only supplies the
/// per-AI switches and the curated S1/S2 helpers it uses.
final class BrainLivenessModule extends HostModule {
  BrainLivenessModule({
    required this.database,
    required this.clock,
    required this.settings,
    required this.liveness,
  }) : memes = MemeLibraryStore(database: database, clock: clock) {
    liveness.attachMemeStore(memes);
  }

  final Database database;
  final Clock clock;
  final BrainLivenessSettings settings;
  final OwnerReplyLiveness liveness;
  final MemeLibraryStore memes;

  @override
  String get name => 'brain';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<BrainLivenessSettings>(settings, owner: name);
    services.provide<OwnerReplyLiveness>(liveness, owner: name);
    services.provide<MemeLibraryStore>(memes, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.aiBrainLiveness, (r) => _handle(r, write: false));
    router.put(Routes.aiBrainLiveness, (r) => _handle(r, write: true));
    router.get(Routes.aiMemes, _listMemes);
    router.post(Routes.aiMemes, _createMeme);
    router.add('PATCH', Routes.aiMeme, _updateMeme);
    router.delete(Routes.aiMeme, _deleteMeme);
    router.get(Routes.aiMemeProposals, _listProposals);
    router.post(Routes.aiMemeProposals, _proposeMeme);
    router.post(Routes.aiMemeProposalDecision, _decideProposal);
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid brain input'),
  );

  HostResponse _unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );

  HostResponse _response(Result<Map<String, Object?>> result) => result.isOk
      ? HostResponse(
          200,
          json: result.value,
          headers: const {'Cache-Control': 'no-store'},
        )
      : HostResponse.failure(result.failureOrNull!);

  Future<HostResponse> _handle(
    HostRequest request, {
    required bool write,
  }) async {
    final principal = request.principal;
    final authorization = request.headers['authorization'];
    if (principal == null ||
        authorization == null ||
        !authorization.startsWith('Bearer ')) {
      return _unauthenticated();
    }
    if (request.query.isNotEmpty) return _invalid();
    final AiId ai;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return _invalid();
    }
    final caller = (
      owner: principal.accountId,
      device: principal.deviceId,
      bearer: authorization.substring(7).trim(),
    );
    if (!write) {
      final length = request.headers['content-length'];
      if (request.body != null ||
          (length != null && int.tryParse(length) != 0) ||
          request.headers.containsKey('transfer-encoding')) {
        return _invalid();
      }
      return _response(await settings.settings(caller, ai));
    }
    final body = request.jsonObject().valueOrNull;
    if (body == null ||
        body.length != 3 ||
        !const {
          'expectedRevision',
          'paddingEnabled',
          'pacingEnabled',
        }.every(body.containsKey)) {
      return _invalid();
    }
    final revision = body['expectedRevision'];
    final padding = body['paddingEnabled'];
    final pacing = body['pacingEnabled'];
    if (revision is! int || padding is! bool || pacing is! bool) {
      return _invalid();
    }
    return _response(
      await settings.settings(
        caller,
        ai,
        update: (
          expectedRevision: revision,
          paddingEnabled: padding,
          pacingEnabled: pacing,
        ),
      ),
    );
  }

  Future<String?> _currentOwner(HostRequest request) async {
    final principal = request.principal;
    final header = request.headers['authorization'];
    if (principal == null || header == null || !header.startsWith('Bearer ')) {
      return null;
    }
    final bearer = header.substring(7).trim();
    if (bearer.length != 22) return null;
    final rows = await database.query(
      '''
SELECT a.kind FROM device d JOIN refresh_token r ON r.device_id=d.id
JOIN account a ON a.id=d.account_id AND a.disabled=0
WHERE d.id=? AND d.account_id=? AND d.access_hash=? AND d.access_expires>?''',
      [
        principal.deviceId,
        principal.accountId,
        sha256.convert(utf8.encode(bearer)).toString(),
        clock.now().toUtc().millisecondsSinceEpoch,
      ],
    );
    if (rows.length != 1 || rows.single['kind'] != 'human') return null;
    return principal.accountId;
  }

  Future<AiId?> _ai(HostRequest request) async {
    try {
      return AiId.parse(request.pathParams['aiId'] ?? '');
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

  Map<String, Object?>? _body(
    HostRequest request,
    Set<String> allowed, {
    Set<String> required = const <String>{},
  }) {
    final body = request.jsonObject().valueOrNull;
    if (body == null) return null;
    if (body.keys.any((key) => !allowed.contains(key))) return null;
    if (required.any((key) => !body.containsKey(key))) return null;
    return body;
  }

  List<String>? _stringList(Object? value) {
    if (value is! List) return null;
    final result = <String>[];
    for (final item in value) {
      if (item is! String) return null;
      result.add(item);
    }
    return result;
  }

  DateTime? _date(Object? value) {
    if (value is! String) return null;
    final parsed = DateTime.tryParse(value);
    if (parsed == null || !parsed.isUtc) return null;
    return parsed;
  }

  Future<HostResponse> _listMemes(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    final ai = await _ai(request);
    if (ai == null || request.query.isNotEmpty || !_bodyless(request)) {
      return _invalid();
    }
    return _response(await memes.list(ownerAccountId: owner, ai: ai));
  }

  Future<HostResponse> _createMeme(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    final ai = await _ai(request);
    if (ai == null || request.query.isNotEmpty) return _invalid();
    final body = _body(
      request,
      const {
        'layer',
        'reply',
        'regexTriggers',
        'keywords',
        'occasion',
        'relationship',
        'expiresAt',
      },
      required: const {'layer', 'reply'},
    );
    if (body == null) return _invalid();
    final layer = _layer(body['layer']);
    final reply = body['reply'];
    final rawTriggers = body['regexTriggers'];
    final rawKeywords = body['keywords'];
    final occasion = body['occasion'];
    final relationship = body['relationship'];
    final rawExpiry = body['expiresAt'];
    if (layer == null ||
        reply is! String ||
        (rawTriggers != null && _stringList(rawTriggers) == null) ||
        (rawKeywords != null && _stringList(rawKeywords) == null) ||
        (occasion != null && occasion is! String) ||
        (relationship != null &&
            (relationship is! String || relationship.trim().isEmpty)) ||
        (rawExpiry != null && _date(rawExpiry) == null)) {
      return _invalid();
    }
    return _response(
      await memes.create(
        ownerAccountId: owner,
        ai: ai,
        layer: layer,
        reply: reply,
        regexTriggers: _stringList(rawTriggers) ?? const <String>[],
        keywords: _stringList(rawKeywords) ?? const <String>[],
        occasion: occasion as String?,
        relationship: relationship as String?,
        expiresAt: rawExpiry == null ? null : _date(rawExpiry),
      ),
    );
  }

  MemeLayer? _layer(Object? value) {
    if (value is! String) return null;
    for (final layer in MemeLayer.values) {
      if (layer.name == value) return layer;
    }
    return null;
  }

  Future<HostResponse> _updateMeme(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    final ai = await _ai(request);
    if (ai == null || request.query.isNotEmpty) return _invalid();
    final body = _body(
      request,
      const {
        'reply',
        'regexTriggers',
        'keywords',
        'occasion',
        'relationship',
        'expiresAt',
      },
      required: const {'reply'},
    );
    if (body == null) return _invalid();
    final memeId = request.pathParams['memeId'] ?? '';
    if (memeId.isEmpty) return _invalid();
    final reply = body['reply'];
    final rawTriggers = body['regexTriggers'];
    final rawKeywords = body['keywords'];
    final occasion = body['occasion'];
    final relationship = body['relationship'];
    final rawExpiry = body['expiresAt'];
    if (reply is! String ||
        (rawTriggers != null && _stringList(rawTriggers) == null) ||
        (rawKeywords != null && _stringList(rawKeywords) == null) ||
        (occasion != null && occasion is! String) ||
        (relationship != null &&
            (relationship is! String || relationship.trim().isEmpty)) ||
        (rawExpiry != null && _date(rawExpiry) == null)) {
      return _invalid();
    }
    return _response(
      await memes.update(
        ownerAccountId: owner,
        ai: ai,
        memeId: memeId,
        reply: reply,
        regexTriggers: _stringList(rawTriggers) ?? const <String>[],
        keywords: _stringList(rawKeywords) ?? const <String>[],
        occasion: occasion as String?,
        relationship: relationship as String?,
        expiresAt: rawExpiry == null ? null : _date(rawExpiry),
      ),
    );
  }

  Future<HostResponse> _deleteMeme(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    final ai = await _ai(request);
    if (ai == null || request.query.isNotEmpty || !_bodyless(request)) {
      return _invalid();
    }
    final memeId = request.pathParams['memeId'] ?? '';
    if (memeId.isEmpty) return _invalid();
    return _response(
      await memes.delete(ownerAccountId: owner, ai: ai, memeId: memeId),
    );
  }

  Future<HostResponse> _listProposals(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    final ai = await _ai(request);
    if (ai == null || request.query.isNotEmpty || !_bodyless(request)) {
      return _invalid();
    }
    return _response(await memes.proposals(ownerAccountId: owner, ai: ai));
  }

  Future<HostResponse> _proposeMeme(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    final ai = await _ai(request);
    if (ai == null || request.query.isNotEmpty) return _invalid();
    final body = _body(
      request,
      const {
        'reply',
        'regexTriggers',
        'keywords',
        'occasion',
        'relationship',
        'expiresAt',
        'reason',
      },
      required: const {'reply'},
    );
    if (body == null) return _invalid();
    final reply = body['reply'];
    final rawTriggers = body['regexTriggers'];
    final rawKeywords = body['keywords'];
    final occasion = body['occasion'];
    final relationship = body['relationship'];
    final rawExpiry = body['expiresAt'];
    final reason = body['reason'];
    if (reply is! String ||
        (rawTriggers != null && _stringList(rawTriggers) == null) ||
        (rawKeywords != null && _stringList(rawKeywords) == null) ||
        (occasion != null && occasion is! String) ||
        (relationship != null &&
            (relationship is! String || relationship.trim().isEmpty)) ||
        (rawExpiry != null && _date(rawExpiry) == null) ||
        (reason != null && reason is! String)) {
      return _invalid();
    }
    return _response(
      await memes.propose(
        ownerAccountId: owner,
        ai: ai,
        suggestedReply: reply,
        regexTriggers: _stringList(rawTriggers) ?? const <String>[],
        keywords: _stringList(rawKeywords) ?? const <String>[],
        occasion: occasion as String?,
        relationship: relationship as String?,
        expiresAt: rawExpiry == null ? null : _date(rawExpiry),
        reason: reason as String?,
      ),
    );
  }

  Future<HostResponse> _decideProposal(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    final ai = await _ai(request);
    if (ai == null || request.query.isNotEmpty) return _invalid();
    final body = _body(
      request,
      const {'decision'},
      required: const {'decision'},
    );
    final proposalId = request.pathParams['proposalId'] ?? '';
    if (body == null || body['decision'] is! String || proposalId.isEmpty) {
      return _invalid();
    }
    return _response(
      await memes.decideProposal(
        ownerAccountId: owner,
        ai: ai,
        proposalId: proposalId,
        decision: body['decision']! as String,
      ),
    );
  }
}
