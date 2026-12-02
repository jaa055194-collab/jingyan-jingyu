// Manual performance probe (not a contract test).
//
// Pumps the production `WhaleChatApp` shell with a representative chat history
// and measures widget rebuilds and build+layout time for a theme switch and a
// font-scale switch. The numbers are debug-mode, headless and relative: they
// compare the same scenario between the baseline tree and a change.
//
// Run from `apps/client_flutter`:
//   flutter test --no-pub tool/perf/switch_probe_manual_test.dart
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

/// `legacy` drives the shell with the busy-start/value/busy-end notifications
/// the baseline runtime emitted for a font save; `current` drives the single
/// immediate notification the adjusted runtime emits.
const String _fontSequence = String.fromEnvironment(
  'PROBE_FONT_SEQUENCE',
  defaultValue: 'current',
);

class ProbeModel extends TestShellModel {
  ProbeModel() {
    connectedAccountId = 'probe-owner';
    chatEntered = true;
    onboarded = true;
    ready = true;
    online = true;
    busy = false;
    queuedCount = 0;
    conversations = [
      for (var i = 0; i < 12; i++) ShellConversation(id: 'c$i', title: '会话 $i'),
    ];
    selectedConversationId = 'c0';
    messages = [
      for (var i = 0; i < 80; i++)
        ShellMessage(
          id: 'm$i',
          text: '这是一条用于性能探针的聊天消息 $i，包含一些中文与 English 混排文本。',
          outgoing: i.isEven,
          sentAt: DateTime.utc(2026, 1, 1).add(Duration(minutes: i)),
        ),
    ];
  }

  void setBusyValue(bool value) {
    busy = value;
    notifyListeners();
  }

  void setThemeValue(ThemeMode value) {
    themeMode = value;
    notifyListeners();
  }

  void setFontScaleValue(double value) {
    fontScale = value;
    notifyListeners();
  }
}

void main() {
  testWidgets('probe theme and font switch cost', (tester) async {
    tester.view.physicalSize = const Size(392, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final model = ProbeModel();
    // ignore: avoid_print
    print('PROBE step pump-widget');
    await tester.pumpWidget(WhaleChatApp(model: model));
    // ignore: avoid_print
    print('PROBE step settle-initial');
    await tester.pumpAndSettle();
    // ignore: avoid_print
    print('PROBE step settled');

    await _probe(tester, 'idle', 1, () {});
    // ignore: avoid_print
    print('PROBE step idle-done');
    await tester.pumpAndSettle();

    await _probe(tester, 'theme-dark', 17, () {
      model.setThemeValue(ThemeMode.dark);
    });
    // ignore: avoid_print
    print(
      'PROBE animated-themes='
      '${find.byType(AnimatedTheme).evaluate().map((e) => (e.widget as AnimatedTheme).duration).toList()} '
      'transient=${tester.binding.transientCallbackCount}',
    );
    // ignore: avoid_print
    print('PROBE step theme-dark-done');
    await tester.pumpAndSettle();

    await _probe(tester, 'theme-light', 17, () {
      model.setThemeValue(ThemeMode.light);
    });
    await tester.pumpAndSettle();

    if (_fontSequence == 'legacy') {
      await _probe(
        tester,
        'font-legacy',
        3,
        () {
          model.setBusyValue(true);
        },
        step: () {
          model.setFontScaleValue(1.3);
        },
        finish: () {
          model.setBusyValue(false);
        },
      );
    } else {
      await _probe(tester, 'font-current', 3, () {
        model.setFontScaleValue(1.3);
      });
    }
    await tester.pumpAndSettle();
  });
}

/// Runs [start] then [step]/[finish] between frames and prints one PROBE line
/// per measured frame: rebuild count and build+layout microseconds.
Future<void> _probe(
  WidgetTester tester,
  String label,
  int frames,
  void Function() start, {
  void Function()? step,
  void Function()? finish,
}) async {
  var rebuilds = 0;
  final types = <String, int>{};
  var collect = false;
  debugOnRebuildDirtyWidget = (element, builtOnce) {
    rebuilds++;
    if (collect) {
      final name = element.widget.runtimeType.toString();
      types[name] = (types[name] ?? 0) + 1;
    }
  };
  final frameTimes = <int>[];
  final frameRebuilds = <int>[];
  void mutateForFrame(int index) {
    if (index == 0) {
      start();
    } else if (index == 1 && step != null) {
      step();
    } else if (index == frames - 1 && finish != null) {
      finish();
    }
  }

  try {
    for (var index = 0; index < frames; index++) {
      mutateForFrame(index);
      rebuilds = 0;
      collect = label == 'theme-dark' && index == 1;
      final frame = Stopwatch()..start();
      await tester.pump(const Duration(milliseconds: 16));
      frame.stop();
      collect = false;
      frameTimes.add(frame.elapsedMicroseconds);
      frameRebuilds.add(rebuilds);
    }
  } finally {
    debugOnRebuildDirtyWidget = null;
  }
  final top =
      (types.entries.toList()..sort((a, b) => b.value.compareTo(a.value)))
          .take(9)
          .map((entry) => '${entry.key}:${entry.value}')
          .join(',');
  // ignore: avoid_print
  print(
    'PROBE $label frames=$frames rebuilds=$frameRebuilds '
    'us=$frameTimes total_us=${frameTimes.fold(0, (a, b) => a + b)} types=$top',
  );
}
