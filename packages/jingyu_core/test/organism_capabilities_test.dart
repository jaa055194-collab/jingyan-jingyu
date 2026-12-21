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
    objectId: 'target',
    objectVersion: revision,
    grantVersion: grant,
    viewRev: 2,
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
    final missing = sample(action: 'voice.listen', facts: {});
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
