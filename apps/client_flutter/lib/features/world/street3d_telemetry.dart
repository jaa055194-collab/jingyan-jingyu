import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'street3d_protocol.dart';

/// In-memory ring of the most recent W6 3D stats windows plus sanitized
/// exports. The page emits one small window per second only while capture is
/// enabled; both 3D screens feed this controller from their own message
/// stream. Exports keep numeric counters and synthetic scene ids only — no
/// account ids, names, real space ids, URLs, model ids or raw bridge text.
class Street3DTelemetryController extends ChangeNotifier {
  Street3DTelemetryController({this.limit = street3dTelemetryWindowLimit});

  /// Shared sink used by the screens and the developer diagnostics page.
  static final Street3DTelemetryController instance =
      Street3DTelemetryController();

  final int limit;

  final List<Street3DStats> _windows = <Street3DStats>[];
  int _received = 0;
  int _dropped = 0;

  List<Street3DStats> get windows => List<Street3DStats>.unmodifiable(_windows);
  int get received => _received;
  int get dropped => _dropped;
  Street3DStats? get latest => _windows.isEmpty ? null : _windows.last;

  void record(Street3DStats stats) {
    _received += 1;
    if (_windows.length >= limit) {
      _windows.removeAt(0);
      _dropped += 1;
    }
    _windows.add(stats);
    notifyListeners();
  }

  void clear() {
    _windows.clear();
    _received = 0;
    _dropped = 0;
    notifyListeners();
  }

  /// `tool/perf` `web_stats.json` shape: one sample per window that carried a
  /// window block. `mode` is the page's wire mode (`running` counts toward
  /// the 30 fps target; idle/paused/hidden never enter the denominator).
  Map<String, Object?> toWebStatsJson() => <String, Object?>{
    'samples': <Map<String, Object?>>[
      for (final stats in _windows)
        if (stats.toWebStatsSample() != null) stats.toWebStatsSample()!,
    ],
  };

  /// `frame_intervals.jsonl` lines: raw submit intervals (integer µs) with
  /// window/segment ids so an archived run can be recomputed offline.
  String toFrameIntervalsJsonl() => [
    for (final stats in _windows)
      if (stats.window != null)
        jsonEncode(<String, Object?>{
          'windowSeq': stats.window!.windowSeq,
          'segment': stats.window!.segment,
          'frames': stats.window!.frames,
          'durationMs': stats.window!.durationMs,
          'intervalsUs': stats.window!.intervalsUs,
        }),
  ].join('\n');

  /// Sanitized export of every kept window (whitelisted fields only).
  Map<String, Object?> toExportJson() => <String, Object?>{
    'version': 1,
    'source': 'street3d',
    'received': _received,
    'kept': _windows.length,
    'dropped': _dropped,
    'windows': <Map<String, Object?>>[
      for (final stats in _windows)
        <String, Object?>{
          'fps': stats.fps,
          'frameMs': stats.frameMs,
          'calls': stats.calls,
          'mode': stats.mode,
          'residents': <String, Object?>{
            'shown': stats.shown,
            'culled': stats.culled,
            'unplaced': stats.unplaced,
          },
          if (stats.pixelRatio != null) 'pixelRatio': stats.pixelRatio,
          if (stats.renderScale != null) 'renderScale': stats.renderScale,
          if (stats.heapUsedMb != null) 'heapUsedMb': stats.heapUsedMb,
          if (stats.window != null) 'window': stats.window!.toJson(),
          if (stats.profile != null) 'profile': stats.profile!.toJson(),
          if (stats.assets != null) 'assets': stats.assets!.toJson(),
          if (stats.milestones.isNotEmpty) 'milestones': stats.milestones,
          if (stats.actions != null) 'actions': stats.actions!.toJson(),
        },
    ],
  };
}
