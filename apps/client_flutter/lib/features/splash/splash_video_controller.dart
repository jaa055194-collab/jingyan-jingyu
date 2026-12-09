import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// The rule of the first-launch film, without any platform code.
///
/// The main film has to play once in full: a tap before it has ended does
/// nothing. After it has ended the silent loop plays until the user taps. If
/// the film cannot be played at all, or never reports its end, a tap always
/// enters the app, so the film can never trap the user.
class SplashVideoController extends ChangeNotifier {
  SplashVideoController({
    this.hintDelay = const Duration(seconds: 6),
    this.safetyLimit = const Duration(seconds: 45),
  }) {
    _safety = Timer(safetyLimit, () {
      if (_ended) return;
      _ended = true;
      notifyListeners();
    });
  }

  /// How long the loop plays before the hint is shown.
  final Duration hintDelay;

  /// How long to wait for the main film's end before a tap is accepted anyway.
  /// The film is 14.8 s; a slow device that plays it at half speed still
  /// finishes in 30 s, and a device that never reports its end must not hold
  /// the user on the start screen.
  final Duration safetyLimit;

  bool _ended = false;
  bool _failed = false;
  bool _hintVisible = false;
  bool _entered = false;
  Timer? _safety;
  Timer? _hint;

  /// True once the main film has finished (or the film could not be played).
  bool get ended => _ended;

  /// True when the film could not be played.
  bool get failed => _failed;

  /// True six seconds after the main film has ended, while the user has not
  /// tapped yet.
  bool get hintVisible => _hintVisible;

  /// The main film has finished; the loop is playing.
  void mainEnded() {
    if (_ended) return;
    _ended = true;
    _safety?.cancel();
    _hint = Timer(hintDelay, () {
      if (_entered || _hintVisible) return;
      _hintVisible = true;
      notifyListeners();
    });
    notifyListeners();
  }

  /// The film could not be played.
  void fail() {
    if (_failed) return;
    _failed = true;
    _ended = true;
    _safety?.cancel();
    notifyListeners();
  }

  /// A tap on the film. Returns true when the app may be entered.
  bool tap() {
    if (!_ended || _entered) return false;
    _entered = true;
    _hint?.cancel();
    return true;
  }

  @override
  void dispose() {
    _safety?.cancel();
    _hint?.cancel();
    super.dispose();
  }
}
