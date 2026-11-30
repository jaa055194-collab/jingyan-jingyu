import 'package:material_ui/material_ui.dart';

import '../../ui/jy_palette.dart';
import '../../ui/jy_tokens.dart';

/// Explicit "转文字" action for one visible WAV voice message. The runtime owns
/// the bounded read + host ASR request; this control only starts one attempt and
/// renders the host-confirmed text. A failure never disables playback and is
/// shown honestly; the text stays in memory and is never persisted.
class VoiceTranscriptionControl extends StatefulWidget {
  const VoiceTranscriptionControl({
    super.key,
    required this.messageId,
    this.transcript,
    this.pending = false,
    this.onTranscribe,
  });

  final String messageId;
  final String? transcript;
  final bool pending;
  final Future<String?> Function()? onTranscribe;

  @override
  State<VoiceTranscriptionControl> createState() =>
      _VoiceTranscriptionControlState();
}

class _VoiceTranscriptionControlState extends State<VoiceTranscriptionControl> {
  String? _result;
  bool _running = false;
  bool _failed = false;

  bool get _busy => _running || widget.pending;

  Future<void> _transcribe() async {
    final callback = widget.onTranscribe;
    if (callback == null || _busy || _result != null) return;
    setState(() {
      _running = true;
      _failed = false;
    });
    final text = await callback();
    if (!mounted) return;
    setState(() {
      _running = false;
      if (text == null || text.trim().isEmpty) {
        _failed = true;
      } else {
        _result = text;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final text = _result ?? widget.transcript;
    final palette = JyPalette.of(context);
    if (text != null && text.trim().isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: JySpace.xs),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '转写结果 · 仅本机内存',
              style: Theme.of(
                context,
              ).textTheme.labelSmall?.copyWith(color: palette.text3),
            ),
            SelectableText(
              text,
              key: Key('transcript-${widget.messageId}'),
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        TextButton.icon(
          key: Key('transcribe-${widget.messageId}'),
          onPressed: _busy || widget.onTranscribe == null ? null : _transcribe,
          icon: Icon(
            _busy ? Icons.hourglass_top : Icons.text_fields,
            size: 18,
          ),
          label: Text(_busy ? '正在转写…' : '转文字'),
        ),
        if (_failed)
          Semantics(
            liveRegion: true,
            child: Text(
              '转写暂不可用，语音仍可播放。',
              key: Key('transcribe-failure-${widget.messageId}'),
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: palette.text2),
            ),
          ),
      ],
    );
  }
}