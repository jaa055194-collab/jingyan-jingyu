import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/voice_call_media_api.dart';
import '../../platform/voice_call_platform.dart';
import 'voice_call_screen.dart';

/// Owns the direct-call host and native media for exactly one visible route and
/// one owner/AI session epoch. Invalidation stops capture/playback and releases
/// provider work before leaving; a later route can never resume the old call.
class OfflineVoiceCallRoute extends StatefulWidget {
  const OfflineVoiceCallRoute({
    super.key,
    required this.conversationId,
    required this.aiId,
    required this.host,
    required this.media,
    required this.session,
    required this.isCurrent,
    required this.disposeHost,
    this.playSpeech,
    this.stopSpeech,
  });

  final String conversationId;
  final String aiId;
  final VoiceCallHost host;
  final VoiceCallMediaPlatform media;
  final Listenable session;
  final bool Function() isCurrent;
  final Future<void> Function() disposeHost;
  final Future<bool> Function(Uint8List bytes)? playSpeech;
  final Future<void> Function()? stopSpeech;

  @override
  State<OfflineVoiceCallRoute> createState() => _OfflineVoiceCallRouteState();
}

class _OfflineVoiceCallRouteState extends State<OfflineVoiceCallRoute> {
  bool _cleaned = false;

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_checkSession);
    _checkSession();
  }

  Future<void> _cleanup() async {
    if (_cleaned) return;
    _cleaned = true;
    Future<void>? hostClosing;
    try {
      // Cancel provider work first. A stalled native media call must not keep
      // credentials or accepted ASR/chat/TTS requests alive.
      hostClosing = widget.disposeHost();
    } on Object {
      // Continue with native cleanup even if host disposal failed.
    }
    try {
      await widget.media.stopCapture();
    } on Object {
      // Continue releasing the remaining resources.
    }
    try {
      await widget.stopSpeech?.call();
    } on Object {
      // Continue releasing the remaining resources.
    }
    try {
      await widget.media.dispose();
    } on Object {
      // Continue releasing the remaining resources.
    }
    if (hostClosing != null) {
      try {
        await hostClosing;
      } on Object {
        // Cleanup remains best-effort and never traps the route on a failure.
      }
    }
  }

  void _checkSession() {
    if (widget.isCurrent() || !mounted) return;
    unawaited(
      _cleanup().then((_) {
        if (!mounted) return;
        final route = ModalRoute.of(context);
        if (route?.isCurrent == true) Navigator.of(context).pop();
      }),
    );
  }

  @override
  void dispose() {
    widget.session.removeListener(_checkSession);
    unawaited(_cleanup());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_cleaned || !widget.isCurrent()) {
      return const Scaffold(body: Center(child: Text('会话已失效')));
    }
    return VoiceCallScreen(
      conversationId: widget.conversationId,
      aiId: widget.aiId,
      host: widget.host,
      media: widget.media,
      playSpeech: widget.playSpeech,
      stopSpeech: widget.stopSpeech,
      visionInitiallyOn: false,
      localMode: true,
    );
  }
}
