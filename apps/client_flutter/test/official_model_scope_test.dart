// R3/G3c model scope in the G3a local ledger: canonical model authorization
// digest in binding evidence, authGeneration bump on authorization-scope
// change, stable authGeneration on selected-route change, legacy archive
// compatibility and wire modelScope compatibility.
import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_agent_material_sync.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_model.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/request_time.dart';

const _owner = 'owner-1';
const _ai = 'ai-1';

AgentModelCapabilities _localCaps() => AgentModelCapabilities(
  text: true,
  streaming: true,
  toolCalls: true,
  contextTokens: 2048,
  maxOutputTokens: 512,
  template: AgentModelCapabilities.qwenToolTemplate,
);

AgentModelCapabilities _onlineCaps() => AgentModelCapabilities(
  text: true,
  streaming: true,
  toolCalls: true,
  contextTokens: 128000,
  maxOutputTokens: 4096,
  template: AgentModelCapabilities.openAiTemplate,
);

AgentModelRoute _localRoute({int revision = 1}) => AgentModelRoute.local(
  modelId: 'qwen2.5-0.5b-q4km',
  modelRevision: revision,
  capabilities: _localCaps(),
);

AgentModelRoute _byokRoute({int revision = 1}) => AgentModelRoute.byok(
  providerId: 'openai-main',
  modelId: 'gpt-4o-mini',
  modelRevision: revision,
  capabilities: _onlineCaps(),
  credentialRef: 'provider-config:openai-main',
);

LocalAgentProfile _profile({LocalModelScope? scope, String name = '小鲸'}) =>
    LocalAgentProfile.local(
      ownerAccountId: _owner,
      aiAccountId: _ai,
      aiDisplayName: name,
      persona: LocalPersonaSnapshot.fromText(version: 1, text: 'P0：测试人格'),
      modelScope: scope,
    );

LocalAgentAuthorization _auth() => LocalAgentAuthorization.local(
  ownerAccountId: _owner,
  aiAccountId: _ai,
  conversationId: 'conv-1',
  grantEnabled: true,
  grantRevision: 1,
);

String _canonical(Object? value) {
  Object? normalize(Object? item) {
    if (item is Map) {
      final keys = item.keys.map((key) => key.toString()).toList()..sort();
      return <String, Object?>{
        for (final key in keys) key: normalize(item[key]),
      };
    }
    if (item is List) return item.map(normalize).toList(growable: false);
    return item;
  }

  return jsonEncode(normalize(value));
}

String _legacyDigest(LocalBindingEvidence evidence) => sha256
    .convert(
      utf8.encode(
        _canonical(<String, Object?>{
          'ownerAccountId': evidence.ownerAccountId,
          'aiProfileId': evidence.aiProfileId,
          'aiAccountId': evidence.aiAccountId,
          'conversationId': evidence.conversationId,
          'grantEnabled': evidence.grantEnabled,
          'grantRevision': evidence.grantRevision,
          'personaVersion': evidence.personaVersion,
          'personaDigest': evidence.personaDigest,
          'recallEnabled': evidence.recallEnabled,
          'recallRevision': evidence.recallRevision,
          'agentPolicyRevision': evidence.agentPolicyRevision,
        }),
      ),
    )
    .toString();

void main() {
  group('LocalModelScope selected route', () {
    test('round-trips selected route and validates values', () {
      final scope = LocalModelScope(
        providers: const <String>['local', 'openai-main'],
        models: const <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
        selected: _byokRoute(),
      );
      final restored = LocalModelScope.fromJson(
        (jsonDecode(jsonEncode(scope.toJson())) as Map).cast<String, Object?>(),
      );
      expect(restored, scope);
      expect(restored.selected, _byokRoute());
      expect(scope.toJson()['restricted'], isTrue);
      expect(scope.toJson().containsKey('selected'), isTrue);

      final withoutSelected = LocalModelScope(
        providers: const <String>['local'],
        models: const <String>['qwen2.5-0.5b-q4km'],
      );
      expect(withoutSelected.toJson().containsKey('selected'), isFalse);
      expect(
        LocalModelScope.fromJson(withoutSelected.toJson()),
        withoutSelected,
      );

      expect(
        () => LocalModelScope(
          providers: const <String>[],
          models: const <String>[],
          restricted: false,
        ),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => LocalModelScope.fromJson(<String, Object?>{
          'providers': <Object?>['local'],
          'models': <Object?>['qwen2.5-0.5b-q4km'],
          'restricted': true,
          'selected': <String, Object?>{'backend': 'local'},
        }),
        throwsA(isA<FormatException>()),
      );
    });

    test('copyWith keeps or clears the selected route', () {
      final scope = LocalModelScope(
        providers: const <String>['local'],
        models: const <String>['qwen2.5-0.5b-q4km'],
        selected: _localRoute(),
      );
      expect(scope.copyWith(selected: _byokRoute()).selected, _byokRoute());
      expect(scope.copyWith(clearSelected: true).selected, isNull);
      expect(
        scope
            .copyWith(selected: _localRoute(revision: 2))
            .selected
            ?.modelRevision,
        2,
      );
    });
  });

  group('binding evidence model authorization digest', () {
    test('authorization pairs change the digest; selected route does not', () {
      final profile = _profile();
      final auth = _auth();
      final empty = LocalBindingEvidence.fromAuthorization(
        profile: profile,
        authorization: auth,
      );
      final localOnly = LocalBindingEvidence.fromAuthorization(
        profile: profile.copyWith(
          modelScope: LocalModelScope(
            providers: const <String>['local'],
            models: const <String>['qwen2.5-0.5b-q4km'],
          ),
        ),
        authorization: auth,
      );
      expect(empty.modelAuthorizationDigest, hasLength(64));
      expect(localOnly.modelAuthorizationDigest, hasLength(64));
      expect(localOnly.bindingDigest, isNot(empty.bindingDigest));

      final withBoth = LocalBindingEvidence.fromAuthorization(
        profile: profile.copyWith(
          modelScope: LocalModelScope(
            providers: const <String>['local', 'openai-main'],
            models: const <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
          ),
        ),
        authorization: auth,
      );
      final samePairsSelected = LocalBindingEvidence.fromAuthorization(
        profile: profile.copyWith(
          modelScope: LocalModelScope(
            providers: const <String>['openai-main', 'local', 'local'],
            models: const <String>[
              'gpt-4o-mini',
              'qwen2.5-0.5b-q4km',
              'qwen2.5-0.5b-q4km',
            ],
            selected: _byokRoute(),
          ),
        ),
        authorization: auth,
      );
      expect(
        samePairsSelected.modelAuthorizationDigest,
        withBoth.modelAuthorizationDigest,
      );
      expect(samePairsSelected.bindingDigest, withBoth.bindingDigest);

      // Cross-product is not an authorization: same lists, different pairing.
      final swapped = LocalBindingEvidence.fromAuthorization(
        profile: profile.copyWith(
          modelScope: LocalModelScope(
            providers: const <String>['local', 'openai-main'],
            models: const <String>['gpt-4o-mini', 'qwen2.5-0.5b-q4km'],
          ),
        ),
        authorization: auth,
      );
      expect(
        swapped.modelAuthorizationDigest,
        isNot(withBoth.modelAuthorizationDigest),
      );

      // JSON round-trip verifies the digest and persists the model field.
      final json = withBoth.toJson();
      expect(
        json['modelAuthorizationDigest'],
        withBoth.modelAuthorizationDigest,
      );
      final restored = LocalBindingEvidence.fromJson(
        (jsonDecode(jsonEncode(json)) as Map).cast<String, Object?>(),
      );
      expect(restored.bindingDigest, withBoth.bindingDigest);
      expect(
        restored.modelAuthorizationDigest,
        withBoth.modelAuthorizationDigest,
      );

      // Tampering the authorization digest is rejected.
      expect(
        () => LocalBindingEvidence.fromJson(<String, Object?>{
          ...json,
          'modelAuthorizationDigest': '0' * 64,
        }),
        throwsA(isA<FormatException>()),
      );
    });

    test('legacy archive without modelAuthorizationDigest loads and is re-bound safely', () async {
      final auth = _auth();
      final profile = _profile(
        scope: LocalModelScope(
          providers: const <String>['local'],
          models: const <String>['qwen2.5-0.5b-q4km'],
        ),
      );
      final current = LocalBindingEvidence.fromAuthorization(
        profile: profile,
        authorization: auth,
      );
      final legacyDigest = _legacyDigest(current);
      expect(legacyDigest, isNot(current.bindingDigest));

      // A pre-G3c persisted evidence JSON (no modelAuthorizationDigest field).
      final legacyJson = <String, Object?>{
        ...current.toJson(),
        'bindingDigest': legacyDigest,
      }..remove('modelAuthorizationDigest');
      final legacy = LocalBindingEvidence.fromJson(legacyJson);
      expect(legacy.bindingDigest, legacyDigest);
      // A pre-G3c archive had no model authorization evidence; it loads as the
      // empty (pending) scope digest and can never pass as the current
      // scoped evidence.
      expect(
        legacy.modelAuthorizationDigest,
        agentModelAuthorizationDigest(const AgentModelScope()),
      );
      expect(
        legacy.modelAuthorizationDigest,
        isNot(current.modelAuthorizationDigest),
      );
      // toJson preserves the legacy shape (no new field) so a round-trip keeps
      // the stored legacy digest verifiable.
      expect(legacy.toJson().containsKey('modelAuthorizationDigest'), isFalse);
      final again = LocalBindingEvidence.fromJson(legacy.toJson());
      expect(again.bindingDigest, legacyDigest);

      // Build a persisted pre-G3c archive with an active binding using the
      // legacy evidence shape.
      final persistence = InMemoryLocalAgentMaterialPersistence();
      final store = await LocalAgentMaterialStore.load(persistence);
      store.upsertProfile(profile, nowMs: 1000);
      store.setAuthorization(auth, nowMs: 1000);
      final binding = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        profile: profile,
        evidence: current,
        nowMs: 1000,
      )!;
      expect(binding.authGeneration, 1);
      await store.flush();
      final stored = jsonDecode(jsonEncode(persistence.stored)) as Map;
      final storedBindings = stored['bindings'] as List<Object?>;
      final storedBinding = (storedBindings.single as Map)
          .cast<String, Object?>();
      final storedEvidence = (storedBinding['evidence'] as Map)
          .cast<String, Object?>();
      storedEvidence.remove('modelAuthorizationDigest');
      storedEvidence['bindingDigest'] = legacyDigest;
      storedBinding['bindingDigest'] = legacyDigest;

      final upgraded = await LocalAgentMaterialStore.load(
        InMemoryLocalAgentMaterialPersistence(stored.cast<String, Object?>()),
      );
      // The legacy evidence no longer matches the current profile scope
      // evidence: the old binding is retired, never silently kept active.
      expect(upgraded.activeBinding(_owner, _ai), isNull);
      final histories = upgraded.bindingsFor(_owner, _ai);
      expect(histories.last.state, LocalAgentBindingState.retired);
      expect(
        histories.last.retiredReason,
        LocalAgentRetireReason.evidenceChanged,
      );

      final rebound = upgraded.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        profile: upgraded.profile(_owner, _ai)!,
        evidence: LocalBindingEvidence.fromAuthorization(
          profile: upgraded.profile(_owner, _ai)!,
          authorization: upgraded.authorization(_owner, _ai)!,
        ),
        nowMs: 2000,
      )!;
      expect(rebound.authGeneration, 2);
      expect(rebound.bindingDigest, current.bindingDigest);
    });
  });

  group('store generation rules', () {
    test('changing authorized pairs retires the binding; changing only the selected route does not', () async {
      final persistence = InMemoryLocalAgentMaterialPersistence();
      final store = await LocalAgentMaterialStore.load(persistence);
      final auth = _auth();
      final scopeA = LocalModelScope(
        providers: const <String>['local', 'openai-main'],
        models: const <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
      );
      final profile = _profile(scope: scopeA);
      store.upsertProfile(profile, nowMs: 1000);
      store.setAuthorization(auth, nowMs: 1000);
      final first = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        profile: profile,
        evidence: LocalBindingEvidence.fromAuthorization(
          profile: profile,
          authorization: auth,
        ),
        nowMs: 1000,
      )!;
      expect(first.authGeneration, 1);

      // Same pairs, selected route changes: binding stays active, generation
      // stays the same.
      final selectedProfile = profile.copyWith(
        modelScope: scopeA.copyWith(selected: _localRoute()),
      );
      store.upsertProfile(selectedProfile, nowMs: 1100);
      expect(store.activeBinding(_owner, _ai)?.authGeneration, 1);
      expect(store.profile(_owner, _ai)?.modelScope?.selected, _localRoute());

      // Authorization pairs change: old binding retires immediately.
      final removedPair = selectedProfile.copyWith(
        modelScope: LocalModelScope(
          providers: const <String>['local'],
          models: const <String>['qwen2.5-0.5b-q4km'],
          selected: _localRoute(),
        ),
      );
      store.upsertProfile(removedPair, nowMs: 1200);
      expect(store.activeBinding(_owner, _ai), isNull);
      expect(
        store.bindingsFor(_owner, _ai).last.state,
        LocalAgentBindingState.retired,
      );

      // Re-sync allocates a new generation with the new scope digest.
      final second = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        profile: removedPair,
        evidence: LocalBindingEvidence.fromAuthorization(
          profile: removedPair,
          authorization: auth,
        ),
        nowMs: 1300,
      )!;
      expect(second.authGeneration, 2);
      expect(second.bindingDigest, isNot(first.bindingDigest));
      await store.flush();
    });

    test(
      'wire material still carries only the restricted allow-list modelScope',
      () async {
        final store = await LocalAgentMaterialStore.load(
          InMemoryLocalAgentMaterialPersistence(),
        );
        final auth = _auth();
        final profile = _profile(
          scope: LocalModelScope(
            providers: const <String>['local', 'openai-main'],
            models: const <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
            selected: _byokRoute(),
          ),
        );
        store.upsertProfile(profile, nowMs: 1000);
        store.setAuthorization(auth, nowMs: 1000);
        final binding = store.syncBinding(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          profile: profile,
          evidence: LocalBindingEvidence.fromAuthorization(
            profile: profile,
            authorization: auth,
          ),
          nowMs: 1000,
        )!;
        final snapshot = captureLocalAgentRequestSnapshot(
          profile: store.profile(_owner, _ai)!,
          binding: binding,
          clock: RequestTimeClock(
            clock: FakeClock(DateTime.utc(2026, 12, 18, 0, 30)),
          ),
          requestId: 'req-1',
          ianaZone: 'Asia/Shanghai',
          utcOffsetMinutes: 480,
        );
        final material = buildOfficialAgentMaterial(
          snapshot: snapshot,
          runtimeGeneration: 3,
          nowMs: 1000,
        );
        final wire = material.binding.modelScope.toJson();
        expect(wire, <String, Object?>{
          'providers': <String>['local', 'openai-main'],
          'models': <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
          'restricted': true,
        });
        expect(wire.containsKey('selected'), isFalse);
        expect(
          material.toJson().toString(),
          isNot(contains('provider-config')),
        );
      },
    );
  });
}
