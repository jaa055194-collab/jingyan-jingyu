import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../ui/jy_palette.dart';
import '../../ui/jy_tokens.dart';

/// Explicit tap-to-start / tap-to-stop recorder for the composer. The runtime
/// owns the platform recording and the 60 s cap; this control only shows the
/// elapsed time and offers stop/cancel. Keys are stable for tests:
/// `record-voice`, `record-voice-start`, `record-voice-stop`,
/// `record-voice-cancel` and `record-voice-timer`.
class VoiceRecorderControl extends StatefulWidget {
  const VoiceRecorderControl({
    super.key,
    required this.recording,
    required this.enabled,
    required this.onStart,
    required this.onStop,
    required this.onCancel,
  });

  final bool recording;
  final bool enabled;
  final VoidCallback onStart;
  final VoidCallback onStop;
  final VoidCallback onCancel;

  @override
  State<VoiceRecorderControl> createState() => _VoiceRecorderControlState();
}

class _VoiceRecorderControlState extends State<VoiceRecorderControl> {
  static const _maxDuration = Duration(seconds: 60);

  Duration _elapsed = Duration.zero;
  Timer? _ticker;
  bool _autoStopRequested = false;

  @override
  void initState() {
    super.initState();
    if (widget.recording) _begin();
  }

  @override
  void didUpdateWidget(VoiceRecorderControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.recording && !oldWidget.recording) {
      _begin();
    } else if (!widget.recording && oldWidget.recording) {
      _end();
    }
  }

  void _begin() {
    _elapsed = Duration.zero;
    _autoStopRequested = false;
    _ticker?.cancel();
    // Elapsed time is counted on this control's ticks; the runtime enforces the
    // same 60 s cap on the platform side and auto-stops the recording.
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_elapsed >= _maxDuration) {
        if (!_autoStopRequested) {
          _autoStopRequested = true;
          widget.onStop();
        }
        return;
      }
      setState(() => _elapsed += const Duration(seconds: 1));
      if (_elapsed >= _maxDuration && !_autoStopRequested) {
        _autoStopRequested = true;
        widget.onStop();
      }
    });
  }

  void _end() {
    _ticker?.cancel();
    _ticker = null;
    _elapsed = Duration.zero;
    _autoStopRequested = false;
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  static String _format(Duration duration) {
    final seconds = duration.inSeconds;
    return '${(seconds ~/ 60).toString().padLeft(2, '0')}:'
        '${(seconds % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    if (!widget.recording) {
      return KeyedSubtree(
        key: const Key('record-voice'),
        child: IconButton(
          key: const Key('record-voice-start'),
          tooltip: '录制语音',
          onPressed: widget.enabled ? widget.onStart : null,
          icon: const Icon(Icons.mic_none),
        ),
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.fiber_manual_record, size: 14, color: palette.danger),
        const SizedBox(width: JySpace.xs),
        Text(
          '录音中 ${_format(_elapsed)}',
          key: const Key('record-voice-timer'),
          style: Theme.of(
            context,
          ).textTheme.labelMedium?.copyWith(color: palette.danger),
        ),
        IconButton(
          key: const Key('record-voice-stop'),
          tooltip: '停止录音并发送',
          onPressed: widget.onStop,
          icon: const Icon(Icons.stop_circle_outlined),
        ),
        TextButton(
          key: const Key('record-voice-cancel'),
          onPressed: widget.onCancel,
          child: const Text('取消'),
        ),
      ],
    );
  }
}