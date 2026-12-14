part of 'ai_config_editor.dart';

const _personaLayers = {'p0': 'P0 · 核心', 'p1': 'P1 · 风格', 'p2': 'P2 · 情绪'};

/// Model ids are machine identifiers, not prose: reject control characters
/// before the write instead of relying only on the host to reject them.
final _imageBindingModelControl = RegExp(r'[\x00-\x1f\x7f-\x9f]');

/// Android-only presentation. Profile selection, the original session guard
/// and the existing settings controls stay in the shared editor.
mixin _AndroidAiConfigDetails on _AiConfigEditorBase {
  final _personaAnchor = GlobalKey();
  final _alivenessAnchor = GlobalKey();
  OwnedAiProfileIdentity? _identity;
  ConfigurationRead<List<OwnerModelBinding>>? _bindings;
  Map<String, ConfigurationRead<OwnerProviderMetadata>> _providers = const {};
  bool _modelsChanged = false;
  String? _readNotice;
  ImageGenerationSettings? _imageSettings;
  String? _imageNotice;
  bool _imageNoticeError = false;
  bool _imageBusy = false;
  // The binding form stays route-local and does not participate in drafts.
  // Plain strings avoid another controller lifecycle on the shared editor.
  String _imageBindingProviderId = '';
  String _imageBindingModel = '';
  ConfigurationReadStatus? _personaReadStatus;
  OwnerPersonaCard? _savedPersona;
  _AndroidPersonaDraft? _draft;
  String? _personaNotice;
  bool _personaError = false;
  String? _brainNotice;
  bool _brainNoticeError = false;
  bool _brainBusy = false;

  @override
  void _clearAndroidDetails() {
    _identity = null;
    _bindings = null;
    _providers = const {};
    _imageSettings = null;
    _imageDailyCap.text = '';
    _imageNotice = null;
    _imageNoticeError = false;
    _imageBusy = false;
    _savedPersona = null;
    _draft = null;
    _personaReadStatus = null;
    _personaNotice = null;
    _brainNotice = null;
    _brainNoticeError = false;
    _brainBusy = false;
    _readNotice = null;
  }

  @override
  void _invalidateAndroidModels() {
    _bindings = null;
    _providers = const {};
    _modelsChanged = true;
  }

  bool get _onAndroidRoute =>
      mounted && ModalRoute.isCurrentOf(context) != false;

  bool _androidRequestCurrent(int generation) =>
      _checkSession() &&
      _profileGeneration == generation &&
      _onAndroidRoute &&
      _androidCanContactHost;

  bool _profileReadRefused(ConfigurationReadStatus status) {
    final notice = switch (status) {
      ConfigurationReadStatus.ownershipUnknown => '无法确认该 AI 的归属。请检查账号后重新读取。',
      ConfigurationReadStatus.denied => '未认证或无权读取该 AI 的配置。请检查权限后重新读取。',
      _ => null,
    };
    if (notice == null) return false;
    setState(() => _readNotice = notice);
    return true;
  }

  Future<void> _readAndroid() async {
    final details = _pinnedAndroidDetails!;
    final account = _selected;
    if (!_checkSession() ||
        !_onAndroidRoute ||
        !_androidCanContactHost ||
        _resolving ||
        _busy ||
        _draft != null ||
        account == null) {
      return;
    }
    final previousIdentity = _identity;
    final generation = ++_profileGeneration;
    setState(() {
      _clearAndroidDetails();
      _modelsChanged = false;
      _profileId = null;
      _resolving = true;
      _status = null;
      _resetCatalog();
      _clearCopiedModel();
    });
    try {
      // Only an explicit read can register. Refresh within the current pinned
      // route uses the known identity, which each readiness read revalidates.
      final identity =
          previousIdentity ?? await details.resolveIdentity(account);
      if (!_androidRequestCurrent(generation)) return;
      if (identity.accountId != account ||
          (_session != null &&
              identity.ownerAccountId != _session.model.connectedAccountId)) {
        throw const FormatException();
      }
      final persona = await details.readiness.readPersona(
        identity,
        retryAuthentication: false,
      );
      if (!_androidRequestCurrent(generation) ||
          _profileReadRefused(persona.status)) {
        return;
      }
      final bindings = await details.readiness.readBindings(
        identity,
        retryAuthentication: false,
      );
      if (!_androidRequestCurrent(generation) ||
          _profileReadRefused(bindings.status)) {
        return;
      }
      final providers = <String, ConfigurationRead<OwnerProviderMetadata>>{};
      // Resolve the providers actually attached to chat/fast/image bindings.
      // An unreadable imageGen provider must not hide the whole config: the
      // image section still shows its host settings with an honest limitation.
      for (final id in <String>{
        for (final binding in bindings.value ?? const <OwnerModelBinding>[])
          if (binding.capability == 'chat' ||
              binding.capability == 'chatFast' ||
              binding.capability == 'imageGen')
            binding.providerId,
      }) {
        try {
          providers[id] = await details.readiness.readProvider(
            identity,
            id,
            retryAuthentication: false,
          );
        } on HostRequestException {
          final binding = bindings.value?.any(
            (row) => row.capability == 'imageGen' && row.providerId == id,
          );
          if (binding == true) continue;
          rethrow;
        }
        if (!_androidRequestCurrent(generation) ||
            _profileReadRefused(providers[id]!.status)) {
          return;
        }
      }
      ImageGenerationSettings? imageSettings;
      String? imageNotice;
      bool imageNoticeError = false;
      final imageApi = widget.imageGeneration;
      if (imageApi != null) {
        try {
          imageSettings = await imageApi.settings(identity.profileId);
        } catch (error) {
          imageNotice = '生图设置暂不可读。';
          imageNoticeError = true;
        }
      }
      setState(() {
        _identity = identity;
        _profileId = identity.profileId;
        _savedPersona = persona.value;
        _personaReadStatus = persona.status;
        _bindings = bindings;
        _providers = providers;
        _imageSettings = imageSettings;
        _imageDailyCap.text = imageSettings?.dailyCap.toString() ?? '';
        _imageNotice = imageNotice;
        _imageNoticeError = imageNoticeError;
        _imageBusy = false;
      });
    } catch (error) {
      if (!_androidRequestCurrent(generation)) return;
      setState(
        () => _readNotice =
            error is HostRequestException &&
                (error.failure.code == FailureCode.unauthenticated ||
                    error.failure.code == FailureCode.forbidden)
            ? '未认证或无权读取该 AI 的配置。'
            : '无法读取配置，可手动重试。',
      );
    } finally {
      if (mounted && !_sessionLost && _profileGeneration == generation) {
        setState(() {
          _resolving = false;
          if (_bindings == null && _readNotice == null) {
            _readNotice = '配置读取未完成，可手动重试。';
          }
        });
        if (_bindings != null) _loadProviderDirectory();
      }
    }
  }

  Future<void> _updateImageSettings(
    ImageGenerationSettings Function(ImageGenerationSettings current) update,
  ) async {
    final generation = _profileGeneration;
    final api = widget.imageGeneration;
    final profile = _profileId;
    final before = _imageSettings;
    if (!_androidRequestCurrent(generation) ||
        !_ready ||
        api == null ||
        profile == null ||
        before == null) {
      return;
    }
    final next = update(before);
    setState(() {
      _imageBusy = true;
      _imageNotice = null;
      _imageNoticeError = false;
    });
    try {
      final saved = await api.updateSettings(
        profile,
        imageEnabled: next.imageEnabled != before.imageEnabled
            ? next.imageEnabled
            : null,
        onUserRequest: next.onUserRequest != before.onUserRequest
            ? next.onUserRequest
            : null,
        chatUnprompted: next.chatUnprompted != before.chatUnprompted
            ? next.chatUnprompted
            : null,
        diaryIllustration: next.diaryIllustration != before.diaryIllustration
            ? next.diaryIllustration
            : null,
        momentIllustration: next.momentIllustration != before.momentIllustration
            ? next.momentIllustration
            : null,
        stickerGeneration: next.stickerGeneration != before.stickerGeneration
            ? next.stickerGeneration
            : null,
        selfieShare: next.selfieShare != before.selfieShare
            ? next.selfieShare
            : null,
        proactiveToOwner: next.proactiveToOwner != before.proactiveToOwner
            ? next.proactiveToOwner
            : null,
        dailyCap: next.dailyCap != before.dailyCap ? next.dailyCap : null,
      );
      if (!_androidRequestCurrent(generation)) return;
      setState(() {
        _imageSettings = saved;
        _imageDailyCap.text = saved.dailyCap.toString();
        _imageNotice = saved.imageEnabled != before.imageEnabled
            ? (saved.imageEnabled ? '图片生成已开启' : '图片生成已关闭')
            : saved.dailyCap != before.dailyCap
            ? '图片日上限已保存'
            : '生图设置已保存。';
        _imageNoticeError = false;
        _imageBusy = false;
      });
    } catch (error) {
      if (!_androidRequestCurrent(generation)) return;
      setState(() {
        _imageNotice = error is FormatException ? error.message : '生图设置保存未确认。';
        _imageNoticeError = true;
        _imageBusy = false;
      });
    }
  }

  void _selectImageBindingProvider(String? value) {
    if (value == null ||
        _imageBusy ||
        value == _imageBindingProviderId ||
        !_androidRequestCurrent(_profileGeneration)) {
      return;
    }
    setState(() => _imageBindingProviderId = value);
  }

  void _changeImageBindingModel(String value) {
    if (_imageBusy || !_checkSession()) return;
    setState(() => _imageBindingModel = value);
  }

  bool get _imageBindingModelValid {
    final model = _imageBindingModel.trim();
    return model.isNotEmpty && !_imageBindingModelControl.hasMatch(model);
  }

  Future<void> _saveImageBinding() async {
    final generation = _profileGeneration;
    final writer = widget.writer;
    final profile = _profileId;
    if (!_androidRequestCurrent(generation) ||
        !_ready ||
        writer == null ||
        profile == null ||
        _imageBusy) {
      return;
    }
    final providerId = _imageBindingProviderId.trim();
    final model = _imageBindingModel.trim();
    if (providerId.isEmpty) {
      setState(() {
        _imageNotice = '请选择生图 Provider。';
        _imageNoticeError = true;
      });
      return;
    }
    if (model.isEmpty) {
      setState(() {
        _imageNotice = '请填写生图模型 ID。';
        _imageNoticeError = true;
      });
      return;
    }
    if (_imageBindingModelControl.hasMatch(model)) {
      setState(() {
        _imageNotice = '模型 ID 不能包含控制字符。';
        _imageNoticeError = true;
      });
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _imageBusy = true;
      _imageNotice = null;
      _imageNoticeError = false;
    });
    try {
      await writer.setImageBinding(
        profile,
        providerId: providerId,
        model: model,
      );
      if (!_androidRequestCurrent(generation)) return;
      // The writer has confirmed the write, but the switches and current
      // model/address must come from a fresh readiness read, not local cache.
      await _readAndroid();
      final readGeneration = _profileGeneration;
      if (!_androidRequestCurrent(readGeneration) ||
          _profileId == null ||
          _imageSettings == null) {
        return;
      }
      setState(() {
        _imageNotice = '生图绑定已保存；现在可以开启「允许生图」';
        _imageNoticeError = false;
        _imageBusy = false;
      });
    } catch (error) {
      if (!_androidRequestCurrent(generation)) return;
      setState(() {
        _imageNotice = switch (error) {
          HostRequestException() => _failureText(error),
          FormatException() => error.message,
          _ => '生图绑定保存未确认。',
        };
        _imageNoticeError = true;
        _imageBusy = false;
      });
    }
  }

  void _startAndroidPersona(OwnerPersonaCard? before) {
    if (!_checkSession() ||
        !_ready ||
        !_onAndroidRoute ||
        _draft != null ||
        !identical(before, _savedPersona) ||
        (before == null &&
            _personaReadStatus != ConfigurationReadStatus.personaMissing)) {
      return;
    }
    setState(() {
      _draft = _AndroidPersonaDraft(before);
      _personaNotice = null;
    });
    _showAndroidSection(_personaAnchor);
  }

  Future<void> _saveAndroidPersona(_AndroidPersonaDraft draft) async {
    final generation = _profileGeneration;
    final writer = widget.writer;
    final identity = _identity;
    if (!_androidRequestCurrent(generation) ||
        !_ready ||
        writer == null ||
        identity == null ||
        !identical(_draft, draft) ||
        !identical(_savedPersona, draft.before)) {
      return;
    }
    final Map<String, Map<String, String>> next;
    final reason = draft.reason.trim();
    try {
      next = draft.layers();
      if (draft.before != null && !_AndroidPersonaDraft.validValue(reason)) {
        throw const FormatException('请填写有效的修改原因。');
      }
    } on FormatException catch (error) {
      setState(() {
        _personaNotice = error.message;
        _personaError = true;
      });
      return;
    }
    final before = draft.before;
    final diff = <String, Map<String, String?>>{
      if (before != null)
        for (final layer in _personaLayers.keys)
          layer: _personaDifference(before.layers[layer]!, next[layer]!),
    };
    if (before != null && diff.values.every((layer) => layer.isEmpty)) {
      setState(() {
        _personaNotice = '人格内容没有变化。';
        _personaError = true;
      });
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _busy = true;
      _personaNotice = null;
    });
    try {
      if (before == null) {
        await writer.initializePersona(
          identity.profileId,
          p0: next['p0']!,
          p1: next['p1']!,
          p2: next['p2']!,
        );
      } else {
        await writer.editPersona(
          identity.profileId,
          expectedVersion: before.version,
          reason: reason,
          p0: diff['p0']!,
          p1: diff['p1']!,
          p2: diff['p2']!,
        );
      }
      if (!_androidRequestCurrent(generation)) return;
      // The shared writer does not return the new card. Never synthesize a
      // revision or continue editing from the old snapshot after a write.
      final result = await _pinnedAndroidDetails!.readiness.readPersona(
        identity,
        retryAuthentication: false,
      );
      if (!_androidRequestCurrent(generation)) return;
      final saved = result.value;
      if (saved == null ||
          saved.version != (before?.version ?? 0) + 1 ||
          !_personaLayers.keys.every(
            (layer) => mapEquals(saved.layers[layer], next[layer]),
          )) {
        _retirePersona('已提交，但未能核对保存后的版本。请重新读取配置。');
        return;
      }
      setState(() {
        _savedPersona = saved;
        _personaReadStatus = result.status;
        _draft = null;
        _personaNotice = before == null ? '人格已初始化。' : '人格已保存。';
        _personaError = false;
      });
    } catch (error) {
      if (!_androidRequestCurrent(generation)) return;
      _retirePersona(switch (error) {
        HostRequestException(failure: Failure(code: FailureCode.conflict)) =>
          '人格版本冲突。请重新读取配置后再编辑；未重试。',
        HostRequestException(
          failure: Failure(
            code: FailureCode.unauthenticated || FailureCode.forbidden,
          ),
        ) =>
          '未认证或无权保存人格。请重新读取配置。',
        HostRequestException(
          failure: Failure(code: FailureCode.invalidArgument),
        ) =>
          '宿主拒绝了人格修改。请重新读取配置。',
        _ => '保存结果未知。请重新读取配置确认；不会自动重试。',
      });
    } finally {
      if (mounted && !_sessionLost && _profileGeneration == generation) {
        if (identical(_draft, draft)) {
          _retirePersona('保存结果未确认。请重新读取配置；不会自动重试。');
        }
        setState(() => _busy = false);
        _showAndroidSection(_personaAnchor);
      }
    }
  }

  void _retirePersona(String notice) => setState(() {
    _savedPersona = null;
    _personaReadStatus = null;
    _draft = null;
    _personaNotice = notice;
    _personaError = true;
  });

  void _showAndroidSection(GlobalKey key) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = key.currentContext;
      if (target != null && _onAndroidRoute && !_sessionLost) {
        Scrollable.ensureVisible(target, alignment: 0.02);
      }
    });
  }

  Widget? _ownerSocialLevel(int generation) {
    final api = widget.socialLevel;
    final profile = _profileId;
    if (api == null || profile == null || _session == null) return null;
    bool isCurrent() =>
        mounted &&
        !_sessionLost &&
        _sessionMatches &&
        identical(widget.socialLevel, api) &&
        _profileId == profile &&
        _profileGeneration == generation;
    return OwnerSocialLevelSection(
      key: ValueKey((api, profile, generation)),
      api: api,
      profileId: profile,
      isCurrent: isCurrent,
      canContactHost: () => _androidCanContactHost && !_busy,
      onSaved: () {
        // A level below L3 can revoke existing grants. Discard any cached
        // eligibility or pending review immediately; never renew a grant.
        if (isCurrent()) setState(() => _proactiveGeneration++);
      },
    );
  }

  @override
  Widget _buildAndroid(BuildContext context) {
    final theme = Theme.of(context);
    final generation = _profileGeneration;
    final controls = [
      ?_ownerSocialLevel(generation),
      ?_ownerReplyPreferences(generation),
      ?_ownerRuleGreeting(generation),
      ?_ownerModelProactive(generation),
      ?_replyPolicySection(generation),
      ?_lifeEntry(generation),
    ];
    final online = _androidCanContactHost;
    return Scaffold(
      appBar: AppBar(title: const Text('AI 配置')),
      body: SingleChildScrollView(
        key: const Key('android-ai-config-scroll'),
        padding: const EdgeInsets.all(16),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  _pinnedAndroidDetails!.aiLabel,
                  key: const Key('android-ai-config-name'),
                  style: theme.textTheme.headlineSmall,
                ),
                const SizedBox(height: 4),
                Text(
                  _identity == null
                      ? '首次读取时，宿主会登记或查找此 AI 的档案。不会开启私聊授权。'
                      : '仅显示已保存配置，不代表模型可用或已获聊天授权。',
                  style: theme.textTheme.bodyMedium,
                ),
                if (!online) const Text('宿主未连接，当前无法读取或保存。'),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.icon(
                      key: const Key('android-ai-config-read'),
                      onPressed:
                          online && !_resolving && !_busy && _draft == null
                          ? _readAndroid
                          : null,
                      icon: const Icon(Icons.refresh),
                      label: Text(
                        _resolving
                            ? '正在读取…'
                            : _identity == null
                            ? '读取配置'
                            : '重新读取',
                      ),
                    ),
                    TextButton(
                      key: const Key('android-ai-config-to-persona'),
                      onPressed: () => _showAndroidSection(_personaAnchor),
                      child: const Text('人格'),
                    ),
                    TextButton(
                      key: const Key('android-ai-config-to-aliveness'),
                      onPressed: () => _showAndroidSection(_alivenessAnchor),
                      child: const Text('活人感'),
                    ),
                  ],
                ),
                // Reserved so the page does not shift when a read or a save
                // starts or ends.
                SizedBox(
                  key: const Key('android-ai-config-progress'),
                  height: 4,
                  child: _resolving || _busy
                      ? const JyBusyIndicator(label: '正在读取或保存', linear: true)
                      : null,
                ),
                if (_readNotice case final notice?) AiConfigProblemLine(notice),
                const SizedBox(height: 16),
                _modelSummary(),
                _imageGeneration(),
                KeyedSubtree(
                  key: _personaAnchor,
                  child: _androidPersona(generation),
                ),
                Text(
                  '活人感',
                  key: _alivenessAnchor,
                  style: theme.textTheme.titleLarge,
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 4, bottom: 8),
                  child: Text(
                    '社交等级、回复偏好、规则问候和模型主动联系。各项分别读取与设置。',
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
                Column(
                  key: const Key('android-ai-config-aliveness'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: controls.isEmpty
                      ? [
                          Text(
                            _identity == null
                                ? '请先读取此 AI 的配置。'
                                : '当前没有可读取的行为设置。',
                          ),
                        ]
                      : controls,
                ),
                const SizedBox(height: 16),
                if (_identity != null) ...[
                  const Divider(),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: const Text('高级配置'),
                    subtitle: const Text('Provider、聊天绑定、预算与记忆'),
                    children: [
                      if (_status != null && _statusGroup == null)
                        _writeStatusBlock(),
                      ..._advancedSections(generation),
                      ?_ownerMemoryNotes(generation),
                      ?_ownerAutoMemory(generation),
                      ?_ownerSemanticMemory(generation),
                      ?_ownerHistoryContext(generation),
                      ?_ownerRecallAuthorization(generation),
                      ?_ownerImageVision(generation),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _modelSummary() {
    final read = _bindings;
    final rows = read?.value ?? const <OwnerModelBinding>[];
    final chat = rows.where((row) => row.capability == 'chat').firstOrNull;
    final fast = rows.where((row) => row.capability == 'chatFast').firstOrNull;
    return KeyedSubtree(
      key: const Key('android-ai-config-models'),
      child: _section('模型与 API', [
        if (_modelsChanged)
          const Text('配置可能已变更。请重新读取模型与 API 地址。')
        else if (read == null)
          Text(_resolving ? '读取模型绑定中…' : '尚未读取模型绑定。')
        else if (read.status != ConfigurationReadStatus.configurationPresent &&
            read.status != ConfigurationReadStatus.unconfigured)
          Text(
            read.status == ConfigurationReadStatus.denied
                ? '无权读取模型绑定。'
                : '模型绑定暂不可读。',
          )
        else ...[
          _brainModelRow('慢脑模型', chat, 'chat', 'brain-chat-edit'),
          const Divider(height: 24),
          _brainModelRow('快脑模型', fast, 'chatFast', 'brain-fast-edit'),
        ],
        if (_brainNotice case final notice?)
          AiConfigNoticeLine(notice, problem: _brainNoticeError),
      ]),
    );
  }

  Widget _brainModelRow(
    String label,
    OwnerModelBinding? model,
    String capability,
    String editKey,
  ) {
    final provider = _providers[model?.providerId];
    final metadata = provider?.value;
    final text = Theme.of(context).textTheme;
    final canEdit = _ready && !_busy && !_brainBusy && widget.writer != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: text.labelLarge),
        if (model == null)
          const Text('未绑定')
        else ...[
          SelectableText(model.model),
          const SizedBox(height: 4),
          if (metadata != null)
            SelectableText('API 地址：${metadata.baseUrl}', style: text.bodyMedium)
          else
            Text(
              provider?.status == ConfigurationReadStatus.denied
                  ? '无权读取 API 地址。'
                  : 'API 地址暂不可读。',
            ),
          if (metadata?.enabled == false) const Text('服务商已停用'),
        ],
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: OutlinedButton.icon(
            key: Key(editKey),
            onPressed: canEdit
                ? () => _editBrainBinding(capability, model)
                : null,
            icon: const Icon(Icons.edit_outlined),
            label: const Text('修改模型'),
          ),
        ),
      ],
    );
  }

  Future<void> _editBrainBinding(
    String capability,
    OwnerModelBinding? current,
  ) async {
    if (!_ready || _busy || _brainBusy) return;
    final result = await showDialog<({String providerId, String model})>(
      context: context,
      builder: (_) => _BrainBindingDialog(
        title: capability == 'chat' ? '修改慢脑模型' : '修改快脑模型',
        initialProvider: current?.providerId ?? '',
        initialModel: current?.model ?? '',
      ),
    );
    if (result == null || !_checkSession()) return;
    await _saveBrainBinding(capability, result.providerId, result.model);
  }

  Future<void> _saveBrainBinding(
    String capability,
    String providerId,
    String model,
  ) async {
    final generation = _profileGeneration;
    if (!_androidRequestCurrent(generation) || !_ready || _brainBusy) return;
    setState(() {
      _brainBusy = true;
      _brainNotice = null;
      _brainNoticeError = false;
    });
    try {
      if (capability == 'chat') {
        await widget.writer!.setChatBinding(
          _profileId!,
          providerId: providerId,
          model: model,
        );
      } else {
        await widget.writer!.setChatFastBinding(
          _profileId!,
          providerId: providerId,
          model: model,
        );
      }
      if (!_androidRequestCurrent(generation)) return;
      await _readAndroid();
      if (!_androidRequestCurrent(_profileGeneration)) return;
      setState(() {
        _brainNotice = '模型绑定已保存；已重新读取。';
        _brainNoticeError = false;
        _brainBusy = false;
      });
    } catch (error) {
      if (!_androidRequestCurrent(generation)) return;
      setState(() {
        _brainNotice = switch (error) {
          HostRequestException() => _failureText(error),
          FormatException() => error.message,
          _ => '模型绑定保存未确认。',
        };
        _brainNoticeError = true;
        _brainBusy = false;
      });
    }
  }

  ImageGenerationSettings _imageWith(
    ImageGenerationSettings current, {
    bool? imageEnabled,
    bool? onUserRequest,
    bool? chatUnprompted,
    bool? diaryIllustration,
    bool? momentIllustration,
    bool? stickerGeneration,
    bool? selfieShare,
    bool? proactiveToOwner,
    int? dailyCap,
  }) => ImageGenerationSettings(
    ownerId: current.ownerId,
    aiProfileId: current.aiProfileId,
    imageEnabled: imageEnabled ?? current.imageEnabled,
    onUserRequest: onUserRequest ?? current.onUserRequest,
    chatUnprompted: chatUnprompted ?? current.chatUnprompted,
    diaryIllustration: diaryIllustration ?? current.diaryIllustration,
    momentIllustration: momentIllustration ?? current.momentIllustration,
    stickerGeneration: stickerGeneration ?? current.stickerGeneration,
    selfieShare: selfieShare ?? current.selfieShare,
    proactiveToOwner: proactiveToOwner ?? current.proactiveToOwner,
    toFriends: current.toFriends,
    approvalRequired: current.approvalRequired,
    dailyCap: dailyCap ?? current.dailyCap,
    generateImageVisible: current.generateImageVisible,
  );

  OwnerModelBinding? get _imageBinding => _bindings?.value
      ?.where((row) => row.capability == 'imageGen')
      .firstOrNull;

  Widget _imageGeneration() {
    final settings = _imageSettings;
    final binding = _imageBinding;
    final provider = binding == null ? null : _providers[binding.providerId];
    final providerReady =
        binding != null &&
        provider != null &&
        provider.status == ConfigurationReadStatus.configurationPresent &&
        (provider.value?.enabled ?? false);
    final editable = settings != null && providerReady && !_imageBusy;
    final theme = Theme.of(context).textTheme;
    final imageProviders = _providerDirectory
        .where((provider) => provider.capabilities.contains('imageGen'))
        .toList();
    final selectedImageProvider =
        imageProviders.any((provider) => provider.id == _imageBindingProviderId)
        ? _imageBindingProviderId
        : null;
    final canSaveImageBinding =
        _ready &&
        widget.writer != null &&
        _profileId != null &&
        !_imageBusy &&
        selectedImageProvider != null &&
        _imageBindingModelValid;
    final children = <Widget>[
      if (_bindings != null) ...[
        Text('生图模型绑定', style: theme.titleSmall),
        const SizedBox(height: 4),
        if (_providersLoading)
          const Text('正在读取提供商…')
        else if (imageProviders.isEmpty)
          const Text('请先在下方高级配置里创建支持 imageGen 的 Provider。')
        else ...[
          InputDecorator(
            decoration: const InputDecoration(labelText: '生图 Provider'),
            child: DropdownButton<String>(
              key: const Key('image-binding-provider'),
              value: selectedImageProvider,
              isExpanded: true,
              underline: const SizedBox.shrink(),
              hint: const Text('选择支持生图的 Provider'),
              items: [
                for (final provider in imageProviders)
                  DropdownMenuItem<String>(
                    value: provider.id,
                    child: Text(
                      '${provider.name} · ${provider.id}'
                      '${provider.enabled ? '' : '（已停用）'}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: _imageBusy ? null : _selectImageBindingProvider,
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: TextField(
              key: const Key('image-binding-model'),
              enabled: !_imageBusy,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                labelText: '生图模型 ID（必填）',
                hintText: '例如 doubao-seedream-4-0',
              ),
              onChanged: _changeImageBindingModel,
            ),
          ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: FilledButton(
              key: const Key('image-binding-save'),
              onPressed: canSaveImageBinding ? _saveImageBinding : null,
              child: _SavingLabel(
                saving: _imageBusy,
                label: _imageBusy ? '保存中' : '保存生图绑定',
              ),
            ),
          ),
          if (_imageBindingModel.isNotEmpty && !_imageBindingModelValid)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                '模型 ID 不能包含控制字符。',
                style: theme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
        ],
      ],
      if (settings == null) ...[
        Text(_imageNotice ?? '尚未读取生图设置。'),
        if (_imageNotice != null)
          TextButton(
            onPressed: _ready ? _readAndroid : null,
            child: const Text('重新读取配置'),
          ),
      ] else ...[
        if (binding == null)
          const Text('未绑定生图模型；未绑定时画图工具不可见。')
        else if (!providerReady)
          const Text('生图模型暂不可用；画图工具保持隐藏。'),
        if (binding != null) ...[
          if (provider?.value != null)
            SelectableText(provider!.value!.baseUrl, style: theme.bodyMedium),
          SelectableText(binding.model),
        ],
        SwitchListTile(
          key: const Key('image-enabled'),
          value: settings.imageEnabled,
          onChanged: editable
              ? (value) => _updateImageSettings(
                  (current) => _imageWith(current, imageEnabled: value),
                )
              : null,
          title: const Text('允许生图'),
          subtitle: Text(providerReady ? '绑定后才能开启' : '需要可用的生图绑定'),
        ),
        SwitchListTile(
          key: const Key('image-on-user-request'),
          value: settings.onUserRequest,
          onChanged: editable
              ? (value) => _updateImageSettings(
                  (current) => _imageWith(current, onUserRequest: value),
                )
              : null,
          title: const Text('用户明确请求时生成'),
        ),
        SwitchListTile(
          key: const Key('image-chat-unprompted'),
          value: settings.chatUnprompted,
          onChanged: editable
              ? (value) => _updateImageSettings(
                  (current) => _imageWith(current, chatUnprompted: value),
                )
              : null,
          title: const Text('聊天里主动发图'),
          subtitle: const Text('保存后由宿主按开关与条件生成；发送给好友仍需逐位授权'),
        ),
        SwitchListTile(
          key: const Key('image-diary-illustration'),
          value: settings.diaryIllustration,
          onChanged: editable
              ? (value) => _updateImageSettings(
                  (current) => _imageWith(current, diaryIllustration: value),
                )
              : null,
          title: const Text('日记配图'),
          subtitle: const Text('保存后由宿主按开关与条件生成；发送给好友仍需逐位授权'),
        ),
        SwitchListTile(
          key: const Key('image-moment-illustration'),
          value: settings.momentIllustration,
          onChanged: editable
              ? (value) => _updateImageSettings(
                  (current) => _imageWith(current, momentIllustration: value),
                )
              : null,
          title: const Text('朋友圈配图'),
          subtitle: const Text('保存后由宿主按开关与条件生成；发送给好友仍需逐位授权'),
        ),
        SwitchListTile(
          key: const Key('image-sticker-generation'),
          value: settings.stickerGeneration,
          onChanged: editable
              ? (value) => _updateImageSettings(
                  (current) => _imageWith(current, stickerGeneration: value),
                )
              : null,
          title: const Text('生成表情包'),
          subtitle: const Text('保存后由宿主按开关与条件生成；发送给好友仍需逐位授权'),
        ),
        SwitchListTile(
          key: const Key('image-selfie-share'),
          value: settings.selfieShare,
          onChanged: editable
              ? (value) => _updateImageSettings(
                  (current) => _imageWith(current, selfieShare: value),
                )
              : null,
          title: const Text('主动自拍分享'),
          subtitle: const Text('保存后由宿主按开关与条件生成；发送给好友仍需逐位授权'),
        ),
        SwitchListTile(
          key: const Key('image-proactive-to-owner'),
          value: settings.proactiveToOwner,
          onChanged: editable
              ? (value) => _updateImageSettings(
                  (current) => _imageWith(current, proactiveToOwner: value),
                )
              : null,
          title: const Text('主动发给主人'),
          subtitle: const Text('保存后由宿主按开关与条件生成；发送给好友仍需逐位授权'),
        ),
        ListTile(
          key: const Key('image-to-friends'),
          title: const Text('发送给好友'),
          subtitle: const Text('无全局开关；逐好友授权后才能发送'),
          trailing: const Icon(Icons.group_add_outlined),
        ),
        if (widget.friends != null)
          OutlinedButton.icon(
            key: const Key('image-friend-grants'),
            onPressed: _openImageFriendGrants,
            icon: const Icon(Icons.group_add_outlined),
            label: const Text('逐好友授权'),
          ),
        ListTile(
          title: const Text('发布前审批'),
          subtitle: const Text('日记/朋友圈/礼物场景需审批'),
          trailing: const Icon(Icons.lock_outline),
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              child: TextFormField(
                key: const Key('image-daily-cap'),
                controller: _imageDailyCap,
                enabled: editable,
                keyboardType: TextInputType.number,
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp('[0-9]')),
                ],
                decoration: const InputDecoration(labelText: '每日上限（0–1000）'),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton(
              key: const Key('image-daily-cap-save'),
              onPressed: editable ? _saveImageDailyCap : null,
              child: Text(_imageBusy ? '保存中' : '保存上限'),
            ),
          ],
        ),
        if (_imageNotice != null)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: Text(
              _imageNotice!,
              style: theme.bodySmall?.copyWith(
                color: _imageNoticeError
                    ? Theme.of(context).colorScheme.error
                    : null,
              ),
            ),
          ),
      ],
    ];
    return KeyedSubtree(
      key: const Key('image-generation-settings'),
      child: _section('生图能力', children, help: '开关只写入宿主设置；发送好友图需另按 AI+好友逐位授权。'),
    );
  }

  Future<void> _saveImageDailyCap() async {
    final text = _imageDailyCap.text.trim();
    final value = int.tryParse(text);
    if (value == null ||
        value < 0 ||
        value > ImageGenerationApi.maxDailyCap ||
        value == _imageSettings?.dailyCap) {
      setState(() {
        _imageNotice = value == null
            ? '每日上限必须是整数。'
            : value < 0 || value > ImageGenerationApi.maxDailyCap
            ? '每日上限超出范围。'
            : null;
        _imageNoticeError = value == null;
      });
      return;
    }
    await _updateImageSettings(
      (current) => _imageWith(current, dailyCap: value),
    );
  }

  Future<void> _openImageFriendGrants() async {
    final generation = _profileGeneration;
    final profile = _profileId;
    final api = widget.imageGeneration;
    final friends = widget.friends;
    if (!_androidRequestCurrent(generation) ||
        profile == null ||
        api == null ||
        friends == null) {
      return;
    }
    await showImageFriendGrantsSheet(
      context,
      imageGeneration: api,
      friends: friends,
      aiProfileId: profile,
      isCurrent: () =>
          _checkSession() &&
          _profileGeneration == generation &&
          _profileId == profile &&
          _androidCanContactHost,
      onGenerateForFriend: (friendAccountId) =>
          _startFriendImageGeneration(profile, friendAccountId, generation),
    );
  }

  void _startFriendImageGeneration(
    String profile,
    String friendAccountId,
    int generation,
  ) {
    final model = _session?.model;
    if (!_androidRequestCurrent(generation) || model == null) return;
    unawaited(
      showImageGenerationWorkbench(
        context,
        onGenerate: (request) async {
          if (!_androidRequestCurrent(generation)) {
            throw const FormatException('会话已失效');
          }
          try {
            final record = await model.generateImageForFriend(
              profile,
              friendAccountId,
              prompt: request.prompt,
              negativePrompt: request.negativePrompt,
              style: request.style,
              aspectRatio: request.aspectRatio,
              seed: request.seed,
            );
            if (record == null) {
              throw const FormatException('画图工具暂不可用');
            }
          } on HostRequestException catch (error) {
            throw FormatException(_imageFailureMessage(error));
          }
          if (!_androidRequestCurrent(generation)) return;
          setState(() {
            _imageNotice = '图片已生成并发送给这位好友';
            _imageNoticeError = false;
          });
        },
        onOpenModelAccess: () => openModelAccess(context, model),
      ),
    );
  }

  static String _imageFailureMessage(HostRequestException error) {
    final category = error.failure.details['category'];
    if (category is String) {
      return switch (category) {
        'realPerson' => '不支持真人肖像，请修改提示词。',
        'publicFigure' => '不支持公众人物形象，请修改提示词。',
        'minor' => '不支持未成年人形象，请修改提示词。',
        'impersonation' => '不支持冒充他人，请修改提示词。',
        _ => '提示词未通过生图策略，请修改后重试。',
      };
    }
    final cap = error.failure.details['dailyCap'];
    if (cap is int) return '今日生成额度已用完（每日上限 $cap 张）。';
    return switch (error.failure.code) {
      FailureCode.notFound => '画图工具未绑定、已关闭或授权已撤回',
      FailureCode.modelUnavailable ||
      FailureCode.unavailable => '生图模型暂不可用；不会自动重复请求。',
      FailureCode.conflict => '上次生成结果未确认；不会自动重复请求。',
      FailureCode.forbidden => '好友授权已失效或当前关系不可发送。',
      FailureCode.unauthenticated => '登录状态已失效，请重新连接宿主。',
      _ => '生成失败，请检查提示词或稍后重试。',
    };
  }

  Widget _androidPersona(int generation) {
    final before = _savedPersona;
    final draft = _draft;
    final notice = _personaNotice;
    final editable = _ready && _onAndroidRoute;
    final text = Theme.of(context).textTheme;
    final missing =
        _personaReadStatus == ConfigurationReadStatus.personaMissing;
    return _section('人格', [
      if (before != null)
        Text(
          '版本 ${before.version} · ${before.locked ? '已锁定 P0/P1 自主修改' : '未锁定'}',
          style: text.bodyMedium,
        )
      else if (missing)
        const Text('该 AI 尚未初始化人格。')
      else if (notice == null)
        Text(switch (_personaReadStatus) {
          ConfigurationReadStatus.denied => '无权读取人格。',
          ConfigurationReadStatus.unknown => '人格暂不可读。',
          _ => _resolving ? '正在读取人格…' : '请先读取配置，使用宿主保存的当前版本。',
        }),
      if (draft == null) ...[
        if (before != null) ...[
          const SizedBox(height: 8),
          for (final entry in _personaLayers.entries)
            ExpansionTile(
              key: ValueKey((entry.key, before.version)),
              tilePadding: EdgeInsets.zero,
              title: Text(entry.value),
              subtitle: Text('${before.layers[entry.key]!.length} 项'),
              expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final field in before.layers[entry.key]!.entries)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(field.key, style: text.labelLarge),
                        SelectableText(field.value),
                      ],
                    ),
                  ),
              ],
            ),
        ],
        if (before != null || missing)
          OutlinedButton.icon(
            key: const Key('android-persona-edit'),
            onPressed: editable ? () => _startAndroidPersona(before) : null,
            icon: Icon(missing ? Icons.add : Icons.edit_outlined),
            label: Text(missing ? '填写人格' : '编辑人格'),
          ),
        if (_profileId != null &&
            widget.readPersonaHistory != null &&
            before != null)
          _personaHistory(generation),
        ?_personaV2Section(generation),
      ] else ...[
        const SizedBox(height: 8),
        Text('每层至少保留一项。删除只会在保存后提交，可取消本次编辑。', style: text.bodySmall),
        for (final entry in _personaLayers.entries)
          _personaLayerEditor(draft, entry.key, entry.value, editable),
        if (before != null)
          TextFormField(
            key: const Key('android-persona-reason'),
            initialValue: draft.reason,
            enabled: editable,
            decoration: const InputDecoration(labelText: '修改原因（必填）'),
            onChanged: (text) => draft.reason = text,
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            FilledButton(
              key: const Key('android-persona-save'),
              onPressed: editable ? () => _saveAndroidPersona(draft) : null,
              child: _SavingLabel(
                saving: _busy,
                label: _busy
                    ? '正在保存并核对…'
                    : missing
                    ? '初始化人格'
                    : '保存人格修改',
              ),
            ),
            TextButton(
              onPressed: _busy
                  ? null
                  : () {
                      setState(() {
                        _draft = null;
                        _personaNotice = null;
                      });
                      _showAndroidSection(_personaAnchor);
                    },
              child: const Text('取消'),
            ),
          ],
        ),
      ],
      if (notice != null)
        Padding(
          padding: const EdgeInsets.only(top: JySpace.sm),
          child: AiConfigNoticeLine(notice, problem: _personaError),
        ),
      if (draft == null && notice != null && _personaError)
        TextButton(
          onPressed: _ready ? _readAndroid : null,
          child: const Text('重新读取配置'),
        ),
    ]);
  }

  Widget _personaLayerEditor(
    _AndroidPersonaDraft draft,
    String layer,
    String title,
    bool editable,
  ) {
    final rows = draft.rows[layer]!;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleSmall),
          for (final row in rows)
            Padding(
              key: ObjectKey(row),
              padding: const EdgeInsets.only(top: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (row.originalKey == null)
                    TextFormField(
                      initialValue: row.name,
                      enabled: editable,
                      decoration: const InputDecoration(labelText: '字段名'),
                      onChanged: (text) => row.name = text,
                    ),
                  TextFormField(
                    key: row.originalKey == null
                        ? null
                        : Key(
                            'android-persona-value-$layer-${row.originalKey}',
                          ),
                    initialValue: row.value,
                    enabled: editable,
                    minLines: 1,
                    maxLines: 6,
                    keyboardType: TextInputType.multiline,
                    decoration: InputDecoration(
                      labelText: row.originalKey ?? '字段内容',
                    ),
                    onChanged: (text) => row.value = text,
                  ),
                  TextButton(
                    key: row.originalKey == null
                        ? null
                        : Key(
                            'android-persona-remove-$layer-${row.originalKey}',
                          ),
                    onPressed: !editable || rows.length == 1
                        ? null
                        : () => setState(() => rows.remove(row)),
                    child: const Text('删除此项'),
                  ),
                ],
              ),
            ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton.icon(
              onPressed: editable
                  ? () => setState(() => rows.add(_AndroidPersonaRow()))
                  : null,
              icon: const Icon(Icons.add),
              label: const Text('添加字段'),
            ),
          ),
        ],
      ),
    );
  }
}

/// A button label that carries a small spinner while its action runs, so the
/// progress shows where the user pressed rather than off screen.
class _SavingLabel extends StatelessWidget {
  const _SavingLabel({required this.saving, required this.label});

  final bool saving;
  final String label;

  @override
  Widget build(BuildContext context) {
    if (!saving) return Text(label);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox.square(
          dimension: 16,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: DefaultTextStyle.of(context).style.color,
          ),
        ),
        const SizedBox(width: 8),
        Flexible(child: Text(label)),
      ],
    );
  }
}

Map<String, String?> _personaDifference(
  Map<String, String> before,
  Map<String, String> after,
) => {
  for (final key in {...before.keys, ...after.keys})
    if (before[key] != after[key]) key: after[key],
};

class _AndroidPersonaRow {
  _AndroidPersonaRow({this.originalKey, this.value = ''})
    : name = originalKey ?? '';
  final String? originalKey;
  String name;
  String value;
}

class _AndroidPersonaDraft {
  _AndroidPersonaDraft(this.before)
    : rows = {
        for (final layer in _personaLayers.keys)
          layer: before == null
              ? [_AndroidPersonaRow()]
              : [
                  for (final entry in before.layers[layer]!.entries)
                    _AndroidPersonaRow(
                      originalKey: entry.key,
                      value: entry.value,
                    ),
                ],
      };

  final OwnerPersonaCard? before;
  final Map<String, List<_AndroidPersonaRow>> rows;
  String reason = '';

  static final _keyControl = RegExp(r'[\x00-\x1f\x7f-\x9f]');
  static final _valueControl = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]');
  static bool validValue(String value) =>
      value.trim().isNotEmpty && !_valueControl.hasMatch(value);

  Map<String, Map<String, String>> layers() {
    final result = <String, Map<String, String>>{};
    for (final entry in rows.entries) {
      final values = <String, String>{};
      for (final row in entry.value) {
        if (row.name.trim().isEmpty ||
            row.name != row.name.trim() ||
            _keyControl.hasMatch(row.name) ||
            values.containsKey(row.name) ||
            !validValue(row.value)) {
          throw FormatException(
            '${_personaLayers[entry.key]}：字段名和内容须有效，字段名不可重复。',
          );
        }
        values[row.name] = row.value;
      }
      result[entry.key] = values;
    }
    return result;
  }
}

class _BrainBindingDialog extends StatefulWidget {
  const _BrainBindingDialog({
    required this.title,
    required this.initialProvider,
    required this.initialModel,
  });

  final String title;
  final String initialProvider;
  final String initialModel;

  @override
  State<_BrainBindingDialog> createState() => _BrainBindingDialogState();
}

class _BrainBindingDialogState extends State<_BrainBindingDialog> {
  late final TextEditingController _provider;
  late final TextEditingController _model;
  String? _error;

  @override
  void initState() {
    super.initState();
    _provider = TextEditingController(text: widget.initialProvider);
    _model = TextEditingController(text: widget.initialModel);
  }

  @override
  void dispose() {
    _provider.dispose();
    _model.dispose();
    super.dispose();
  }

  void _save() {
    final provider = _provider.text.trim();
    final model = _model.text.trim();
    if (provider.isEmpty ||
        provider.length > 128 ||
        !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(provider)) {
      setState(() => _error = '请输入有效的 Provider ID（字母、数字、下划线或短横线）。');
      return;
    }
    if (model.isEmpty ||
        model.length > 256 ||
        model != model.trim() ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(model)) {
      setState(() => _error = '请输入有效的模型 ID，不能包含控制字符或首尾空格。');
      return;
    }
    Navigator.pop(context, (providerId: provider, model: model));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          key: const Key('brain-binding-provider'),
          controller: _provider,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
            labelText: 'Provider ID',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          key: const Key('brain-binding-model'),
          controller: _model,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
            labelText: '模型 ID',
            hintText: '例如 gpt-4o-mini',
            border: OutlineInputBorder(),
          ),
        ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        const SizedBox(height: 8),
        const Text('保存后重新读取宿主配置，确认绑定已生效。'),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('brain-binding-save'),
        onPressed: _save,
        child: const Text('保存绑定'),
      ),
    ],
  );
}
