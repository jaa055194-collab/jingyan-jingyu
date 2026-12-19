// R3/G3a local agent material: pure Dart tests for the persona whitelist
// projection, the offline profile archive, the binding ledger (dual-AI
// isolation, persona/authorization changes, revocation, generation reuse) and
// the request-time + memory-source snapshot.
//
// No Flutter binding, platform channel or network is used here.

import 'dart:convert';

import 'package:client_flutter/app/android_private_ai_route.dart'
    show privateAiPersonaPrompt;
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/request_time.dart';

const String _owner = 'owner-1';
const String _aiA = 'ai-account-a';
const String _aiB = 'ai-account-b';
const String _sentinel = 'PERSONA_BODY_SENTINEL_花括号{{name}}';

String _sha(String text) => sha256.convert(utf8.encode(text)).toString();

LocalPersonaSnapshot _persona({int version = 1, String? text}) =>
    LocalPersonaSnapshot.fromText(
      version: version,
      text: text ?? 'P0：名字={{name}}；口头禅=\$var\n$_sentinel',
    );

Map<String, Map<String, String>> _layers() => <String, Map<String, String>>{
  'p0': <String, String>{'称呼': '小鲸', '核心': '会记住 {{name}} 和 {json:1}'},
  'p1': <String, String>{'语气': '温和，句子短'},
  'p2': <String, String>{'情绪': '开心时用波浪号'},
};

PersonaCardV2 _v2Card() => PersonaCardV2(
  voice: PersonaVoiceV2(
    samples: [
      for (var i = 0; i < 5; i++)
        PersonaVoiceSample.fromJson(<String, Object?>{
          'user': '在吗 $i',
          'ai': '在的 $i',
        }),
    ],
    habits: ['句尾偶尔加“呀”'],
    avoid: ['绝不说“作为AI”'],
  ),
  life: PersonaLifeV2(
    routine: 'LIFE_ROUTINE_SENTINEL_早睡早起',
    places: ['LIFE_PLACE_SENTINEL_海边'],
  ),
  proactive: PersonaProactiveV2(
    closeness: 3,
    rememberWhen: ['PROACTIVE_SENTINEL_深夜'],
  ),
  reply: const PersonaReplyV2(policy: ReplyPolicy.judge, forceAfterSkips: true),
);

LocalAgentProfile _profile({
  String owner = _owner,
  String aiAccount = _aiA,
  String name = '小鲸',
  String? aiProfileId,
  LocalPersonaSnapshot? persona,
}) => LocalAgentProfile.local(
  ownerAccountId: owner,
  aiAccountId: aiAccount,
  aiDisplayName: name,
  persona: persona ?? _persona(),
  aiProfileId: aiProfileId,
);

LocalBindingEvidence _evidence(
  LocalAgentProfile profile,
  LocalAgentAuthorization auth,
) => LocalBindingEvidence.fromAuthorization(
  profile: profile,
  authorization: auth,
);

void main() {
  group('persona whitelist projection', () {
    test('legacy card keeps the exact three-line text with literal braces', () {
      final layers = _layers();
      final text = localAgentPersonaPrompt(layers, null);
      expect(
        text,
        'P0 核心：称呼=小鲸；核心=会记住 {{name}} 和 {json:1}\n'
        'P1 风格：语气=温和，句子短\n'
        'P2 情绪：情绪=开心时用波浪号',
      );
      // Literal: no template interpolation, no escaping or rewriting.
      expect(text, contains('{{name}}'));
      expect(text, contains('{json:1}'));
      // Same semantics as the Android direct-chat projection.
      expect(text, privateAiPersonaPrompt(layers, null));
    });

    test('v2 card keeps p0/p1/p2 + voice only, strips life/proactive and pins reply', () {
      final layers = _layers();
      final v2 = _v2Card();
      final text = localAgentPersonaPrompt(layers, v2);
      expect(text, privateAiPersonaPrompt(layers, v2));
      expect(text, contains('【说话习惯】'));
      expect(text, contains('句尾偶尔加“呀”'));
      expect(text, contains('【绝不要说的话】'));
      expect(text, contains('绝不说“作为AI”'));
      expect(text, contains('【示例对话】'));
      expect(text, contains('{{name}}'));
      // Whitelist: life/proactive are stripped, reply is pinned to always.
      expect(text, isNot(contains('LIFE_ROUTINE_SENTINEL')));
      expect(text, isNot(contains('LIFE_PLACE_SENTINEL')));
      expect(text, isNot(contains('PROACTIVE_SENTINEL')));
      expect(text, isNot(contains('自己判断')));
      expect(text, contains('回不回策略：每句都回'));
    });

    test('projectLocalPersona builds version + UTF-8 sha256 digest', () {
      final layers = _layers();
      final snapshot = projectLocalPersona(
        version: 7,
        layers: layers,
        v2: _v2Card(),
      );
      expect(snapshot.version, 7);
      expect(snapshot.digest, _sha(snapshot.text));
      expect(snapshot.text, localAgentPersonaPrompt(layers, _v2Card()));
      expect(snapshot.toString(), isNot(contains(_sentinel)));
      expect(snapshot.toString(), isNot(contains('小鲸')));
      expect(snapshot.toString(), contains('version: 7'));
    });

    test('missing p0/p1/p2 is rejected and never echoes text', () {
      expect(
        () => localAgentPersonaPrompt(<String, Map<String, String>>{
          'p0': <String, String>{'k': _sentinel},
        }, null),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('persona snapshot', () {
    test('round-trips and rejects tampered text or digest', () {
      final snapshot = _persona(version: 3);
      final json = snapshot.toJson();
      final restored = LocalPersonaSnapshot.fromJson(json);
      expect(restored, snapshot);
      expect(restored.text, snapshot.text);

      final tamperedText = <String, Object?>{
        ...json,
        'text': '${snapshot.text}改',
      };
      expect(
        () => LocalPersonaSnapshot.fromJson(tamperedText),
        throwsA(isA<FormatException>()),
      );
      final tamperedDigest = <String, Object?>{
        ...json,
        'digest': List.filled(64, '0').join(),
      };
      expect(
        () => LocalPersonaSnapshot.fromJson(tamperedDigest),
        throwsA(isA<FormatException>()),
      );
    });

    test('invalid version/text are rejected without echoing the body', () {
      expect(
        () => LocalPersonaSnapshot.fromText(version: 0, text: _sentinel),
        throwsA(isA<FormatException>()),
      );
      try {
        LocalPersonaSnapshot.fromText(version: 1, text: '   ');
        fail('expected FormatException');
      } on FormatException catch (error) {
        expect(error.message, isNot(contains(_sentinel)));
      }
    });
  });

  group('offline archive + profile', () {
    test('local profile gets a stable local id and round-trips through the store', () async {
      final persistence = InMemoryLocalAgentMaterialPersistence();
      final store = await LocalAgentMaterialStore.load(persistence);
      final profile = _profile();
      expect(profile.hasLocalProfileId, isTrue);
      expect(profile.aiProfileId, LocalAgentProfile.localProfileIdFor(_owner, _aiA));
      expect(
        LocalAgentProfile.localProfileIdFor(_owner, _aiA),
        LocalAgentProfile.localProfileIdFor(_owner, _aiA),
      );
      expect(
        LocalAgentProfile.localProfileIdFor('owner-2', _aiA),
        isNot(profile.aiProfileId),
      );
      expect(profile.presetId, localAgentPresetId);
      expect(store.upsertProfile(profile), isTrue);
      expect(store.upsertProfile(profile), isFalse);
      expect(store.profile(_owner, _aiA), profile);

      final auth = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        conversationId: 'conv-a',
      );
      expect(store.setAuthorization(auth), isTrue);
      expect(store.setAuthorization(auth), isFalse);

      final evidence = _evidence(profile, auth);
      final binding = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: profile,
        evidence: evidence,
      )!;
      expect(binding.authGeneration, 1);
      expect(binding.personaVersion, 1);
      expect(binding.bindingDigest, evidence.bindingDigest);
      expect(binding.isActive, isTrue);
      await store.flush();
      expect(persistence.writeCount, greaterThan(0));

      // Reload from the encrypted store: profile, authorization and the active
      // binding survive; the same evidence is idempotent (same generation).
      final reloaded = await LocalAgentMaterialStore.load(persistence);
      final again = reloaded.profile(_owner, _aiA)!;
      expect(again, profile);
      expect(again.persona.text, profile.persona.text);
      expect(reloaded.authorization(_owner, _aiA), auth);
      expect(reloaded.activeBinding(_owner, _aiA)!.authGeneration, 1);
      expect(reloaded.nextAuthGeneration, 2);
      final replayed = reloaded.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: again,
        evidence: _evidence(again, auth),
      )!;
      expect(replayed.authGeneration, 1);
      expect(reloaded.nextAuthGeneration, 2);
    });

    test('profile toString never contains persona text; strict JSON rejects bad shapes', () {
      final profile = _profile();
      expect(profile.toString(), isNot(contains(_sentinel)));
      expect(profile.toString(), contains(profile.persona.digest.substring(0, 12)));
      final json = profile.toJson();
      expect(json['presetId'], localAgentPresetId);
      final restored = LocalAgentProfile.fromJson(
        (jsonDecode(jsonEncode(json)) as Map).cast<String, Object?>(),
      );
      expect(restored, profile);

      expect(
        () => LocalAgentProfile.fromJson(<String, Object?>{
          ...json,
          'aiDisplayName': 7,
        }),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => LocalAgentProfile.fromJson(<String, Object?>{
          ...json,
          'presetId': 'other-preset',
        }),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => LocalAgentProfile.fromJson(<String, Object?>{
          ...json,
          'persona': <String, Object?>{
            'version': 1,
            'text': 3,
            'digest': _sha('x'),
          },
        }),
        throwsA(isA<FormatException>()),
      );
    });

    test('invalid archive JSON fails closed with a FormatException', () async {
      final persistence = InMemoryLocalAgentMaterialPersistence(
        <String, Object?>{'schema': 99},
      );
      expect(
        () => LocalAgentMaterialStore.load(persistence),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('dual-AI binding ledger', () {
    late InMemoryLocalAgentMaterialPersistence persistence;
    late LocalAgentMaterialStore store;

    setUp(() async {
      persistence = InMemoryLocalAgentMaterialPersistence();
      store = await LocalAgentMaterialStore.load(persistence);
    });

    test('A and B are both active, switching does not retire the other, idempotent retries keep the generation', () {
      final a = _profile(aiAccount: _aiA, name: '小鲸');
      final b = _profile(aiAccount: _aiB, name: '小汐');
      final authA = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        conversationId: 'conv-a',
      );
      final authB = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        conversationId: 'conv-b',
      );
      store
        ..upsertProfile(a)
        ..upsertProfile(b)
        ..setAuthorization(authA)
        ..setAuthorization(authB);

      LocalAgentBinding bind(LocalAgentProfile p, LocalAgentAuthorization auth) =>
          store.syncBinding(
            ownerAccountId: _owner,
            aiAccountId: p.aiAccountId,
            profile: p,
            evidence: _evidence(p, auth),
          )!;

      final aGen1 = bind(a, authA);
      final bGen1 = bind(b, authB);
      expect(aGen1.authGeneration, 1);
      expect(bGen1.authGeneration, 2);
      expect(store.activeBinding(_owner, _aiA)!.authGeneration, 1);
      expect(store.activeBinding(_owner, _aiB)!.authGeneration, 2);
      expect(store.activeBindingsForOwner(_owner), hasLength(2));

      // Re-selecting A does not touch B and is idempotent.
      final aAgain = bind(a, authA);
      expect(aAgain.authGeneration, 1);
      expect(store.activeBinding(_owner, _aiB)!.authGeneration, 2);
      expect(store.nextAuthGeneration, 3);

      // Re-selecting B is still generation 2.
      final bAgain = bind(b, authB);
      expect(bAgain.authGeneration, 2);
      expect(store.activeBinding(_owner, _aiA)!.authGeneration, 1);
    });

    test('A persona change retires only A and allocates a new A generation; B stays active', () {
      final a1 = _profile(aiAccount: _aiA, name: '小鲸');
      final b = _profile(aiAccount: _aiB, name: '小汐');
      final authA = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        conversationId: 'conv-a',
      );
      final authB = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        conversationId: 'conv-b',
      );
      store
        ..upsertProfile(a1)
        ..upsertProfile(b)
        ..setAuthorization(authA)
        ..setAuthorization(authB);
      final aGen1 = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: a1,
        evidence: _evidence(a1, authA),
      )!;
      final bGen2 = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        profile: b,
        evidence: _evidence(b, authB),
      )!;
      expect(aGen1.authGeneration, 1);
      expect(bGen2.authGeneration, 2);

      // The user edits A's persona offline.
      final a2 = a1.copyWith(
        persona: _persona(version: 2, text: 'P0：新版人格 {{b}}'),
      );
      expect(store.upsertProfile(a2), isTrue);
      // The old A binding is retired immediately; B is untouched.
      expect(store.activeBinding(_owner, _aiA), isNull);
      expect(store.bindingForGeneration(1)!.state, LocalAgentBindingState.retired);
      expect(store.bindingForGeneration(1)!.retiredReason, LocalAgentRetireReason.evidenceChanged);
      expect(store.activeBinding(_owner, _aiB)!.authGeneration, 2);

      final aGen3 = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: a2,
        evidence: _evidence(a2, authA),
      )!;
      expect(aGen3.authGeneration, 3);
      expect(aGen3.personaVersion, 2);
      expect(aGen3.personaDigest, a2.persona.digest);
      expect(store.activeBinding(_owner, _aiB)!.authGeneration, 2);
      // Old A generation is not current anymore and is never reused.
      expect(store.bindingForGeneration(1)!.isActive, isFalse);
      expect(store.activeBinding(_owner, _aiA)!.authGeneration, 3);
      expect(aGen3.bindingDigest, isNot(aGen1.bindingDigest));
    });

    test('grant revocation retires only the revoked AI; re-grant allocates a fresh generation', () {
      final a = _profile(aiAccount: _aiA);
      final b = _profile(aiAccount: _aiB);
      final authA = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        conversationId: 'conv-a',
      );
      final authB = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        conversationId: 'conv-b',
      );
      store
        ..upsertProfile(a)
        ..upsertProfile(b)
        ..setAuthorization(authA)
        ..setAuthorization(authB);
      final aGen1 = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: a,
        evidence: _evidence(a, authA),
      )!;
      final bGen2 = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        profile: b,
        evidence: _evidence(b, authB),
      )!;
      expect([aGen1.authGeneration, bGen2.authGeneration], [1, 2]);

      // Revoke A (grant disabled, revision bumped).
      final revokedA = authA.copyWith(grantEnabled: false, grantRevision: 2);
      expect(store.setAuthorization(revokedA), isTrue);
      expect(store.bindingForGeneration(1)!.state, LocalAgentBindingState.revoked);
      expect(store.bindingForGeneration(1)!.retiredReason, LocalAgentRetireReason.revoked);
      expect(store.activeBinding(_owner, _aiA), isNull);
      expect(store.activeBinding(_owner, _aiB)!.authGeneration, 2);

      // Syncing A with no authorization returns null and keeps B.
      final none = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: a,
        evidence: null,
        reason: LocalAgentRetireReason.revoked,
      );
      expect(none, isNull);
      expect(store.activeBinding(_owner, _aiB)!.authGeneration, 2);

      // Re-grant: new revision → new generation, never the old number.
      final regrantA = revokedA.copyWith(grantEnabled: true, grantRevision: 3);
      store.setAuthorization(regrantA);
      final aGen3 = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: a,
        evidence: _evidence(a, regrantA),
      )!;
      expect(aGen3.authGeneration, 3);
      expect(aGen3.authGeneration, isNot(1));
      expect(store.bindingForGeneration(1)!.isActive, isFalse);
      expect(store.activeBinding(_owner, _aiB)!.authGeneration, 2);
    });

    test('owner switch/logout retires every binding of that owner; other owners are isolated; generations never repeat', () async {
      final a = _profile(aiAccount: _aiA);
      final b = _profile(aiAccount: _aiB);
      final authA = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        conversationId: 'conv-a',
      );
      final authB = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        conversationId: 'conv-b',
      );
      store
        ..upsertProfile(a)
        ..upsertProfile(b)
        ..setAuthorization(authA)
        ..setAuthorization(authB);
      store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: a,
        evidence: _evidence(a, authA),
      );
      store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        profile: b,
        evidence: _evidence(b, authB),
      );

      // Another owner binds concurrently; A/B stay active.
      final c = _profile(owner: 'owner-2', aiAccount: 'ai-account-c');
      final authC = LocalAgentAuthorization.local(
        ownerAccountId: 'owner-2',
        aiAccountId: 'ai-account-c',
        conversationId: 'conv-c',
      );
      store
        ..upsertProfile(c)
        ..setAuthorization(authC);
      final cGen = store.syncBinding(
        ownerAccountId: 'owner-2',
        aiAccountId: 'ai-account-c',
        profile: c,
        evidence: _evidence(c, authC),
      )!;
      expect(cGen.authGeneration, 3);
      expect(store.activeBindingsForOwner(_owner), hasLength(2));

      // Logout / account switch: only the old owner's bindings are retired.
      final retired = store.retireOwner(
        _owner,
        reason: LocalAgentRetireReason.ownerChanged,
        nowMs: 1000,
      );
      expect(retired, 2);
      expect(store.activeBindingsForOwner(_owner), isEmpty);
      expect(store.bindingForGeneration(1)!.state, LocalAgentBindingState.retired);
      expect(store.bindingForGeneration(2)!.state, LocalAgentBindingState.retired);
      expect(store.bindingForGeneration(1)!.retiredAtMs, 1000);
      expect(store.activeBinding('owner-2', 'ai-account-c')!.authGeneration, 3);

      // Coming back needs a new generation; generations are not reused.
      final aAgain = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: a,
        evidence: _evidence(a, authA),
      )!;
      expect(aAgain.authGeneration, 4);

      // Reload: the counter continues beyond the highest persisted generation.
      await store.flush();
      final reloaded = await LocalAgentMaterialStore.load(persistence);
      expect(reloaded.nextAuthGeneration, 5);
      expect(reloaded.activeBinding(_owner, _aiA)!.authGeneration, 4);
      expect(reloaded.activeBinding('owner-2', 'ai-account-c')!.authGeneration, 3);
      final next = reloaded.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        profile: b,
        evidence: _evidence(b, authB),
      )!;
      expect(next.authGeneration, 5);
    });

    test('bindingDigest covers evidence fields only (not authGeneration/display name/runtime)', () {
      final a = _profile(aiAccount: _aiA, name: '小鲸');
      final auth = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        conversationId: 'conv-a',
        grantRevision: 2,
        recallEnabled: false,
        recallRevision: 0,
        agentPolicyRevision: 1,
      );
      final evidence = _evidence(a, auth);
      expect(evidence.bindingDigest, hasLength(64));
      expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(evidence.bindingDigest), isTrue);

      // Deterministic, same fields → same digest.
      final same = _evidence(a, auth);
      expect(same.bindingDigest, evidence.bindingDigest);

      // Not part of the digest: display name and generation.
      final renamed = _profile(aiAccount: _aiA, name: '另一个名字');
      expect(renamed.identityDigest, a.identityDigest);
      expect(_evidence(renamed, auth).bindingDigest, evidence.bindingDigest);
      final b1 = LocalAgentBinding.active(authGeneration: 1, evidence: evidence);
      final b2 = LocalAgentBinding.active(authGeneration: 2, evidence: evidence);
      expect(b1.bindingDigest, b2.bindingDigest);
      expect(b1.authGeneration, isNot(b2.authGeneration));

      // Every evidence field changes the digest.
      final variants = <LocalBindingEvidence>[
        LocalBindingEvidence.fromAuthorization(
          profile: a,
          authorization: auth.copyWith(conversationId: 'conv-other'),
        ),
        LocalBindingEvidence.fromAuthorization(
          profile: a,
          authorization: auth.copyWith(grantRevision: 3),
        ),
        LocalBindingEvidence.fromAuthorization(
          profile: a,
          authorization: auth.copyWith(recallEnabled: true, recallRevision: 0),
        ),
        LocalBindingEvidence.fromAuthorization(
          profile: a,
          authorization: auth.copyWith(recallRevision: 5),
        ),
        LocalBindingEvidence.fromAuthorization(
          profile: a,
          authorization: auth.copyWith(agentPolicyRevision: 2),
        ),
        LocalBindingEvidence.fromAuthorization(
          profile: a.copyWith(aiProfileId: 'profile-host-a'),
          authorization: auth,
        ),
        LocalBindingEvidence.fromAuthorization(
          profile: a.copyWith(persona: _persona(version: 2)),
          authorization: auth,
        ),
        LocalBindingEvidence.fromAuthorization(
          profile: _profile(aiAccount: _aiB),
          authorization: LocalAgentAuthorization.local(
            ownerAccountId: _owner,
            aiAccountId: _aiB,
            conversationId: 'conv-a',
            grantRevision: 2,
            agentPolicyRevision: 1,
          ),
        ),
      ];
      for (final variant in variants) {
        expect(variant.bindingDigest, isNot(evidence.bindingDigest));
      }

      // JSON round-trip verifies the digest; tampering is rejected.
      final json = evidence.toJson();
      final restored = LocalBindingEvidence.fromJson(
        (jsonDecode(jsonEncode(json)) as Map).cast<String, Object?>(),
      );
      expect(restored.bindingDigest, evidence.bindingDigest);
      expect(
        () => LocalBindingEvidence.fromJson(<String, Object?>{
          ...json,
          'grantRevision': 9,
        }),
        throwsA(isA<FormatException>()),
      );
      expect(evidence.toString(), isNot(contains(_sentinel)));
    });

    test('tampered/stale active bindings are retired on load (fail closed)', () async {
      final a = _profile(aiAccount: _aiA);
      final auth = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        conversationId: 'conv-a',
      );
      store
        ..upsertProfile(a)
        ..setAuthorization(auth);
      final binding = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: a,
        evidence: _evidence(a, auth),
      )!;
      expect(binding.authGeneration, 1);
      await store.flush();

      // Simulate an archive where the authorization was revoked but the
      // binding row still claims active (crash between the two writes).
      final raw =
          (jsonDecode(jsonEncode(persistence.stored!)) as Map)
              .cast<String, Object?>();
      final authorizations =
          (raw['authorizations'] as List).cast<Map>().toList();
      authorizations.first['grantEnabled'] = false;
      raw['authorizations'] = authorizations;
      await persistence.write(raw);

      final reloaded = await LocalAgentMaterialStore.load(persistence);
      expect(reloaded.activeBinding(_owner, _aiA), isNull);
      expect(
        reloaded.bindingForGeneration(1)!.state,
        LocalAgentBindingState.revoked,
      );
      await reloaded.flush();
      expect(reloaded.nextAuthGeneration, 2);
    });
  });

  group('request time + memory source', () {
    late InMemoryLocalAgentMaterialPersistence persistence;
    late LocalAgentMaterialStore store;
    late FakeClock clock;
    late RequestTimeClock timeClock;

    setUp(() async {
      persistence = InMemoryLocalAgentMaterialPersistence();
      store = await LocalAgentMaterialStore.load(persistence);
      clock = FakeClock(DateTime.utc(2026, 12, 18, 0, 30));
      timeClock = RequestTimeClock(clock: clock);
    });

    LocalAgentBinding bind({
      String aiAccount = _aiA,
      String? conversationId = 'conv-a',
      bool recallEnabled = false,
      int recallRevision = 0,
      LocalAgentProfile? profile,
    }) {
      final p = profile ?? _profile(aiAccount: aiAccount);
      final auth = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: aiAccount,
        conversationId: conversationId,
        recallEnabled: recallEnabled,
        recallRevision: recallRevision,
      );
      store
        ..upsertProfile(p)
        ..setAuthorization(auth);
      return store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: aiAccount,
        profile: p,
        evidence: _evidence(p, auth),
      )!;
    }

    test('missing zone/offset stays unknown: no device time zone, no guessed location', () {
      final profile = _profile();
      final binding = bind(profile: profile);
      final snapshot = captureLocalAgentRequestSnapshot(
        profile: profile,
        binding: binding,
        clock: timeClock,
        requestId: 'req-1',
      );
      expect(snapshot.scope, 'conv-a');
      expect(snapshot.time.scope, 'conv-a');
      expect(snapshot.time.requestId, 'req-1');
      expect(snapshot.time.fixedAtMs, DateTime.utc(2026, 12, 18, 0, 30).millisecondsSinceEpoch);
      expect(snapshot.time.ianaZone, isNull);
      expect(snapshot.time.utcOffsetMinutes, isNull);
      expect(snapshot.time.localDate, isNull);
      expect(snapshot.time.localTime, isNull);
      expect(snapshot.time.weekday, isNull);
      expect(snapshot.time.timeZoneEvidence, TimeZoneEvidence.unknown);
      expect(snapshot.time.authorizationVersion, binding.authGeneration);
      expect(snapshot.time.authorizationSource, 'local_agent_binding');
      expect(LocalAgentRequestSnapshot.channel, RequestChannel.agent);
      final tail = snapshot.timeTail();
      expect(tail, startsWith('【当前时间与授权证据｜入口：Agent】'));
      expect(tail, contains('当前本地时间：未知'));
      expect(tail, contains('时区：未知'));
      expect(tail, contains('地点：未知'));
      // No wall-clock/local-zone fallback anywhere.
      expect(tail, isNot(contains('+08')));
      expect(tail, contains('授权版本：local_agent_binding revision=1'));
    });

    test(
      'explicit offset wins; IANA-only derives local time from the pinned tzdb; unknown stays unknown',
      () {
        final profile = _profile();
        final binding = bind(profile: profile);
        final offsetOnly = captureLocalAgentRequestSnapshot(
          profile: profile,
          binding: binding,
          clock: timeClock,
          requestId: 'req-offset',
          utcOffsetMinutes: 480,
        );
        expect(offsetOnly.time.localDate, '2026-12-18');
        expect(offsetOnly.time.localTime, '08:30');
        expect(offsetOnly.time.weekday, 5);
        expect(
          offsetOnly.time.timeZoneEvidence,
          TimeZoneEvidence.legacyOffsetOnly,
        );
        expect(offsetOnly.time.utcOffsetMinutes, 480);

        // R3/T3: an IANA-only snapshot resolves its offset and local time
        // from the pinned tzdb (Asia/Shanghai, 2026-12-18T00:30Z → 08:30).
        // The evidence stays `ianaOnly`: the offset was derived from zone
        // rules, not reported by the caller.
        final ianaOnly = captureLocalAgentRequestSnapshot(
          profile: profile,
          binding: binding,
          clock: timeClock,
          requestId: 'req-iana',
          ianaZone: 'Asia/Shanghai',
        );
        expect(ianaOnly.time.ianaZone, 'Asia/Shanghai');
        expect(ianaOnly.time.localDate, '2026-12-18');
        expect(ianaOnly.time.localTime, '08:30');
        expect(ianaOnly.time.weekday, 5);
        expect(ianaOnly.time.utcOffsetMinutes, 480);
        expect(ianaOnly.time.timeZoneEvidence, TimeZoneEvidence.ianaOnly);

        // A structurally valid IANA id outside the pinned database stays
        // explicitly unknown: no offset, no local time, nothing guessed.
        final unknownIana = captureLocalAgentRequestSnapshot(
          profile: profile,
          binding: binding,
          clock: timeClock,
          requestId: 'req-iana-unknown',
          ianaZone: 'Mars/Phobos',
        );
        expect(unknownIana.time.ianaZone, 'Mars/Phobos');
        expect(unknownIana.time.localDate, isNull);
        expect(unknownIana.time.localTime, isNull);
        expect(unknownIana.time.utcOffsetMinutes, isNull);
        expect(unknownIana.time.timeZoneEvidence, TimeZoneEvidence.ianaOnly);
        expect(
          unknownIana.timeTail(),
          contains('时区：Mars/Phobos（IANA；当前偏移未知）'),
        );
        expect(
          unknownIana.timeTail(),
          contains('当前本地时间：未知（IANA 时区规则未覆盖，不推断）'),
        );

        // An explicit offset still wins when both are supplied (T1 compat).
        final both = captureLocalAgentRequestSnapshot(
          profile: profile,
          binding: binding,
          clock: timeClock,
          requestId: 'req-both',
          ianaZone: 'Asia/Shanghai',
          utcOffsetMinutes: 480,
        );
        expect(both.time.localDate, '2026-12-18');
        expect(both.time.timeZoneEvidence, TimeZoneEvidence.explicitIana);

        // Explicit location is only what the caller supplied; the snapshot
        // itself never carries or infers one.
        expect(binding.toString(), isNot(contains('上海')));
      },
    );

    test('(scope, requestId) is idempotent: retries reuse the snapshot, new requests move on', () {
      final profile = _profile();
      final binding = bind(profile: profile);
      final first = captureLocalAgentRequestSnapshot(
        profile: profile,
        binding: binding,
        clock: timeClock,
        requestId: 'retry-1',
      );
      clock.advance(const Duration(minutes: 5));
      final retry = captureLocalAgentRequestSnapshot(
        profile: profile,
        binding: binding,
        clock: timeClock,
        requestId: 'retry-1',
      );
      expect(retry.time.snapshotId, first.time.snapshotId);
      expect(retry.time.fixedAtMs, first.time.fixedAtMs);
      expect(retry.time.localDate, first.time.localDate);

      final next = captureLocalAgentRequestSnapshot(
        profile: profile,
        binding: binding,
        clock: timeClock,
        requestId: 'request-2',
      );
      expect(next.time.snapshotId, isNot(first.time.snapshotId));
      expect(next.time.fixedAtMs, greaterThan(first.time.fixedAtMs));
      // Same instant is still fixed; no re-read of the wall clock.
      expect(next.time.fixedAtMs, first.time.fixedAtMs + 5 * 60 * 1000);
    });

    test('scope falls back to dsh:<aiProfileId> without a canonical conversation', () {
      final profile = _profile(aiProfileId: 'profile-a');
      final auth = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
      );
      store
        ..upsertProfile(profile)
        ..setAuthorization(auth);
      final binding = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: profile,
        evidence: _evidence(profile, auth),
      )!;
      final snapshot = captureLocalAgentRequestSnapshot(
        profile: profile,
        binding: binding,
        clock: timeClock,
        requestId: 'req-dsh',
      );
      expect(snapshot.scope, 'dsh:profile-a');
      expect(snapshot.time.scope, 'dsh:profile-a');
    });

    test('memory source labels none vs ownerRecallAuthorized; unauthorized never claims memory', () {
      final profileA = _profile(aiAccount: _aiA);
      final noRecall = bind(profile: profileA, conversationId: 'conv-a');
      final noneSnapshot = captureLocalAgentRequestSnapshot(
        profile: profileA,
        binding: noRecall,
        clock: timeClock,
        requestId: 'mem-none',
      );
      expect(noneSnapshot.memorySource.kind, LocalMemorySourceKind.none);
      expect(noneSnapshot.memorySource.hasAuthorizedRecall, isFalse);
      expect(noneSnapshot.toJson()['memorySource'], <String, Object?>{'kind': 'none'});

      final profileB = _profile(aiAccount: _aiB);
      final withRecall = bind(
        profile: profileB,
        aiAccount: _aiB,
        conversationId: 'conv-b',
        recallEnabled: true,
        recallRevision: 4,
      );
      final recallSnapshot = captureLocalAgentRequestSnapshot(
        profile: profileB,
        binding: withRecall,
        clock: timeClock,
        requestId: 'mem-recall',
      );
      expect(
        recallSnapshot.memorySource.kind,
        LocalMemorySourceKind.ownerRecallAuthorized,
      );
      expect(recallSnapshot.memorySource.recallEnabled, isTrue);
      expect(recallSnapshot.memorySource.recallRevision, 4);
      expect(recallSnapshot.toJson()['memorySource'], <String, Object?>{
        'kind': 'ownerRecallAuthorized',
        'recallEnabled': true,
        'recallRevision': 4,
      });
      // The snapshot only labels the authorization; no recall body is read.
      expect(
        (recallSnapshot.toJson()['memorySource'] as Map).containsKey('messages'),
        isFalse,
      );
    });

    test('evidence-safe snapshot JSON/toString never include persona text; retired bindings cannot capture', () {
      final profile = _profile();
      final binding = bind(profile: profile);
      final snapshot = captureLocalAgentRequestSnapshot(
        profile: profile,
        binding: binding,
        clock: timeClock,
        requestId: 'safe-1',
      );
      final json = jsonEncode(snapshot.toJson());
      expect(json, isNot(contains(_sentinel)));
      expect(json, isNot(contains('名字=小鲸')));
      expect(json, contains(profile.persona.digest));
      expect(snapshot.toJson()['aiDisplayName'], '小鲸');
      expect(json, contains('local_agent_binding'));
      expect(json, contains('"channel":"agent"'));
      expect(snapshot.toString(), isNot(contains(_sentinel)));
      expect(snapshot.toJson()['personaVersion'], 1);

      // A retired binding cannot produce a request snapshot.
      final retired = store.retireActive(
        _owner,
        _aiA,
        reason: LocalAgentRetireReason.revoked,
      );
      expect(retired, isTrue);
      expect(
        () => captureLocalAgentRequestSnapshot(
          profile: profile,
          binding: store.bindingForGeneration(binding.authGeneration)!,
          clock: timeClock,
          requestId: 'retired-1',
        ),
        throwsStateError,
      );
    });

    test('a new generation uses a new authorization version; same requestId keeps the old snapshot', () {
      final profile = _profile();
      final auth = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        conversationId: 'conv-a',
      );
      store
        ..upsertProfile(profile)
        ..setAuthorization(auth);
      final gen1 = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: profile,
        evidence: _evidence(profile, auth),
      )!;
      final r1 = captureLocalAgentRequestSnapshot(
        profile: profile,
        binding: gen1,
        clock: timeClock,
        requestId: 'same-request',
      );
      expect(r1.authGeneration, 1);

      final auth2 = auth.copyWith(grantRevision: 2);
      store.setAuthorization(auth2);
      final gen2 = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: profile,
        evidence: _evidence(profile, auth2),
      )!;
      expect(gen2.authGeneration, 2);
      // Retry of the very same request id keeps the original snapshot (and its
      // authorization version); a new request captures the new generation.
      final retry = captureLocalAgentRequestSnapshot(
        profile: profile,
        binding: gen2,
        clock: timeClock,
        requestId: 'same-request',
      );
      expect(retry.time.snapshotId, r1.time.snapshotId);
      expect(retry.time.authorizationVersion, 1);
      final r2 = captureLocalAgentRequestSnapshot(
        profile: profile,
        binding: gen2,
        clock: timeClock,
        requestId: 'next-request',
      );
      expect(r2.time.authorizationVersion, 2);
      expect(r2.binding.authGeneration, 2);
    });
  });
}
