import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../accounts/db_authenticator.dart';
import '../../audit/audit_log.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'group_chain_service.dart';
import 'group_poll_service.dart';

/// Route-list page size limits (CONTRACT-v1 §3.2).
const int _defaultLimit = 20;
const int _maxLimit = 50;

const Set<String> _pollCreateKeys = {
  'question',
  'options',
  'multiSelect',
  'anonymous',
  'closesAt',
};
const Set<String> _chainCreateKeys = {'title', 'note', 'closesAt'};

/// Mounts FR-24 group polling and chain (接龙) endpoints.
///
/// Actor identity always comes from the live authenticated bearer + principal
/// (never from request JSON). All authorization, encryption and count/position
/// authority lives inside `GroupPollService`/`GroupChainService` transactions;
/// this layer only validates transport shapes, calls the service, records
/// id-enums-only audit rows and encodes responses.
void mountGroupCollabRoutes(
  Router router, {
  required Database database,
  required ColumnCipher cipher,
  required Clock clock,
  required AccountsDomain accounts,
  required AuditLog audit,
}) {
  final polls = GroupPollService(
    database: database,
    cipher: cipher,
    clock: clock,
  );
  final chains = GroupChainService(
    database: database,
    cipher: cipher,
    clock: clock,
  );

  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid group tool input'),
  );
  HostResponse unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );

  Future<String?> actorId(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return null;
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    if ((await accounts.scope(bearer)).isErr) return null;
    final current = await accounts.authenticate(bearer);
    if (current == null ||
        current.accountId != principal.accountId ||
        current.deviceId != principal.deviceId) {
      return null;
    }
    return _pathId(principal.accountId);
  }

  Future<void> record(
    String actor,
    String action,
    String targetKind,
    String targetId,
    Map<String, Object?> meta,
  ) => audit.record(
    AuditEntry(
      at: clock.now(),
      actorId: actor,
      action: action,
      targetKind: targetKind,
      targetId: targetId,
      meta: meta,
    ),
  );

  // ---- polls -----------------------------------------------------------------

  router.get(Routes.groupPolls, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final limit = _limit(request);
    if (conversation == null || limit == null || request.body != null) {
      return invalid();
    }
    final result = await polls.list(
      actorAccountId: actor,
      conversationId: conversation,
      limit: limit,
    );
    final now = clock.now().toUtc();
    return HostResponse.fromResult(
      result,
      (views) => {
        'items': [for (final view in views) _pollSummaryJson(view, now)],
      },
    );
  });

  router.post(Routes.groupPolls, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    if (conversation == null || request.query.isNotEmpty) return invalid();
    final body = request.jsonObject().valueOrNull;
    if (body == null || body.keys.any((key) => !_pollCreateKeys.contains(key))) {
      return invalid();
    }
    final question = body['question'];
    final options = body['options'];
    final multiSelect = body['multiSelect'];
    final anonymous = body['anonymous'];
    if (question is! String ||
        options is! List ||
        (multiSelect != null && multiSelect is! bool) ||
        (anonymous != null && anonymous is! bool)) {
      return invalid();
    }
    final parsedOptions = <String>[];
    for (final option in options) {
      if (option is! String) return invalid();
      parsedOptions.add(option);
    }
    var closesAt = body['closesAt'] == null
        ? null
        : _parseInstant(body['closesAt']);
    if (body['closesAt'] != null && closesAt == null) return invalid();
    final result = await polls.create(
      actorAccountId: actor,
      conversationId: conversation,
      question: question,
      options: parsedOptions,
      multiSelect: multiSelect == true,
      anonymous: anonymous == true,
      closesAt: closesAt,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final view = result.value;
    await record(actor, 'group.poll.create', 'groupPoll', view.poll.id, {
      'conversationId': conversation,
    });
    return HostResponse(201, json: _pollDetailJson(view, clock.now().toUtc()));
  });

  router.get(Routes.groupPoll, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final poll = _pathId(request.pathParams['pollId']);
    if (conversation == null ||
        poll == null ||
        request.body != null ||
        request.query.isNotEmpty) {
      return invalid();
    }
    final result = await polls.detail(
      actorAccountId: actor,
      conversationId: conversation,
      pollId: poll,
    );
    final now = clock.now().toUtc();
    return HostResponse.fromResult(result, (view) => _pollDetailJson(view, now));
  });

  router.add('PATCH', Routes.groupPoll, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final poll = _pathId(request.pathParams['pollId']);
    if (conversation == null ||
        poll == null ||
        request.query.isNotEmpty ||
        !_closeAction(request)) {
      return invalid();
    }
    final result = await polls.close(
      actorAccountId: actor,
      conversationId: conversation,
      pollId: poll,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final change = result.value;
    if (change.changed) {
      await record(actor, 'group.poll.close', 'groupPoll', poll, {
        'conversationId': conversation,
      });
    }
    return HostResponse.ok(_pollDetailJson(change.view, clock.now().toUtc()));
  });

  router.post(Routes.groupPollVotes, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final poll = _pathId(request.pathParams['pollId']);
    if (conversation == null || poll == null || request.query.isNotEmpty) {
      return invalid();
    }
    final body = request.jsonObject().valueOrNull;
    if (body == null || body.length != 1 || !body.containsKey('choice')) {
      return invalid();
    }
    final choice = _choice(body['choice']);
    if (choice == null) return invalid();
    final result = await polls.vote(
      actorAccountId: actor,
      conversationId: conversation,
      pollId: poll,
      choice: choice,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final change = result.value;
    await record(actor, 'group.poll.vote', 'groupPoll', poll, {
      'conversationId': conversation,
    });
    return HostResponse.ok(_pollDetailJson(change.view, clock.now().toUtc()));
  });

  router.delete(Routes.groupPollVotes, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final poll = _pathId(request.pathParams['pollId']);
    if (conversation == null ||
        poll == null ||
        request.query.isNotEmpty ||
        request.body != null) {
      return invalid();
    }
    final result = await polls.unvote(
      actorAccountId: actor,
      conversationId: conversation,
      pollId: poll,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final change = result.value;
    if (change.changed) {
      await record(actor, 'group.poll.vote.revoke', 'groupPoll', poll, {
        'conversationId': conversation,
      });
    }
    return HostResponse.ok(_pollDetailJson(change.view, clock.now().toUtc()));
  });

  // ---- chains ----------------------------------------------------------------

  router.get(Routes.groupChains, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final limit = _limit(request);
    if (conversation == null || limit == null || request.body != null) {
      return invalid();
    }
    final result = await chains.list(
      actorAccountId: actor,
      conversationId: conversation,
      limit: limit,
    );
    final now = clock.now().toUtc();
    return HostResponse.fromResult(
      result,
      (items) => {
        'items': [
          for (final item in items) _chainSummaryJson(item, now),
        ],
      },
    );
  });

  router.post(Routes.groupChains, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    if (conversation == null || request.query.isNotEmpty) return invalid();
    final body = request.jsonObject().valueOrNull;
    if (body == null ||
        body.keys.any((key) => !_chainCreateKeys.contains(key))) {
      return invalid();
    }
    final title = body['title'];
    final note = body['note'];
    if (title is! String || (note != null && note is! String)) {
      return invalid();
    }
    final closesAt = body['closesAt'] == null
        ? null
        : _parseInstant(body['closesAt']);
    if (body['closesAt'] != null && closesAt == null) return invalid();
    final result = await chains.create(
      actorAccountId: actor,
      conversationId: conversation,
      title: title,
      note: note as String?,
      closesAt: closesAt,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final view = result.value;
    await record(actor, 'group.chain.create', 'groupChain', view.chain.id, {
      'conversationId': conversation,
    });
    return HostResponse(
      201,
      json: _chainDetailJson(view, clock.now().toUtc()),
    );
  });

  router.get(Routes.groupChain, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final chain = _pathId(request.pathParams['chainId']);
    if (conversation == null ||
        chain == null ||
        request.body != null ||
        request.query.isNotEmpty) {
      return invalid();
    }
    final result = await chains.detail(
      actorAccountId: actor,
      conversationId: conversation,
      chainId: chain,
    );
    final now = clock.now().toUtc();
    return HostResponse.fromResult(
      result,
      (view) => _chainDetailJson(view, now),
    );
  });

  router.add('PATCH', Routes.groupChain, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final chain = _pathId(request.pathParams['chainId']);
    if (conversation == null ||
        chain == null ||
        request.query.isNotEmpty ||
        !_closeAction(request)) {
      return invalid();
    }
    final result = await chains.close(
      actorAccountId: actor,
      conversationId: conversation,
      chainId: chain,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final change = result.value;
    if (change.changed) {
      await record(actor, 'group.chain.close', 'groupChain', chain, {
        'conversationId': conversation,
      });
    }
    return HostResponse.ok(_chainDetailJson(change.view, clock.now().toUtc()));
  });

  router.delete(Routes.groupChain, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final chain = _pathId(request.pathParams['chainId']);
    if (conversation == null ||
        chain == null ||
        request.query.isNotEmpty ||
        request.body != null) {
      return invalid();
    }
    final result = await chains.delete(
      actorAccountId: actor,
      conversationId: conversation,
      chainId: chain,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    await record(actor, 'group.chain.delete', 'groupChain', chain, {
      'conversationId': conversation,
    });
    return HostResponse.ok({'removed': result.value});
  });

  router.post(Routes.groupChainEntries, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final chain = _pathId(request.pathParams['chainId']);
    if (conversation == null || chain == null || request.query.isNotEmpty) {
      return invalid();
    }
    final body = request.jsonObject().valueOrNull;
    if (body == null || body.length != 1 || body['text'] is! String) {
      return invalid();
    }
    final result = await chains.join(
      actorAccountId: actor,
      conversationId: conversation,
      chainId: chain,
      text: body['text'] as String,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final change = result.value;
    await record(actor, 'group.chain.entry', 'groupChain', chain, {
      'conversationId': conversation,
      'position': change.view.myEntry?.position,
    });
    return HostResponse.ok(_chainDetailJson(change.view, clock.now().toUtc()));
  });

  router.delete(Routes.groupChainEntries, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = _pathId(request.pathParams['conversationId']);
    final chain = _pathId(request.pathParams['chainId']);
    if (conversation == null ||
        chain == null ||
        request.query.isNotEmpty ||
        request.body != null) {
      return invalid();
    }
    final result = await chains.revokeEntry(
      actorAccountId: actor,
      conversationId: conversation,
      chainId: chain,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final change = result.value;
    if (change.changed) {
      await record(actor, 'group.chain.entry.revoke', 'groupChain', chain, {
        'conversationId': conversation,
      });
    }
    return HostResponse.ok(_chainDetailJson(change.view, clock.now().toUtc()));
  });
}

String? _pathId(Object? raw) {
  if (raw is! String) return null;
  try {
    return validateId(raw);
  } on FormatException {
    return null;
  }
}

int? _limit(HostRequest request) {
  if (request.query.keys.any((key) => key != 'limit')) return null;
  final raw = request.query['limit'];
  if (raw == null) return _defaultLimit;
  final value = int.tryParse(raw);
  if (value == null || value < 1 || value > _maxLimit) return null;
  return value;
}

/// Strict UTC ISO-8601 instant: a full date-time with `Z` or a numeric offset.
DateTime? _parseInstant(Object? value) {
  if (value is! String) return null;
  final pattern = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d{1,9})?)?(Z|[+-]\d{2}:\d{2})$',
  );
  if (!pattern.hasMatch(value)) return null;
  final parsed = DateTime.tryParse(value);
  return parsed?.toUtc();
}

List<int>? _choice(Object? value) {
  if (value is! List) return null;
  final choice = <int>[];
  for (final entry in value) {
    if (entry is! int) return null;
    choice.add(entry);
  }
  return choice;
}

bool _closeAction(HostRequest request) {
  final body = request.jsonObject().valueOrNull;
  return body != null && body.length == 1 && body['action'] == 'close';
}

String _iso(DateTime moment) => moment.toUtc().toIso8601String();

Map<String, Object?> _pollSummaryJson(GroupPollView view, DateTime now) {
  final poll = view.poll;
  return {
    'id': poll.id,
    'conversationId': poll.conversationId,
    'creatorId': poll.creatorId,
    'question': poll.question,
    'options': poll.options,
    'multiSelect': poll.multiSelect,
    'anonymous': poll.anonymous,
    if (poll.closesAt != null) 'closesAt': _iso(poll.closesAt!),
    if (poll.closedAt != null) 'closedAt': _iso(poll.closedAt!),
    'status': poll.isClosedAt(now) ? 'closed' : 'open',
    'createdAt': _iso(poll.createdAt),
    'totalVotes': view.totalVotes,
    'counts': view.counts,
    'myChoice': view.myChoice,
  };
}

Map<String, Object?> _pollDetailJson(GroupPollView view, DateTime now) {
  final json = _pollSummaryJson(view, now);
  if (!view.poll.anonymous) {
    json['voters'] = [
      for (final vote in view.votes)
        {
          'accountId': vote.voterId,
          'choice': vote.choice,
          'at': _iso(vote.at),
        },
    ];
  }
  return json;
}

Map<String, Object?> _chainSummaryJson(GroupChainSummary item, DateTime now) {
  final chain = item.chain;
  final mine = item.myEntry;
  return {
    'id': chain.id,
    'conversationId': chain.conversationId,
    'creatorId': chain.creatorId,
    'title': chain.title,
    if (chain.note != null) 'note': chain.note,
    if (chain.closesAt != null) 'closesAt': _iso(chain.closesAt!),
    if (chain.closedAt != null) 'closedAt': _iso(chain.closedAt!),
    'status': chain.isClosedAt(now) ? 'closed' : 'open',
    'createdAt': _iso(chain.createdAt),
    'entryCount': item.entryCount,
    if (mine != null)
      'myEntry': {'id': mine.id, 'text': mine.text, 'position': mine.position},
  };
}

Map<String, Object?> _chainDetailJson(GroupChainView view, DateTime now) {
  final json = _chainSummaryJson(
    GroupChainSummary(
      chain: view.chain,
      entryCount: view.entryCount,
      myEntry: view.myEntry,
    ),
    now,
  );
  json['entries'] = [
    for (final entry in view.entries)
      {
        'id': entry.id,
        'accountId': entry.accountId,
        'text': entry.text,
        'position': entry.position,
        'createdAt': _iso(entry.createdAt),
        'updatedAt': _iso(entry.updatedAt),
      },
  ];
  return json;
}
