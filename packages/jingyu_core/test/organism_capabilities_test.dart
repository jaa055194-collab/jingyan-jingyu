import 'package:jingyu_core/organism_capabilities.dart';
import 'package:test/test.dart';

const a1 = (ownerId: 'owner', aiProfileId: 'P1', aiAccountId: 'AI-A1');
const a2 = (ownerId: 'owner', aiProfileId: 'P2', aiAccountId: 'AI-A2');
final now = DateTime.utc(2026, 12, 21);
final expiry = now.add(const Duration(minutes: 1));
final registry = CapabilityRegistry(scenarioActions);
Snapshot sample({
  String action = 'voice.read',
  Instance ai = a1,
  Preference? preference = Preference.allow,
  bool? granted = true,
  bool? policy = true,
  bool? visible = true,
  Audience audience = Audience.owner,
  int version = 1,
  int grant = 1,
  int revision = 1,
  int viewRev = 2,
  String objectId = 'target',
  Map<String, bool> facts = const {
    'legalContent': true,
    'voiceModel': true,
    'voice': true,
    'quota': true,
    'playback': true,
  },
}) => (
  target: (
    instance: ai,
    audience: audience,
    actionId: action,
    actionVersion: version,
    objectId: objectId,
    objectVersion: revision,
    grantVersion: grant,
    viewRev: viewRev,
  ),
  preference: preference,
  granted: granted,
  policyAllowed: policy,
  visible: visible,
  facts: facts,
  expiresAt: expiry,
);
Decision? view(Snapshot s) => registry.describe(s.target.instance, s, now);
void main() {
  test('capture checks each device condition independently', () {
    const ready = {'microphone': true, 'inputDevice': true, 'asr': true};
    final input = sample(action: 'voice.listen', facts: ready);
    bool submit(Snapshot s) => registry.canSubmit(
      request: input.target,
      current: s,
      operationId: 'capture',
      now: now,
    );
    expect(submit(input), isTrue);
    for (final condition in ready.keys) {
      final changed = sample(
        action: 'voice.listen',
        facts: {...ready, condition: false},
      );
      expect(view(changed)!.reason, condition);
      expect(submit(changed), isFalse);
    }
  });
  test('withdrawn source blocks authorized read', () {
    final s = sample(
      action: 'favorite.read',
      facts: {'sourceVisible': false, 'channelAllowed': true},
    );
    expect(view(s)!.reason, 'sourceVisible');
    expect(
      registry.canSubmit(
        request: s.target,
        current: s,
        operationId: 'read',
        now: now,
        readOnly: true,
      ),
      isFalse,
    );
  });
  test('empty identifiers hide the target and prevent submission', () {
    for (final s in [
      sample(action: ''),
      sample(objectId: ' '),
      sample(ai: (ownerId: '', aiProfileId: 'P1', aiAccountId: 'AI-A1')),
      sample(ai: (ownerId: 'owner', aiProfileId: '', aiAccountId: 'AI-A1')),
      sample(ai: (ownerId: 'owner', aiProfileId: 'P1', aiAccountId: '')),
    ]) {
      expect(view(s), isNull);
      expect(
        registry.canSubmit(
          request: s.target,
          current: s,
          operationId: 'op',
          now: now,
        ),
        isFalse,
      );
    }
  });
  test('CASE-10: private reads and seat choices stay instance scoped', () {
    Snapshot favorite(Instance ai) => sample(
      ai: ai,
      action: 'favorite.read',
      granted: ai == a1,
      facts: {'sourceVisible': true, 'channelAllowed': true},
    );
    final allowed = favorite(a1);
    final denied = favorite(a2);
    expect(view(allowed)!.state, Availability.available);
    expect(view(denied)!.reason, 'grant_required');
    expect(registry.describe(a2, allowed, now), isNull);
    for (final s in [allowed, denied]) {
      expect(
        registry.canSubmit(
          request: s.target,
          current: s,
          operationId: 'read',
          now: now,
          readOnly: true,
        ),
        s == allowed,
      );
      expect(
        registry.canSubmit(
          request: s.target,
          current: s,
          operationId: 'write',
          now: now,
        ),
        isFalse,
      );
    }
    const seatFacts = {'sameRoom': true, 'free': true};
    final first = sample(action: 'world.sit', facts: seatFacts);
    final second = sample(
      action: 'world.sit',
      ai: a2,
      preference: Preference.ask,
      facts: seatFacts,
    );
    expect(view(first)!.state, Availability.available);
    expect(view(second)!.state, Availability.confirmationRequired);
    for (final s in [first, second]) {
      expect(
        registry.canSubmit(
          request: s.target,
          current: s,
          operationId: 'sit',
          now: now,
        ),
        s == first,
      );
    }
  });
  test('only self and delegated roles can submit effects', () {
    final s = sample();
    final read = scenarioActions.firstWhere((a) => a.id == 'voice.read');
    for (final role in ActionRole.values) {
      final catalog = CapabilityRegistry([
        Capability(
          read.id,
          read.purpose,
          read.when,
          read.observation,
          read.execution,
          role: role,
        ),
      ]);
      for (final readOnly in [true, false]) {
        expect(
          catalog.canSubmit(
            request: s.target,
            current: s,
            now: now,
            operationId: 'op',
            readOnly: readOnly,
          ),
          readOnly
              ? role == ActionRole.explain
              : [ActionRole.self, ActionRole.onBehalf].contains(role),
        );
      }
    }
  });
  test('approved request is rechecked at the submission boundary', () {
    final original = sample(preference: Preference.ask);
    final request = original.target;
    bool submit(
      Snapshot current, {
      DateTime? at,
      Target? approved,
      String id = 'op',
    }) => registry.canSubmit(
      request: request,
      current: current,
      now: at ?? now,
      operationId: id,
      approval: (target: approved ?? request, operationId: id),
    );
    expect(submit(original), isTrue);
    expect(submit(original, id: '  '), isFalse);
    expect(submit(original, approved: sample(ai: a2).target), isFalse);
    expect(submit(original, at: expiry), isFalse);
    for (final changed in [
      sample(preference: Preference.ask, granted: false),
      sample(preference: Preference.disabled),
      sample(preference: Preference.ask, policy: false),
      sample(preference: Preference.ask, facts: {}),
      sample(preference: Preference.ask, grant: 2),
      sample(preference: Preference.ask, viewRev: 3),
      sample(preference: Preference.ask, revision: 2),
    ]) {
      expect(submit(changed), isFalse, reason: changed.toString());
    }
  });
  test(
    'invisible targets hide version details and invalid versions fail closed',
    () {
      for (final hidden in [
        sample(action: 'unknown'),
        sample(visible: false, version: 2),
        sample(audience: Audience.group, version: 2),
      ]) {
        expect(view(hidden), isNull);
        expect(
          registry.canSubmit(
            request: hidden.target,
            current: hidden,
            operationId: 'op',
            now: now,
          ),
          isFalse,
        );
      }
      expect(view(sample(version: 2))!.reason, 'unsupported_version');
      for (final invalid in [
        sample(version: 0),
        sample(grant: 0),
        sample(revision: 0),
        sample(viewRev: 0),
      ]) {
        expect(
          registry.canSubmit(
            request: invalid.target,
            current: invalid,
            operationId: 'op',
            now: now,
            approval: (target: invalid.target, operationId: 'op'),
          ),
          isFalse,
        );
      }
    },
  );
  test('explicitly muted input leaves text readout submittable', () {
    final muted = sample(
      action: 'voice.listen',
      preference: Preference.disabled,
      facts: {'microphone': true, 'inputDevice': true, 'asr': true},
    );
    final text = sample();
    expect(view(muted)!.reason, 'owner_disabled');
    for (final s in [muted, text]) {
      expect(
        registry.canSubmit(
          request: s.target,
          current: s,
          operationId: 'op',
          now: now,
        ),
        s == text,
      );
    }
  });
  for (final policy in Preference.values) {
    test('legacy and explicit settings with default $policy', () {
      final read = scenarioActions.firstWhere((a) => a.id == 'voice.read');
      final catalog = CapabilityRegistry([
        Capability(
          read.id,
          read.purpose,
          read.when,
          read.observation,
          read.execution,
          defaultPreference: policy,
        ),
      ]);
      for (final override in <Preference?>[null, ...Preference.values]) {
        final s = sample(preference: override);
        final (state, reason, remedy) = switch (override ?? policy) {
          Preference.allow => (Availability.available, 'ready', null),
          Preference.ask => (
            Availability.confirmationRequired,
            'approval_required',
            'confirm',
          ),
          Preference.disabled => (
            Availability.ownerDisabled,
            'owner_disabled',
            'settings',
          ),
        };
        expect(catalog.describe(a1, s, now), (
          target: s.target,
          state: state,
          reason: reason,
          remedy: remedy,
          expiresAt: expiry,
        ));
        for (final approved in [false, true]) {
          expect(
            catalog.canSubmit(
              request: s.target,
              current: s,
              now: now,
              operationId: 'op',
              approval: approved ? (target: s.target, operationId: 'op') : null,
            ),
            state == Availability.available ||
                (approved && state == Availability.confirmationRequired),
          );
        }
      }
    });
  }
  test('same template, independent owner switches and audience filtering', () {
    final first = sample();
    final second = sample(ai: a2, preference: Preference.disabled, facts: {});
    expect(view(first), (
      target: first.target,
      state: Availability.available,
      reason: 'ready',
      remedy: null,
      expiresAt: expiry,
    ));
    expect(view(second), (
      target: second.target,
      state: Availability.ownerDisabled,
      reason: 'owner_disabled',
      remedy: 'settings',
      expiresAt: expiry,
    ));
    expect(registry.describe(a2, first, now), isNull);
    for (final audience in [Audience.group, Audience.visitor]) {
      expect(registry.discover(audience), isEmpty);
      expect(view(sample(action: 'favorite.read', audience: audience)), isNull);
    }
    expect(view(sample(visible: null)), isNull);
  });
  test('legacy card discovers new action with confirmation default', () {
    final old = CapabilityRegistry(scenarioActions.take(1));
    expect(
      old.discover(Audience.owner).map((a) => a.id),
      isNot(contains('voice.read')),
    );
    expect(
      registry.discover(Audience.owner).map((a) => a.id),
      contains('voice.read'),
    );
    final s = sample(preference: null);
    expect(view(s), (
      target: s.target,
      state: Availability.confirmationRequired,
      reason: 'approval_required',
      remedy: 'confirm',
      expiresAt: expiry,
    ));
    expect(
      view(sample(preference: null, granted: null))!.reason,
      'grant_required',
    );
    expect(
      () => CapabilityRegistry([...scenarioActions, scenarioActions.first]),
      throwsArgumentError,
    );
  });
  test('missing microphone recovers independently of text readout', () {
    final missing = sample(
      action: 'voice.listen',
      facts: {'inputDevice': true, 'asr': true},
    );
    expect(view(missing), (
      target: missing.target,
      state: Availability.unavailable,
      reason: 'microphone',
      remedy: 'refresh',
      expiresAt: expiry,
    ));
    expect(
      view(
        sample(
          action: 'voice.listen',
          facts: {'microphone': true, 'asr': true, 'inputDevice': true},
        ),
      )!.state,
      Availability.available,
    );
    expect(
      view(
        sample(action: 'voice.listen', preference: Preference.disabled),
      )!.state,
      Availability.ownerDisabled,
    );
    expect(view(sample())!.state, Availability.available);
  });
  test(
    'approval binds operation and target, seat changes invalidate readiness',
    () {
      Snapshot seat(bool free) => sample(
        action: 'world.sit',
        preference: Preference.ask,
        facts: {'sameRoom': true, 'free': free},
      );
      final request = seat(true).target;
      bool submit(String id, Snapshot current) => registry.canSubmit(
        request: request,
        operationId: id,
        current: current,
        now: now,
        approval: (operationId: 'op', target: request),
      );
      expect(submit('op', seat(true)), isTrue);
      expect(submit('other', seat(true)), isFalse);
      expect(submit('op', seat(false)), isFalse);
    },
  );
  test('submission rechecks version, expiry, policy, grant and conditions', () {
    final request = sample().target;
    bool submit(Snapshot current) => registry.canSubmit(
      request: request,
      operationId: 'op',
      current: current,
      now: now,
    );
    expect(submit(sample()), isTrue);
    for (final s in [
      sample(granted: false),
      sample(grant: 2),
      sample(revision: 2),
      sample(policy: null),
      sample(facts: {}),
      sample(preference: Preference.ask),
      sample(ai: a2),
    ]) {
      expect(submit(s), isFalse);
    }
    expect(registry.describe(a1, sample(), expiry)!.reason, 'stale_view');
    for (final s in [sample(version: 2), sample(action: 'unknown')]) {
      expect(
        registry.canSubmit(
          request: s.target,
          operationId: 'op',
          current: s,
          now: now,
        ),
        isFalse,
      );
    }
  });
}
