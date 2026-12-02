import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../ui/ui.dart';
import 'profile_avatar.dart';
import 'profile_preferences.dart';

/// 个人资料页面：真实的账号身份 + 只存在本机的昵称、签名和头像。
///
/// 宿主目前没有个人资料或头像接口，所以这里不读取、也不伪造服务器上的
/// 昵称/邮箱/手机号。可编辑的三项只写入本机加密设置，页面明确说明它们
/// 不会同步给宿主或好友。作为普通页面由设置页推入（AppBar 自带返回）。
class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key, required this.model});

  /// The shell view model that owns the real session state and local prefs.
  final ShellViewModel model;

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  late final TextEditingController _nameController;
  late final TextEditingController _signatureController;
  String? _nameError;
  String? _signatureError;
  String? _saveError;
  bool _savingProfile = false;

  ShellViewModel get _model => widget.model;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: _model.profileDisplayName);
    _signatureController = TextEditingController(text: _model.profileSignature);
  }

  @override
  void didUpdateWidget(ProfileScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.model, widget.model)) {
      _nameController.text = widget.model.profileDisplayName;
      _signatureController.text = widget.model.profileSignature;
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _signatureController.dispose();
    super.dispose();
  }

  /// The name shown when no local override is stored: the connected account
  /// id when it fits the same 24-character bound, otherwise 「我」.
  String get _defaultDisplayName {
    final String account = _model.connectedAccountId?.trim() ?? '';
    if (account.isEmpty) {
      return '我';
    }
    return account.characters.length <= profileDisplayNameMaxCharacters
        ? account
        : '我';
  }

  String get _displayName {
    final String saved = _model.profileDisplayName;
    return saved.isEmpty ? _defaultDisplayName : saved;
  }

  String get _connectionLabel {
    if (_model.connectedAccountId == null) {
      return '未连接宿主';
    }
    return _model.online ? '已连接 · 在线' : '已连接 · 离线';
  }

  void _showSnack(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _copyAccountId() async {
    final String? account = _model.connectedAccountId;
    if (account == null || account.isEmpty) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: account));
    if (!mounted) {
      return;
    }
    _showSnack('账号 ID 已复制');
  }

  Future<void> _openAvatarPicker() async {
    if (_model.locked || _model.busy) {
      return;
    }
    await showJySheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ProfileAvatarSheet(model: _model),
    );
  }

  /// True when a profile write landed in the model instead of being dropped
  /// (busy) or rejected (storage failure). The view model reports failures
  /// through [ShellViewModel.error] rather than by throwing.
  bool _writeLanded(String? error, String stored, String desired) =>
      error == null && stored == desired;

  Future<void> _saveProfile() async {
    if (_savingProfile || _model.locked) {
      return;
    }
    final String name = _nameController.text;
    final String signature = _signatureController.text;
    final String? nameError = profileDisplayNameError(name);
    final String? signatureError = profileSignatureError(signature);
    setState(() {
      _nameError = nameError;
      _signatureError = signatureError;
      _saveError = null;
    });
    if (nameError != null || signatureError != null) {
      return;
    }
    if (_model.busy) {
      setState(() => _saveError = '正在处理另一个操作，资料还没有保存；请稍后重试。');
      return;
    }
    final String normalizedName = normalizeProfileDisplayName(name);
    final String normalizedSignature = normalizeProfileSignature(signature);
    setState(() => _savingProfile = true);
    bool nameSaved = false;
    bool signatureSaved = false;
    try {
      await _model.setProfileDisplayName(normalizedName);
      if (!mounted) {
        return;
      }
      nameSaved = _writeLanded(
        _model.error,
        _model.profileDisplayName,
        normalizedName,
      );
      if (nameSaved) {
        await _model.setProfileSignature(normalizedSignature);
        if (!mounted) {
          return;
        }
        signatureSaved = _writeLanded(
          _model.error,
          _model.profileSignature,
          normalizedSignature,
        );
      }
    } catch (_) {
      nameSaved = false;
      signatureSaved = false;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _savingProfile = false;
      if (nameSaved && signatureSaved) {
        _saveError = null;
      } else if (!nameSaved && !signatureSaved) {
        _saveError = '没有保存成功，修改还在本页。请稍后重试。';
      } else if (!nameSaved) {
        _saveError = '昵称没有保存成功，签名也没有改动。请稍后重试。';
      } else {
        _saveError = '昵称已保存，签名没有保存成功。请稍后重试。';
      }
    });
    if (nameSaved && signatureSaved) {
      _showSnack('昵称和签名已保存到这台设备');
    }
  }

  Future<void> _revertProfileDefaults() async {
    if (_savingProfile || _model.locked) {
      return;
    }
    if (_model.busy) {
      setState(() => _saveError = '正在处理另一个操作，资料还没有恢复；请稍后重试。');
      return;
    }
    setState(() {
      _savingProfile = true;
      _saveError = null;
      _nameError = null;
      _signatureError = null;
    });
    bool nameCleared = false;
    bool signatureCleared = false;
    try {
      await _model.setProfileDisplayName('');
      if (!mounted) {
        return;
      }
      nameCleared = _writeLanded(_model.error, _model.profileDisplayName, '');
      if (nameCleared) {
        await _model.setProfileSignature('');
        if (!mounted) {
          return;
        }
        signatureCleared = _writeLanded(
          _model.error,
          _model.profileSignature,
          '',
        );
      }
    } catch (_) {
      nameCleared = false;
      signatureCleared = false;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _savingProfile = false;
      if (nameCleared && signatureCleared) {
        _nameController.clear();
        _signatureController.clear();
      } else {
        _saveError = '没有恢复成功，本页内容没有改动。请稍后重试。';
      }
    });
    if (nameCleared && signatureCleared) {
      _showSnack('已恢复默认昵称和签名');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('个人资料')),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: _model,
          builder: (context, _) => Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: ListView(
                key: const Key('profile-screen'),
                padding: const EdgeInsets.symmetric(
                  horizontal: JySpace.pageNarrow,
                ),
                children: <Widget>[
                  _hero(context),
                  const JyBanner(
                    key: Key('profile-local-note'),
                    kind: JyBannerKind.info,
                    message:
                        '昵称、签名和头像只保存在这台设备上。宿主和好友暂时看不到，'
                        '资料同步还没有实现。',
                  ),
                  const SizedBox(height: JySpace.lg),
                  _identityGroup(context),
                  const JySectionHeader(title: '本机资料'),
                  _profileForm(context),
                  const SizedBox(height: JySpace.x3),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _hero(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final String signature = _model.profileSignature;
    final String styleLabel = profileAvatarStyleOf(_model.profileAvatarStyle)
        .label;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const SizedBox(height: JySpace.lg),
        Semantics(
          image: true,
          label: '当前头像：$styleLabel',
          child: ProfileAvatar(
            key: const Key('profile-avatar-preview'),
            styleId: _model.profileAvatarStyle,
            label: _displayName,
            size: 104,
          ),
        ),
        const SizedBox(height: JySpace.md),
        Text(
          _displayName,
          key: const Key('profile-display-name'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: text.titleLarge?.copyWith(color: palette.text1),
        ),
        const SizedBox(height: JySpace.xs),
        Text(
          signature.isEmpty ? '还没有签名' : signature,
          key: const Key('profile-signature'),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: text.bodyMedium?.copyWith(
            color: signature.isEmpty ? palette.text3 : palette.text2,
          ),
        ),
        const SizedBox(height: JySpace.md),
        Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: JySpace.sm,
          runSpacing: JySpace.xs,
          children: <Widget>[
            _StatusPill(
              label: _connectionLabel,
              online: _model.connectedAccountId != null && _model.online,
            ),
            if (_model.locked)
              _StatusPill(
                label: '已锁定',
                icon: Icons.lock_outline_rounded,
                tint: palette.warning,
              ),
          ],
        ),
        const SizedBox(height: JySpace.md),
        OutlinedButton.icon(
          key: const Key('profile-change-avatar'),
          onPressed: _model.locked || _model.busy || _savingProfile
              ? null
              : _openAvatarPicker,
          icon: const Icon(Icons.face_retouching_natural_rounded),
          label: const Text('更换头像'),
        ),
        const SizedBox(height: JySpace.lg),
      ],
    );
  }

  Widget _identityGroup(BuildContext context) {
    final String? account = _model.connectedAccountId;
    return JyGroup(
      header: '账号',
      children: <Widget>[
        _InfoRow(
          label: '账号 ID',
          value: account ?? '未登录',
          valueKey: const Key('profile-account-id'),
          trailing: account == null
              ? null
              : IconButton(
                  key: const Key('profile-copy-account'),
                  tooltip: '复制账号 ID',
                  onPressed: _copyAccountId,
                  icon: const Icon(Icons.copy_rounded, size: 20),
                ),
        ),
        _InfoRow(
          label: '宿主连接',
          value: _connectionLabel,
          valueKey: const Key('profile-connection-state'),
        ),
        _InfoRow(
          label: '应用锁',
          value: _model.locked ? '已锁定' : '未锁定',
          valueKey: const Key('profile-lock-state'),
        ),
      ],
    );
  }

  Widget _profileForm(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final bool locked = _model.locked;
    final bool editable = !locked && !_savingProfile;
    final bool canWrite = !locked && !_savingProfile && !_model.busy;
    return JySlab(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (locked)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.md),
              child: Text(
                '应用已锁定；解锁后才能修改本机资料。',
                key: const Key('profile-locked-note'),
                style: text.bodySmall?.copyWith(color: palette.warning),
              ),
            ),
          TextField(
            key: const Key('profile-name-field'),
            controller: _nameController,
            enabled: editable,
            maxLength: profileDisplayNameMaxCharacters,
            textInputAction: TextInputAction.next,
            onChanged: (_) {
              if (_nameError != null) {
                setState(() => _nameError = null);
              }
            },
            decoration: InputDecoration(
              labelText: '昵称',
              hintText: '默认：$_defaultDisplayName',
              helperText: '显示在这台设备上，最多 $profileDisplayNameMaxCharacters 个字符',
              errorText: _nameError,
            ),
          ),
          const SizedBox(height: JySpace.md),
          TextField(
            key: const Key('profile-signature-field'),
            controller: _signatureController,
            enabled: editable,
            maxLength: profileSignatureMaxCharacters,
            minLines: 1,
            maxLines: 2,
            textInputAction: TextInputAction.done,
            onChanged: (_) {
              if (_signatureError != null) {
                setState(() => _signatureError = null);
              }
            },
            decoration: InputDecoration(
              labelText: '签名（可选）',
              hintText: '一句话介绍自己',
              helperText: '最多 $profileSignatureMaxCharacters 个字符，可留空',
              errorText: _signatureError,
            ),
          ),
          if (_saveError != null)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.sm),
              child: Text(
                _saveError!,
                key: const Key('profile-save-error'),
                style: text.bodySmall?.copyWith(color: palette.danger),
              ),
            ),
          if (_model.busy && !_savingProfile)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.sm),
              child: Text(
                '正在处理另一个操作，稍后才能保存。',
                key: const Key('profile-busy-note'),
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
          const SizedBox(height: JySpace.md),
          Wrap(
            spacing: JySpace.sm,
            runSpacing: JySpace.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              FilledButton(
                key: const Key('profile-save'),
                onPressed: canWrite ? _saveProfile : null,
                child: _savingProfile
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: palette.onSignal,
                            ),
                          ),
                          const SizedBox(width: JySpace.sm),
                          const Text('保存中…'),
                        ],
                      )
                    : const Text('保存资料'),
              ),
              TextButton(
                key: const Key('profile-reset'),
                onPressed: canWrite ? _revertProfileDefaults : null,
                child: const Text('恢复默认'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// One read-only identity row inside the account group.
class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.label,
    required this.value,
    this.valueKey,
    this.trailing,
  });

  final String label;
  final String value;
  final Key? valueKey;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: JySpace.rowMinHeight),
      child: Padding(
        padding: EdgeInsetsDirectional.fromSTEB(
          JySpace.lg,
          JySpace.md,
          trailing == null ? JySpace.lg : JySpace.xs,
          JySpace.md,
        ),
        child: Row(
          children: <Widget>[
            Text(label, style: text.bodyMedium?.copyWith(color: palette.text2)),
            const SizedBox(width: JySpace.md),
            Expanded(
              child: Text(
                value,
                key: valueKey,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: text.bodyMedium?.copyWith(
                  color: palette.text1,
                  fontFeatures: JyTypography.tabularFigures,
                ),
              ),
            ),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

/// A small non-interactive state pill: connection, network or lock.
class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.label, this.online, this.icon, this.tint});

  final String label;

  /// When set, a small status dot precedes the label.
  final bool? online;

  /// When set, a small icon precedes the label.
  final IconData? icon;

  /// The icon colour. Defaults to text2.
  final Color? tint;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final bool? online = this.online;
    final IconData? icon = this.icon;
    return DecoratedBox(
      decoration: ShapeDecoration(color: palette.raised, shape: JyShapes.pill),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          JySpace.sm,
          JySpace.xs,
          JySpace.md,
          JySpace.xs,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (online != null) ...<Widget>[
              JyStatusDot(online: online),
              const SizedBox(width: JySpace.xs),
            ],
            if (icon != null) ...<Widget>[
              Icon(icon, size: 16, color: tint ?? palette.text2),
              const SizedBox(width: JySpace.xs),
            ],
            Text(label, style: text.labelSmall?.copyWith(color: palette.text2)),
          ],
        ),
      ),
    );
  }
}

/// The avatar picker bottom sheet.
///
/// Choosing a style writes it immediately; the sheet stays open so the user
/// can compare built-ins. Dismissing the sheet (barrier, drag or back) cancels
/// further changes; [ProfileAvatarStyleIds.defaultStyle] is one tap away and
/// persists like any other choice.
class _ProfileAvatarSheet extends StatefulWidget {
  const _ProfileAvatarSheet({required this.model});

  final ShellViewModel model;

  @override
  State<_ProfileAvatarSheet> createState() => _ProfileAvatarSheetState();
}

class _ProfileAvatarSheetState extends State<_ProfileAvatarSheet> {
  late String _selected = widget.model.profileAvatarStyle;
  bool _saving = false;
  String? _error;
  String? _notice;

  String get _avatarLabel {
    final String saved = widget.model.profileDisplayName;
    if (saved.isNotEmpty) {
      return saved;
    }
    final String account = widget.model.connectedAccountId?.trim() ?? '';
    return account.isEmpty ? '我' : account;
  }

  Future<void> _choose(String id) async {
    if (_saving || widget.model.locked || widget.model.busy) {
      return;
    }
    if (id == _selected) {
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
      _notice = null;
    });
    try {
      await widget.model.setProfileAvatarStyle(id);
    } catch (_) {
      // The view model reports failures through `error`; handled below.
    }
    if (!mounted) {
      return;
    }
    final bool applied =
        widget.model.error == null && widget.model.profileAvatarStyle == id;
    setState(() {
      _saving = false;
      if (applied) {
        _selected = id;
        _notice = '已保存到这台设备';
      } else {
        _error = '头像没有保存成功，还是原来的头像。请重试。';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: widget.model,
      builder: (context, _) {
        final bool locked = widget.model.locked;
        final bool busy = widget.model.busy;
        final bool disabled = _saving || locked || busy;
        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            key: const Key('profile-avatar-sheet'),
            padding: const EdgeInsetsDirectional.fromSTEB(
              JySpace.lg,
              JySpace.sm,
              JySpace.lg,
              JySpace.lg,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '选择头像',
                  style: text.titleLarge?.copyWith(color: palette.text1),
                ),
                const SizedBox(height: JySpace.xs),
                Text(
                  '只保存在这台设备上，点选后立即保存。',
                  style: text.bodySmall?.copyWith(color: palette.text3),
                ),
                if (locked)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: Text(
                      '应用已锁定，解锁后才能更换头像。',
                      key: const Key('profile-avatar-blocked-note'),
                      style: text.bodySmall?.copyWith(color: palette.warning),
                    ),
                  )
                else if (busy && !_saving)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: Text(
                      '正在处理另一个操作，稍后才能更换头像。',
                      key: const Key('profile-avatar-blocked-note'),
                      style: text.bodySmall?.copyWith(color: palette.text3),
                    ),
                  ),
                const SizedBox(height: JySpace.lg),
                LayoutBuilder(
                  builder: (context, constraints) {
                    const double gap = JySpace.sm;
                    final int columns = constraints.maxWidth >= 460 ? 6 : 4;
                    final double tileWidth =
                        (constraints.maxWidth - gap * (columns - 1)) / columns;
                    return Wrap(
                      spacing: gap,
                      runSpacing: JySpace.md,
                      children: <Widget>[
                        for (final ProfileAvatarStyle style
                            in profileAvatarStyles)
                          SizedBox(
                            width: tileWidth,
                            child: _styleTile(context, style, disabled),
                          ),
                      ],
                    );
                  },
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: Text(
                      _error!,
                      key: const Key('profile-avatar-error'),
                      style: text.bodySmall?.copyWith(color: palette.danger),
                    ),
                  ),
                if (_notice != null)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        _notice!,
                        key: const Key('profile-avatar-notice'),
                        style: text.bodySmall?.copyWith(color: palette.text3),
                      ),
                    ),
                  ),
                const SizedBox(height: JySpace.md),
                Row(
                  children: <Widget>[
                    TextButton(
                      key: const Key('profile-avatar-revert'),
                      onPressed:
                          disabled ||
                              _selected == ProfileAvatarStyleIds.defaultStyle
                          ? null
                          : () => _choose(ProfileAvatarStyleIds.defaultStyle),
                      child: const Text('恢复默认'),
                    ),
                    if (_saving)
                      Padding(
                        padding: const EdgeInsetsDirectional.only(
                          start: JySpace.sm,
                        ),
                        child: Text(
                          '正在保存…',
                          style: text.bodySmall?.copyWith(color: palette.text3),
                        ),
                      ),
                    const Spacer(),
                    TextButton(
                      key: const Key('profile-avatar-done'),
                      onPressed: _saving
                          ? null
                          : () => Navigator.of(context).pop(),
                      child: const Text('完成'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _styleTile(
    BuildContext context,
    ProfileAvatarStyle style,
    bool disabled,
  ) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final bool selected = style.id == _selected;
    void choose() {
      if (!disabled) {
        _choose(style.id);
      }
    }

    return Semantics(
      container: true,
      button: true,
      selected: selected,
      label: '${style.label}头像${selected ? '，当前使用' : ''}',
      onTap: disabled ? null : choose,
      child: ExcludeSemantics(
        child: Material(
          color: Colors.transparent,
          shape: JyShapes.rounded(JyRadius.md),
          child: InkWell(
            key: Key('profile-avatar-style-${style.id}'),
            onTap: disabled ? null : choose,
            customBorder: JyShapes.rounded(JyRadius.md),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Stack(
                    clipBehavior: Clip.none,
                    children: <Widget>[
                      Container(
                        padding: const EdgeInsets.all(3),
                        decoration: ShapeDecoration(
                          shape: CircleBorder(
                            side: BorderSide(
                              color: selected
                                  ? palette.signal
                                  : Colors.transparent,
                              width: 2,
                            ),
                          ),
                        ),
                        child: ProfileAvatar(
                          styleId: style.id,
                          label: _avatarLabel,
                          size: 52,
                        ),
                      ),
                      if (selected)
                        PositionedDirectional(
                          end: -2,
                          bottom: -2,
                          child: Container(
                            width: 22,
                            height: 22,
                            decoration: ShapeDecoration(
                              color: palette.signal,
                              shape: CircleBorder(
                                side: BorderSide(
                                  color: palette.overlay,
                                  width: 2,
                                ),
                              ),
                            ),
                            child: Icon(
                              Icons.check_rounded,
                              size: 14,
                              color: palette.onSignal,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: JySpace.xs),
                  Text(
                    style.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: text.labelSmall?.copyWith(
                      color: selected ? palette.text1 : palette.text2,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
