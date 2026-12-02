import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';

/// Inline action for a sent audio row. It never owns the media bytes.
class VoiceMessagePlaybackControl extends StatelessWidget {
  const VoiceMessagePlaybackControl({
    super.key,
    required this.messageId,
    required this.phase,
    required this.onPlay,
    required this.onStop,
  });

  final String messageId;
  final ShellVoicePhase? phase;
  final VoidCallback? onPlay;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final active =
        phase == ShellVoicePhase.loading || phase == ShellVoicePhase.playing;
    final status = switch (phase) {
      ShellVoicePhase.loading => '正在加载语音…',
      ShellVoicePhase.denied => '语音不可访问。',
      ShellVoicePhase.unavailable => '语音暂无法播放。',
      ShellVoicePhase.playing || null => null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        TextButton.icon(
          key: Key('${active ? 'stop' : 'play'}-voice-$messageId'),
          onPressed: active ? onStop : onPlay,
          icon: Icon(active ? Icons.stop : Icons.play_arrow, size: 18),
          label: Text(switch (phase) {
            ShellVoicePhase.loading => '取消加载',
            ShellVoicePhase.playing => '停止播放',
            _ => '播放语音',
          }),
        ),
        if (status != null)
          Semantics(
            liveRegion: true,
            child: Text(status, style: Theme.of(context).textTheme.bodySmall),
          ),
      ],
    );
  }
}

/// Explicit "read aloud" action for one of the owner's own AI text messages in
/// the current private chat. The host synthesises the audio (no local TTS) and
/// the runtime owns the bounded bytes; this control only starts or stops that
/// one attempt through the shared playback slot.
class AssistantReadAloudControl extends StatelessWidget {
  const AssistantReadAloudControl({
    super.key,
    required this.messageId,
    required this.phase,
    required this.onPlay,
    required this.onStop,
  });

  final String messageId;
  final ShellVoicePhase? phase;
  final VoidCallback? onPlay;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final active =
        phase == ShellVoicePhase.loading || phase == ShellVoicePhase.playing;
    final status = switch (phase) {
      ShellVoicePhase.loading => '正在准备朗读…',
      ShellVoicePhase.denied => '这条消息不可朗读。',
      ShellVoicePhase.unavailable => '语音暂不可用，请使用文字。',
      ShellVoicePhase.playing || null => null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        TextButton.icon(
          key: Key(
            active ? 'stop-read-aloud-$messageId' : 'read-aloud-$messageId',
          ),
          onPressed: active ? onStop : onPlay,
          icon: Icon(active ? Icons.stop : Icons.volume_up_outlined, size: 18),
          label: Text(switch (phase) {
            ShellVoicePhase.loading => '取消朗读',
            ShellVoicePhase.playing => '停止朗读',
            _ => '朗读',
          }),
        ),
        if (status != null)
          Semantics(
            liveRegion: true,
            child: Text(status, style: Theme.of(context).textTheme.bodySmall),
          ),
      ],
    );
  }
}
