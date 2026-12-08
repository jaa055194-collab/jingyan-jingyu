// 音色工作台页面测试（FR-31）。
//
// 全部使用 fake API：不发真实请求、不碰播放器；断言“预览按钮只生成摘要、
// 播放回调不会被自动调用”。另覆盖创建校验（必须勾选同意）、stage→apply
// 调用顺序、A/B 两次 preview 顺序、回滚顺序、删除二次确认、未接线禁用。
import 'dart:convert';

import 'package:client_flutter/features/voice/voice_workbench_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_api.dart';
import 'package:client_flutter/net/voice_workbench_api.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

Map<String, Object?> _profileJson({
  String aiId = 'ai1',
  int revision = 1,
  bool pending = false,
  Map<String, Object?> params = const {'speed': 1.0, 'pitch': 0, 'volume': 1.0},
}) => {
  'aiId': aiId,
  'provider': 'minimax',
  'model': 'speech-01',
  'voiceId': 'v-100',
  'params': params,
  'revision': revision,
  'consentRef': 'consent-1',
  'activatedAt': '2026-01-01T00:00:00.000Z',
  if (pending) 'pendingRevision': revision + 1,
  if (pending) 'pendingParams': {'speed': 1.4},
};

VoiceProfileView _profile({int revision = 1, bool pending = false}) =>
    VoiceProfileView.fromJson(
      _profileJson(revision: revision, pending: pending),
      expectedAiId: 'ai1',
    );

Map<String, Object?> _consentJson({String ref = 'consent-1'}) => {
  'consentRef': ref,
  'aiId': 'ai1',
  'grantedBy': 'owner',
  'grantedAt': '2026-01-01T00:00:00.000Z',
  'scope': '本人或已授权声音；禁第三方、未成年人',
};

VoiceConsentView _consent({String ref = 'consent-1'}) =>
    VoiceConsentView.fromJson(_consentJson(ref: ref), expectedAiId: 'ai1');

VoiceRevisionView _revision(int revision, Map<String, Object?> params) =>
    VoiceRevisionView.fromJson({
      'revision': revision,
      'params': params,
      'createdAt': '2026-01-0${revision}T00:00:00.000Z',
    });

VoiceAccountVoicesView _voices({bool withDefault = true}) =>
    VoiceAccountVoicesView.fromJson({
      'provider': 'doubao',
      'available': false,
      'reason': 'vendor_list_unavailable',
      'voices': [
        if (withDefault)
          {
            'provider': 'doubao',
            'model': 'seed-tts-2.0',
            'voiceId': 'speaker-local-1',
            'source': 'local-default',
          },
      ],
    });

const _previewBytes = <int>[0xFF, 0xFB, 0x90, 0x64, 0x00, 0x00];

Map<String, Object?> _previewJson({int revision = 1}) => {
  'mime': 'audio/mpeg',
  'size': _previewBytes.length,
  'sha256': sha256.convert(_previewBytes).toString(),
  'dataBase64': base64Encode(_previewBytes),
  'durationMs': 1200,
  'revision': revision,
};

/// 本地 fake：不发网络、不播放，只记录调用顺序与参数。
class _FakeWorkbenchApi implements VoiceWorkbenchApiContract {
  _FakeWorkbenchApi({
    this.profile,
    List<VoiceRevisionView>? history,
    List<VoiceConsentView>? consents,
    VoiceAccountVoicesView? voices,
    this.createFailure,
  }) : history = history ?? <VoiceRevisionView>[],
       consents = consents ?? <VoiceConsentView>[],
       voices = voices ?? _voices();

  VoiceProfileView? profile;
  List<VoiceRevisionView> history;
  List<VoiceConsentView> consents;
  VoiceAccountVoicesView voices;
  Object? createFailure;

  final List<String> events = <String>[];
  Map<String, Object?>? createArgs;
  Map<String, Object?>? stageArgs;
  VoiceSampleInput? sampleArgs;

  @override
  Future<VoiceProfileView> readProfile(String aiId) async {
    events.add('readProfile');
    final current = profile;
    if (current == null) {
      throw const HostRequestException(
        Failure(FailureCode.notFound, 'no profile'),
      );
    }
    return current;
  }

  @override
  Future<VoiceProfileView> createProfile(
    String aiId, {
    required String provider,
    required String model,
    required String voiceId,
    required String consentRef,
    required String grantedBy,
    Map<String, Object?> params = const <String, Object?>{},
  }) async {
    events.add('create');
    createArgs = {
      'provider': provider,
      'model': model,
      'voiceId': voiceId,
      'consentRef': consentRef,
      'grantedBy': grantedBy,
      'params': params,
    };
    final failure = createFailure;
    if (failure != null) throw failure;
    final created = VoiceProfileView.fromJson(
      _profileJson(params: params),
      expectedAiId: aiId,
    );
    profile = created;
    history = [_revision(1, params)];
    consents = [_consent()];
    return created;
  }

  @override
  Future<List<VoiceRevisionView>> readHistory(String aiId) async {
    events.add('readHistory');
    return List<VoiceRevisionView>.of(history);
  }

  @override
  Future<VoiceProfileView> stageParams(
    String aiId,
    Map<String, Object?> params,
  ) async {
    events.add('stage');
    stageArgs = params;
    final current = profile!;
    final next = current.revision + 1;
    final staged = VoiceProfileView.fromJson({
      ..._profileJson(revision: current.revision, params: current.params),
      'pendingRevision': next,
      'pendingParams': params,
    }, expectedAiId: aiId);
    profile = staged;
    return staged;
  }

  @override
  Future<VoiceProfileView> applyParams(String aiId) async {
    events.add('apply');
    final current = profile!;
    final params = current.pendingParams ?? current.params;
    final revision = current.pendingRevision ?? current.revision;
    final applied = VoiceProfileView.fromJson(
      _profileJson(revision: revision, params: params),
      expectedAiId: aiId,
    );
    profile = applied;
    history = [...history, _revision(revision, params)];
    return applied;
  }

  @override
  Future<VoiceProfileView> rollback(String aiId, int revision) async {
    events.add('rollback:$revision');
    final current = profile!;
    final target = history.firstWhere((item) => item.revision == revision);
    final next = current.revision + 1;
    final rolled = VoiceProfileView.fromJson({
      ..._profileJson(revision: current.revision, params: current.params),
      'pendingRevision': next,
      'pendingParams': target.params,
    }, expectedAiId: aiId);
    profile = rolled;
    return rolled;
  }

  @override
  Future<List<VoiceConsentView>> readConsents(String aiId) async {
    events.add('readConsents');
    return List<VoiceConsentView>.of(consents);
  }

  @override
  Future<VoiceWorkbenchDeleteResult> deleteProfile(String aiId) async {
    events.add('delete');
    final retained = consents;
    profile = null;
    history = <VoiceRevisionView>[];
    return VoiceWorkbenchDeleteResult.fromJson({
      'deleted': true,
      'consents': [
        for (final consent in retained)
          {
            'consentRef': consent.consentRef,
            'aiId': consent.aiId,
            'grantedBy': consent.grantedBy,
            'grantedAt': consent.grantedAt.toUtc().toIso8601String(),
            'scope': consent.scope,
          },
      ],
    }, expectedAiId: aiId);
  }

  @override
  Future<String> importSample(String aiId, VoiceSampleInput sample) async {
    events.add('importSample');
    sampleArgs = sample;
    return 'sample-42';
  }

  @override
  Future<VoicePreviewView> preview(
    String aiId, {
    required String text,
    bool pending = false,
  }) async {
    events.add(pending ? 'preview:pending' : 'preview:current');
    final current = profile!;
    final revision = pending
        ? current.pendingRevision ?? current.revision
        : current.revision;
    return VoicePreviewView.fromJson(_previewJson(revision: revision));
  }

  @override
  Future<VoiceAccountVoicesView> readAccountVoices() async {
    events.add('readAccountVoices');
    return voices;
  }

  List<String> actions(Set<String> names) => [
    for (final event in events)
      if (names.contains(event)) event,
  ];
}

void main() {
  Future<void> pumpScreen(
    WidgetTester tester, {
    _FakeWorkbenchApi? api,
    Future<void> Function(List<int> bytes, String mime)? playback,
  }) async {
    tester.view.physicalSize = const Size(800, 8000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: VoiceWorkbenchScreen(
          aiId: 'ai1',
          api: api,
          previewPlayback: playback,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('loads profile, history, consents and honest unknown hints', (
    tester,
  ) async {
    final api = _FakeWorkbenchApi(
      profile: _profile(revision: 2, pending: true),
      history: [
        _revision(1, const {'speed': 1.0}),
        _revision(2, const {'speed': 1.3}),
      ],
      consents: [_consent()],
    );
    await pumpScreen(tester, api: api);

    expect(find.byKey(const Key('voice-wb-profile')), findsOneWidget);
    expect(find.textContaining('provider：minimax'), findsOneWidget);
    expect(find.textContaining('model：speech-01'), findsOneWidget);
    expect(find.textContaining('voiceId：v-100'), findsOneWidget);
    expect(find.textContaining('revision：2'), findsOneWidget);
    expect(find.textContaining('待生效 revision：3'), findsOneWidget);
    expect(find.textContaining('consentRef：consent-1'), findsOneWidget);

    expect(find.byKey(const Key('voice-wb-expiry-hint')), findsOneWidget);
    expect(find.textContaining('厂商到期/保活策略未知'), findsWidgets);
    expect(find.textContaining('不做上传克隆'), findsWidgets);

    expect(find.byKey(const Key('voice-wb-history-1')), findsOneWidget);
    expect(find.byKey(const Key('voice-wb-history-2')), findsOneWidget);
    expect(find.byKey(const Key('voice-wb-consent-consent-1')), findsOneWidget);
    expect(find.textContaining('vendor_list_unavailable'), findsOneWidget);
    expect(find.textContaining('speaker-local-1'), findsOneWidget);

    // 记录/预览区不自动生成任何音频。
    expect(api.events.where((event) => event.startsWith('preview')), isEmpty);
    expect(find.byKey(const Key('voice-wb-error')), findsNothing);
    expect(find.byKey(const Key('voice-wb-preview-empty')), findsOneWidget);
  });

  testWidgets('create form needs the explicit consent checkbox', (
    tester,
  ) async {
    final api = _FakeWorkbenchApi(profile: null);
    await pumpScreen(tester, api: api);

    expect(find.byKey(const Key('voice-wb-no-profile')), findsOneWidget);
    expect(find.byKey(const Key('voice-wb-error')), findsNothing);

    await tester.enterText(
      find.byKey(const Key('voice-wb-create-provider')),
      'minimax',
    );
    await tester.enterText(
      find.byKey(const Key('voice-wb-create-model')),
      'speech-01',
    );
    await tester.enterText(
      find.byKey(const Key('voice-wb-create-voice-id')),
      'v-100',
    );
    await tester.enterText(
      find.byKey(const Key('voice-wb-create-consent-ref')),
      'consent-1',
    );
    await tester.enterText(
      find.byKey(const Key('voice-wb-create-granted-by')),
      'owner',
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('voice-wb-create')))
          .onPressed,
      isNull,
      reason: 'consent checkbox is not ticked yet',
    );

    await tester.tap(find.byKey(const Key('voice-wb-consent-checkbox')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('voice-wb-create')));
    await tester.pumpAndSettle();

    expect(api.actions({'create'}), ['create']);
    expect(api.createArgs, {
      'provider': 'minimax',
      'model': 'speech-01',
      'voiceId': 'v-100',
      'consentRef': 'consent-1',
      'grantedBy': 'owner',
      'params': const <String, Object?>{},
    });
    expect(find.byKey(const Key('voice-wb-profile')), findsOneWidget);
    expect(find.textContaining('已创建音色档案'), findsOneWidget);
  });

  testWidgets('save stages and then applies at the sentence boundary', (
    tester,
  ) async {
    final api = _FakeWorkbenchApi(profile: _profile());
    await pumpScreen(tester, api: api);

    await tester.enterText(
      find.byKey(const Key('voice-wb-instruction')),
      '温柔一点',
    );
    await tester.tap(find.byKey(const Key('voice-wb-params-save')));
    await tester.pumpAndSettle();

    expect(api.actions({'stage', 'apply'}), ['stage', 'apply']);
    expect(api.stageArgs!['speed'], 1.0);
    expect(api.stageArgs!['pitch'], 0.0);
    expect(api.stageArgs!['volume'], 1.0);
    expect(api.stageArgs!['instruction'], '温柔一点');
    expect(find.textContaining('revision：2'), findsOneWidget);
    expect(find.textContaining('已在句边界生效'), findsOneWidget);
  });

  testWidgets('A/B preview calls current then pending and never auto-plays', (
    tester,
  ) async {
    final api = _FakeWorkbenchApi(
      profile: _profile(revision: 2, pending: true),
      history: [
        _revision(1, const {'speed': 1.0}),
        _revision(2, const {'speed': 1.3}),
      ],
    );
    final played = <(List<int>, String)>[];
    Future<void> playback(List<int> bytes, String mime) async {
      played.add((bytes, mime));
    }

    await pumpScreen(tester, api: api, playback: playback);
    expect(played, isEmpty);

    await tester.tap(find.byKey(const Key('voice-wb-preview-current')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('voice-wb-preview-pending')));
    await tester.pumpAndSettle();

    expect(api.actions({'preview:current', 'preview:pending'}), [
      'preview:current',
      'preview:pending',
    ]);
    expect(find.byKey(const Key('voice-wb-current-summary')), findsOneWidget);
    expect(find.byKey(const Key('voice-wb-pending-summary')), findsOneWidget);
    expect(find.textContaining('当前 revision：2'), findsOneWidget);
    expect(find.textContaining('待生效 revision：3'), findsWidgets);
    expect(find.textContaining('字节'), findsWidgets);
    expect(find.textContaining('sha256'), findsWidgets);
    // 预览生成不等于播放：回调必须仍未被调用。
    expect(played, isEmpty);

    await tester.tap(find.byKey(const Key('voice-wb-play-current')));
    await tester.pumpAndSettle();
    expect(played.length, 1);
    expect(played.single.$1, const [0xFF, 0xFB, 0x90, 0x64, 0x00, 0x00]);
    expect(played.single.$2, 'audio/mpeg');
  });

  testWidgets('a refused playback start is shown as a failure, not delivered', (
    tester,
  ) async {
    final api = _FakeWorkbenchApi(profile: _profile());
    await pumpScreen(
      tester,
      api: api,
      playback: (bytes, mime) async {
        throw StateError('playback not started');
      },
    );

    await tester.tap(find.byKey(const Key('voice-wb-preview-current')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('voice-wb-play-current')));
    await tester.pumpAndSettle();

    expect(find.textContaining('播放未开始'), findsOneWidget);
    expect(find.textContaining('已把预览音频交给播放通道'), findsNothing);
    expect(find.byKey(const Key('voice-wb-current-summary')), findsOneWidget);
  });

  testWidgets('without playback support the action is disabled and honest', (
    tester,
  ) async {
    final api = _FakeWorkbenchApi(profile: _profile());
    await pumpScreen(tester, api: api);

    await tester.tap(find.byKey(const Key('voice-wb-preview-current')));
    await tester.pumpAndSettle();

    final play = tester.widget<OutlinedButton>(
      find.byKey(const Key('voice-wb-play-current')),
    );
    expect(play.onPressed, isNull);
    expect(find.text('不可试听（仅摘要）'), findsOneWidget);
    expect(find.byKey(const Key('voice-wb-current-summary')), findsOneWidget);
  });

  testWidgets(
    'pending preview and play are disabled without a pending revision',
    (tester) async {
      final api = _FakeWorkbenchApi(profile: _profile());
      await pumpScreen(tester, api: api);

      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const Key('voice-wb-preview-pending')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const Key('voice-wb-preview-current')),
            )
            .onPressed,
        isNotNull,
      );
    },
  );

  testWidgets('rollback stages then applies the target revision', (
    tester,
  ) async {
    final api = _FakeWorkbenchApi(
      profile: _profile(revision: 3),
      history: [
        _revision(1, const {'speed': 0.8}),
        _revision(2, const {'speed': 1.1}),
        _revision(3, const {'speed': 1.3}),
      ],
    );
    await pumpScreen(tester, api: api);

    // 当前 revision 不能回滚到自己。
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('voice-wb-rollback-3')))
          .onPressed,
      isNull,
    );
    await tester.tap(find.byKey(const Key('voice-wb-rollback-1')));
    await tester.pumpAndSettle();

    expect(api.actions({'rollback:1', 'apply'}), ['rollback:1', 'apply']);
    expect(find.textContaining('已回滚到 revision 1'), findsOneWidget);
    expect(find.textContaining('revision：4'), findsOneWidget);
  });

  testWidgets('delete needs a second confirmation and keeps consents', (
    tester,
  ) async {
    final api = _FakeWorkbenchApi(
      profile: _profile(),
      history: [
        _revision(1, const {'speed': 1.0}),
      ],
      consents: [_consent()],
    );
    await pumpScreen(tester, api: api);

    await tester.tap(find.byKey(const Key('voice-wb-delete')));
    await tester.pumpAndSettle();
    expect(find.text('删除音色档案？'), findsOneWidget);
    expect(find.textContaining('同意记录会保留'), findsOneWidget);
    await tester.tap(find.byKey(const Key('voice-wb-delete-cancel')));
    await tester.pumpAndSettle();
    expect(api.actions({'delete'}), isEmpty);
    expect(find.byKey(const Key('voice-wb-profile')), findsOneWidget);

    await tester.tap(find.byKey(const Key('voice-wb-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('voice-wb-delete-confirm')));
    await tester.pumpAndSettle();

    expect(api.actions({'delete'}), ['delete']);
    expect(find.byKey(const Key('voice-wb-profile')), findsNothing);
    expect(find.byKey(const Key('voice-wb-no-profile')), findsOneWidget);
    // 删除后同意记录仍展示。
    expect(find.byKey(const Key('voice-wb-consent-consent-1')), findsOneWidget);
    expect(find.textContaining('同意记录保留 1 条'), findsOneWidget);
  });

  testWidgets(
    'samples are validated before any request and show the sampleId',
    (tester) async {
      final api = _FakeWorkbenchApi(profile: _profile());
      await pumpScreen(tester, api: api);

      await tester.enterText(
        find.byKey(const Key('voice-wb-sample-consent')),
        'sample-consent',
      );
      await tester.enterText(
        find.byKey(const Key('voice-wb-sample-duration')),
        '5',
      );
      await tester.tap(find.byKey(const Key('voice-wb-sample-submit')));
      await tester.pumpAndSettle();

      expect(api.actions({'importSample'}), isEmpty);
      expect(find.textContaining('10–30s'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('voice-wb-sample-duration')),
        '20',
      );
      await tester.tap(find.byKey(const Key('voice-wb-sample-submit')));
      await tester.pumpAndSettle();

      expect(api.actions({'importSample'}), ['importSample']);
      expect(api.sampleArgs!.durationSeconds, 20);
      expect(api.sampleArgs!.sampleRateHz, 24000);
      expect(api.sampleArgs!.channels, 1);
      expect(api.sampleArgs!.consentRef, 'sample-consent');
      expect(api.sampleArgs!.hasBgm, isFalse);
      expect(find.byKey(const Key('voice-wb-sample-id')), findsOneWidget);
      expect(find.textContaining('sample-42'), findsWidgets);

      // 打开 BGM 后本地预检拒绝，不再发请求。
      await tester.tap(find.byKey(const Key('voice-wb-sample-bgm')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('voice-wb-sample-submit')));
      await tester.pumpAndSettle();
      expect(api.actions({'importSample'}), ['importSample']);
      expect(find.textContaining('不能含 BGM'), findsOneWidget);
    },
  );

  testWidgets('write failures are mapped honestly without leaking details', (
    tester,
  ) async {
    final api = _FakeWorkbenchApi(
      profile: null,
      createFailure: const HostRequestException(
        Failure(FailureCode.conflict, 'internal detail that must not leak'),
      ),
    );
    await pumpScreen(tester, api: api);

    await tester.enterText(
      find.byKey(const Key('voice-wb-create-provider')),
      'minimax',
    );
    await tester.enterText(
      find.byKey(const Key('voice-wb-create-model')),
      'speech-01',
    );
    await tester.enterText(
      find.byKey(const Key('voice-wb-create-voice-id')),
      'v-100',
    );
    await tester.enterText(
      find.byKey(const Key('voice-wb-create-consent-ref')),
      'consent-1',
    );
    await tester.enterText(
      find.byKey(const Key('voice-wb-create-granted-by')),
      'owner',
    );
    await tester.tap(find.byKey(const Key('voice-wb-consent-checkbox')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('voice-wb-create')));
    await tester.pumpAndSettle();

    expect(find.textContaining('该 AI 已有音色档案'), findsOneWidget);
    expect(find.textContaining('internal detail'), findsNothing);
    expect(find.byKey(const Key('voice-wb-profile')), findsNothing);
  });

  testWidgets('unwired api keeps every write entry disabled', (tester) async {
    await pumpScreen(tester);

    expect(find.byKey(const Key('voice-wb-unwired')), findsOneWidget);
    expect(find.byKey(const Key('voice-wb-profile-unwired')), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('voice-wb-create')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('voice-wb-params-save')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('voice-wb-sample-submit')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(find.byKey(const Key('voice-wb-delete')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const Key('voice-wb-preview-current')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('voice-wb-refresh')))
          .onPressed,
      isNull,
    );
    expect(
      tester.widget<Slider>(find.byKey(const Key('voice-wb-speed'))).onChanged,
      isNull,
    );
  });
}
