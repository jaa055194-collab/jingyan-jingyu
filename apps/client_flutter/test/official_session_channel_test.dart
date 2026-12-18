// R3/G3b PR1 channel driver tests: strict wire encoding/decoding for
// inspect/create/attach/retire/append over the injected MethodChannel invoker.
// No platform channel: transport and malformed payloads must fail honestly.

import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_session_channel.dart';
import 'package:client_flutter/features/official_agent/official_session_driver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/official_session.dart';

OfficialHistorySeed _seed() {
  final metadata = OfficialHistorySeedMetadata(
    ownerAccountId: 'owner-1',
    aiProfileId: 'ai-profile-1',
    aiAccountId: 'ai-account-1',
    aiDisplayName: '小鲸',
    conversationId: 'conv-1',
    personaVersion: 2,
    authGeneration: 3,
    sessionGeneration: 1,
    importBatchId: 'batch-1',
    sourceCutoffSeq: 4,
    sourceRevision: 2,
    bindingDigest: 'a' * 64,
  );
  return buildOfficialHistorySeed(
    metadata: metadata,
    turns: const <OfficialHistoryTurn>[
      OfficialHistoryTurn(
        userMessageId: 'u1',
        assistantMessageId: 'a1',
        userSeq: 1,
        assistantSeq: 2,
        userText: '问题',
        assistantText: '回答',
      ),
    ],
  );
}

void main() {
  test('inspectSession sends identity/generations and decodes a full inspection', () async {
    final calls = <({String method, Map<String, Object?>? args})>[];
    final driver = OfficialSessionChannelDriver(
      invoke: (method, args) async {
        calls.add((method: method, args: args));
        return <String, Object?>{
          'exists': true,
          'persistedComplete': true,
          'attached': true,
          'workspaceReady': true,
          'listed': true,
          'followReady': true,
          'firstScreenReady': true,
          'eventCount': 12,
          'boundary': 12,
          'seedDigest': 'b' * 64,
          'reason': null,
        };
      },
    );
    final inspection = await driver.inspectSession(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 3,
      sessionGeneration: 2,
    );
    expect(calls.single.method, 'inspectSession');
    expect(calls.single.args, <String, Object?>{
      'account': 'owner-1',
      'sessionId': 'sess-1',
      'authGeneration': 3,
      'sessionGeneration': 2,
    });
    expect(inspection.exists, isTrue);
    expect(inspection.persistedComplete, isTrue);
    expect(inspection.fullyUsable, isTrue);
    expect(inspection.eventCount, 12);
    expect(inspection.boundary, 12);
    expect(inspection.seedDigest, 'b' * 64);
    expect(inspection.errorCode, isNull);
  });

  test('createSeededSession sends the validated seed JSON and metadata, decodes receipt', () async {
    final seed = _seed();
    final calls = <({String method, Map<String, Object?>? args})>[];
    final driver = OfficialSessionChannelDriver(
      invoke: (method, args) async {
        calls.add((method: method, args: args));
        return <String, Object?>{
          'accepted': true,
          'persisted': true,
          'eventCount': seed.events.length,
          'boundary': seed.boundary,
          'seedDigest': seed.digest,
          'reason': null,
        };
      },
    );
    final receipt = await driver.createSeededSession(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 3,
      sessionGeneration: 1,
      seed: seed,
    );
    final args = calls.single.args!;
    expect(calls.single.method, 'createSeededSession');
    expect(args['account'], 'owner-1');
    expect(args['sessionId'], 'sess-1');
    expect(args['authGeneration'], 3);
    expect(args['sessionGeneration'], 1);
    expect(args['seedDigest'], seed.digest);
    expect(args['eventCount'], seed.events.length);
    expect(args['boundary'], seed.boundary);
    expect(args['aiProfileId'], 'ai-profile-1');
    expect(args['aiAccountId'], 'ai-account-1');
    expect(args['importBatchId'], 'batch-1');
    final decoded = jsonDecode(args['seedJson']! as String) as Map<String, Object?>;
    expect(decoded['boundary'], seed.boundary);
    expect((decoded['events']! as List), hasLength(seed.events.length));
    expect(receipt.accepted, isTrue);
    expect(receipt.persisted, isTrue);
    expect(receipt.boundary, seed.boundary);
    expect(receipt.seedDigest, seed.digest);
    expect(receipt.errorCode, isNull);
  });

  test('attach, retire and append encode arguments and decode honest receipts', () async {
    final calls = <({String method, Map<String, Object?>? args})>[];
    final responses = <String, Object?>{
      'attachSession': <String, Object?>{
        'accepted': true,
        'workspaceReady': true,
        'listed': true,
        'followReady': true,
        'firstScreenReady': true,
      },
      'retireSession': <String, Object?>{'accepted': true},
      'appendSeededEvents': <String, Object?>{
        'accepted': false,
        'supported': false,
        'reason': 'runtime_unavailable',
      },
    };
    final driver = OfficialSessionChannelDriver(
      invoke: (method, args) async {
        calls.add((method: method, args: args));
        return responses[method];
      },
    );
    final attach = await driver.attachSession(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 3,
      sessionGeneration: 1,
      workspaceId: 'ws-1',
    );
    expect(attach.fullyReady, isTrue);
    expect(calls[0].args!['workspaceId'], 'ws-1');

    final retire = await driver.retireSession(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 3,
      sessionGeneration: 1,
      reason: 'revoked',
    );
    expect(retire.accepted, isTrue);
    expect(calls[1].args!['reason'], 'revoked');

    final append = await driver.appendSeededEvents(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 3,
      sessionGeneration: 1,
      expectedBoundary: 6,
      events: const <OfficialSeedEvent>[],
    );
    expect(append.accepted, isFalse);
    expect(append.supported, isFalse);
    expect(append.errorCode, OfficialSessionDriverReason.runtimeUnavailable);
    expect(calls[2].args!['expectedBoundary'], 6);
    expect(calls[2].args!['eventCount'], 0);
  });

  test('unknown reasons normalize and malformed/transport failures never fake success', () async {
    final unknown = OfficialSessionChannelDriver(
      invoke: (method, args) async => <String, Object?>{
        'accepted': false,
        'persisted': false,
        'reason': 'some_new_code',
      },
    );
    final created = await unknown.createSeededSession(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 1,
      sessionGeneration: 1,
      seed: _seed(),
    );
    expect(created.accepted, isFalse);
    expect(created.persisted, isFalse);
    expect(created.errorCode, OfficialSessionDriverReason.runtimeUnavailable);

    final stale = OfficialSessionChannelDriver(
      invoke: (method, args) async => <String, Object?>{
        'accepted': false,
        'persisted': false,
        'reason': 'stale_generation',
      },
    );
    final staleReceipt = await stale.createSeededSession(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 1,
      sessionGeneration: 1,
      seed: _seed(),
    );
    expect(staleReceipt.errorCode, OfficialSessionDriverReason.staleGeneration);

    final malformed = OfficialSessionChannelDriver(
      invoke: (method, args) async => <String, Object?>{'accepted': 'yes'},
    );
    final malformedReceipt = await malformed.createSeededSession(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 1,
      sessionGeneration: 1,
      seed: _seed(),
    );
    expect(malformedReceipt.accepted, isFalse);
    expect(malformedReceipt.errorCode, OfficialSessionDriverReason.runtimeUnavailable);

    final throwing = OfficialSessionChannelDriver(
      invoke: (method, args) async => throw StateError('channel down'),
    );
    final inspection = await throwing.inspectSession(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 1,
      sessionGeneration: 1,
    );
    expect(inspection.exists, isFalse);
    expect(inspection.errorCode, OfficialSessionDriverReason.runtimeUnavailable);
    final attach = await throwing.attachSession(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 1,
      sessionGeneration: 1,
    );
    expect(attach.fullyReady, isFalse);
    expect(attach.errorCode, OfficialSessionDriverReason.runtimeUnavailable);
    final retire = await throwing.retireSession(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 1,
      sessionGeneration: 1,
      reason: 'revoked',
    );
    expect(retire.accepted, isFalse);
    final append = await throwing.appendSeededEvents(
      account: 'owner-1',
      sessionId: 'sess-1',
      authGeneration: 1,
      sessionGeneration: 1,
      expectedBoundary: 0,
      events: const <OfficialSeedEvent>[],
    );
    expect(append.accepted, isFalse);
    expect(append.supported, isFalse);
  });
}
