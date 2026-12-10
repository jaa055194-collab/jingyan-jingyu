import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ChangeNotifier;

/// Which device-local avatar the chat card shows.
enum AvatarMode { vrm, live2d }

/// The stored avatar mode, kept next to the device's VRM store.
///
/// The file is `<noBackupFilesDir>/vrm/avatar_mode.json`, written atomically. The default is
/// [AvatarMode.vrm] (FR-38: VRM is the default track). Off Android there is no platform channel
/// and the controller stays in memory at the default; [load] then does nothing.
final class AvatarModeController extends ChangeNotifier {
  AvatarModeController({this.storeDirectory});

  /// The app-wide controller used by the chat card and the World page.
  static final AvatarModeController device = AvatarModeController();

  /// Opens the device-local directory the preference lives in, or null when
  /// this platform has none (then the mode is in-memory only).
  final Future<String> Function()? storeDirectory;

  AvatarMode _mode = AvatarMode.vrm;
  bool _loaded = false;

  AvatarMode get mode => _mode;

  /// Whether [load] has read the stored value.
  bool get loaded => _loaded;

  /// Reads the stored value once. A missing or unreadable file keeps the default.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final file = await _file();
    if (file == null) return;
    try {
      final json = jsonDecode(await file.readAsString());
      final raw = json is Map<String, Object?> ? json['mode'] : null;
      if (raw == 'live2d' || raw == 'vrm') {
        _mode = raw == 'live2d' ? AvatarMode.live2d : AvatarMode.vrm;
        notifyListeners();
      }
    } on Object {
      // A damaged preference is not worth an error bar: keep the default.
    }
  }

  /// Stores [mode]; the in-memory value changes even when the write fails.
  Future<void> setMode(AvatarMode mode) async {
    if (_mode == mode) return;
    _mode = mode;
    notifyListeners();
    final file = await _file();
    if (file == null) return;
    final pending = File('${file.path}.pending');
    try {
      await pending.parent.create(recursive: true);
      await pending.writeAsString(
        jsonEncode({'schemaVersion': 1, 'mode': mode.name}),
        flush: true,
      );
      await pending.rename(file.path);
    } on FileSystemException {
      // Best effort: the selection still applies for this app run.
    }
  }

  Future<File?> _file() async {
    final opener = storeDirectory;
    if (opener == null) return null;
    try {
      final directory = await opener();
      if (directory.isEmpty) return null;
      final separator = Platform.pathSeparator;
      return File('$directory${separator}avatar_mode.json');
    } on Object {
      return null;
    }
  }
}
