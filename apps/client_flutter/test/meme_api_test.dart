import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/meme_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

Map<String, Object?> memeJson({
  String id = 'meme-1',
  String layer = 'personal',
  String source = 'user',
  bool canEdit = true,
}) => {
  'id': id,
  'layer': layer,
  'reply': '我们的暗号',
  'regexTriggers': <String>['暗号'],
  'keywords': <String>['我们的暗号'],
  'occasion': 'private',
  'relationship': 'owner',
  'expiresAt': '2026-12-09T00:00:00.000Z',
  'source': source,
  'canEdit': canEdit,
  'ownerId': 'owner',
  'createdAt': '2026-12-08T00:00:00.000Z',
};

Map<String, Object?> proposalJson({String status = 'pending'}) => {
  'id': 'proposal-1',
  'status': status,
  'reply': '今晚吃鸡',
  'regexTriggers': <String>['吃鸡'],
  'keywords': <String>[],
  'occasion': null,
  'relationship': null,
  'expiresAt': null,
  'reason': '我们之间可以这么玩',
  'createdAt': '2026-12-08T00:00:00.000Z',
  'decidedAt': status == 'pending' ? null : '2026-12-08T01:00:00.000Z',
};

/// One typed read failure with an exact reason, without matching the private
/// message the host may have sent.
Matcher throwsMemeReadFailure(MemeLibraryReadFailure reason) => throwsA(
  isA<MemeLibraryReadException>().having(
    (error) => error.reason,
    'reason',
    reason,
  ),
);

void main() {
  late HttpServer server;
  late HostConnection connection;
  late MemeLibraryApi api;
  late List<(String, String, String?, String)> requests;
  late List<Object?> responses;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture-token',
    );
    api = MemeLibraryApi(connection);
    requests = <(String, String, String?, String)>[];
    responses = <Object?>[];
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add((
        request.method,
        request.uri.path,
        request.headers.value(HttpHeaders.authorizationHeader),
        body,
      ));
      final response = responses.removeAt(0);
      if (response is int) {
        request.response.statusCode = response;
        request.response.write(jsonEncode({'error': 'not_found'}));
      } else {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(response));
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  String path([String suffix = '']) =>
      '${Routes.aiMemes.replaceFirst('{aiId}', 'profile')}$suffix';

  test(
    'list uses the exact route and parses layer ownership and expiry',
    () async {
      responses.add({
        'items': [
          memeJson(
            id: 'general-666',
            layer: 'general',
            source: 'builtin',
            canEdit: false,
          ),
          memeJson(id: 'circle-1', layer: 'circle', canEdit: false),
          memeJson(id: 'personal-1'),
        ],
        'counts': {'general': 1, 'circle': 1, 'personal': 1, 'editable': 1},
      });
      final items = await api.listMemes('profile');
      expect(requests.single, ('GET', path(), 'Bearer fixture-token', ''));
      expect(items, hasLength(3));
      expect(items.first.layer, MemeLayer.general);
      expect(items.first.source, MemeSource.builtin);
      expect(items.first.canEdit, isFalse);
      expect(items.last.layer, MemeLayer.personal);
      expect(items.last.canEdit, isTrue);
      expect(items.last.expiresAt, DateTime.utc(2026, 12, 9));
      expect(items.last.relationship, 'owner');
      expect(() => items.clear(), throwsUnsupportedError);
    },
  );

  test(
    'malformed library responses are rejected without leaking content',
    () async {
      for (final payload in [
        <Object?>[],
        {'items': <Object?>[], 'counts': 'bad'},
        {
          'items': [memeJson()..remove('source')],
          'counts': <String, int>{},
        },
        {
          'items': [memeJson()..['layer'] = 'admin'],
          'counts': <String, int>{},
        },
        {
          'items': [memeJson()..['canEdit'] = 'yes'],
          'counts': <String, int>{},
        },
        {
          'items': [memeJson()..['expiresAt'] = 'tomorrow'],
          'counts': <String, int>{},
        },
      ]) {
        responses.add(payload);
        await expectLater(
          api.listMemes('profile'),
          throwsMemeReadFailure(MemeLibraryReadFailure.malformed),
        );
      }
    },
  );

  test(
    'a host without the meme routes is reported as outdated, not down',
    () async {
      responses.add(404);
      await expectLater(
        api.listMemes('profile'),
        throwsMemeReadFailure(MemeLibraryReadFailure.outdatedHost),
      );
      expect(requests.single, ('GET', path(), 'Bearer fixture-token', ''));
    },
  );

  test(
    'host and transport failures stay transient, never outdated',
    () async {
      responses.add(503);
      await expectLater(
        api.listMemes('profile'),
        throwsMemeReadFailure(MemeLibraryReadFailure.unavailable),
      );
      // A refused connection is the network-level failure the surface must not
      // call an outdated host either.
      await server.close(force: true);
      await expectLater(
        api.listMemes('profile'),
        throwsMemeReadFailure(MemeLibraryReadFailure.unavailable),
      );
      expect(requests, hasLength(1));
    },
  );

  test('additive response keys are ignored but sensitive unknown keys are rejected', () async {
    responses.add({
      'items': [memeJson()],
      'counts': const {'general': 0, 'circle': 0, 'personal': 1, 'editable': 1},
      'nextCursor': 'opaque',
    });
    expect((await api.listMemes('profile')).single.id, 'meme-1');

    responses.add({'item': memeJson(), 'auditId': 'safe-receipt'});
    final draft = MemeDraft(layer: MemeLayer.personal, reply: '我们的暗号');
    expect((await api.createMeme('profile', draft)).id, 'meme-1');

    responses.add({
      'items': [memeJson()],
      'counts': <String, int>{},
      'apiKey': 'must-not-pass',
    });
    await expectLater(
      api.listMemes('profile'),
      throwsMemeReadFailure(MemeLibraryReadFailure.malformed),
    );
    expect(requests, hasLength(3));
  });

  test('create sends only strict user-defined draft fields', () async {
    responses.add({'item': memeJson()});
    final draft = MemeDraft(
      layer: MemeLayer.personal,
      reply: '我们的暗号',
      regexTriggers: const <String>['暗号'],
      keywords: const <String>['我们的暗号'],
      occasion: 'private',
      relationship: 'owner',
      expiresAt: DateTime.utc(2026, 12, 9),
    );
    final item = await api.createMeme('profile', draft);
    expect(item.id, 'meme-1');
    expect(requests.single.$1, 'POST');
    expect(requests.single.$2, path());
    expect(jsonDecode(requests.single.$4), {
      'layer': 'personal',
      'reply': '我们的暗号',
      'regexTriggers': <String>['暗号'],
      'keywords': <String>['我们的暗号'],
      'occasion': 'private',
      'relationship': 'owner',
      'expiresAt': '2026-12-09T00:00:00.000Z',
    });
    expect(requests.single.$4, isNot(contains('ownerId')));
    expect(requests.single.$4, isNot(contains('source')));
  });

  test('update and delete address only the selected editable meme', () async {
    responses.add({'item': memeJson()});
    responses.add({'deleted': true, 'id': 'meme-1'});
    final draft = MemeDraft(
      layer: MemeLayer.circle,
      reply: '我们的暗号',
      regexTriggers: const <String>['暗号'],
      keywords: const <String>['我们的暗号'],
      occasion: 'private',
      relationship: 'owner',
      expiresAt: DateTime.utc(2026, 12, 9),
    );
    await api.updateMeme('profile', 'meme-1', draft);
    await api.deleteMeme('profile', 'meme-1');
    expect(requests[0].$1, 'PATCH');
    expect(requests[0].$2, path('/meme-1'));
    expect(jsonDecode(requests[0].$4), {
      'reply': '我们的暗号',
      'regexTriggers': <String>['暗号'],
      'keywords': <String>['我们的暗号'],
      'occasion': 'private',
      'relationship': 'owner',
      'expiresAt': '2026-12-09T00:00:00.000Z',
    });
    expect(requests[1], (
      'DELETE',
      path('/meme-1'),
      'Bearer fixture-token',
      '',
    ));
  });

  test(
    'proposal approval and rejection are explicit one-shot decisions',
    () async {
      responses.add({
        'items': [proposalJson()],
        'count': 1,
      });
      responses.add({
        'proposal': proposalJson(status: 'approved'),
        'meme': memeJson(id: 'meme-proposal-1', source: 'ai_approved'),
      });
      responses.add({'proposal': proposalJson(status: 'rejected')});

      final pending = await api.listProposals('profile');
      expect(pending.single.status, MemeProposalStatus.pending);
      final approved = await api.decideProposal(
        'profile',
        'proposal-1',
        MemeProposalDecision.approve,
      );
      expect(approved.proposal.status, MemeProposalStatus.approved);
      expect(approved.meme?.source, MemeSource.aiApproved);
      final rejected = await api.decideProposal(
        'profile',
        'proposal-1',
        MemeProposalDecision.reject,
      );
      expect(rejected.proposal.status, MemeProposalStatus.rejected);
      expect(rejected.meme, isNull);
      expect(requests.map((request) => request.$1), ['GET', 'POST', 'POST']);
      expect(jsonDecode(requests[1].$4), {'decision': 'approve'});
      expect(jsonDecode(requests[2].$4), {'decision': 'reject'});
    },
  );

  test('invalid ids and drafts fail locally without a request', () async {
    final valid = MemeDraft(layer: MemeLayer.personal, reply: '暗号');
    await expectLater(api.listMemes('bad profile'), throwsFormatException);
    await expectLater(
      api.createMeme(
        'profile',
        MemeDraft(layer: MemeLayer.general, reply: '内置'),
      ),
      throwsFormatException,
    );
    await expectLater(
      api.createMeme(
        'profile',
        MemeDraft(layer: MemeLayer.personal, reply: ' '),
      ),
      throwsFormatException,
    );
    await expectLater(
      api.deleteMeme('profile', 'bad/id'),
      throwsFormatException,
    );
    await expectLater(
      api.decideProposal('profile', 'bad/id', MemeProposalDecision.approve),
      throwsFormatException,
    );
    expect(requests, isEmpty);
    expect(valid.layer, MemeLayer.personal);
  });
}
