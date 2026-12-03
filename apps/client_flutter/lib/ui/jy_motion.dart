import 'package:material_ui/material_ui.dart';

/// Motion durations from v3 详细设计规格 3.1.
///
/// 旧的 v2 名称（[quick]、[emphasized]、[gentle]）保留给尚未迁移的页面，
/// 数值与 v3 刻度一致；新页面优先用 v3 名称（[micro]、[panel]、
/// [focalEnter]、[sceneEnter]）。离场通常取入场时长的约 0.7 倍，见 [exit]。
abstract final class JyDurations {
  /// 直接操控：滑块、波形、拖动中画面，0ms 跟踪输入。
  static const Duration direct = Duration.zero;

  /// 按下反馈，不改变布局。
  static const Duration press = Duration(milliseconds: 80);

  /// 图标、颜色、复制、小型状态反馈。
  static const Duration micro = Duration(milliseconds: 140);

  /// 旧的 micro 名称，等同 [micro]。
  static const Duration quick = micro;

  /// 展开、收起、局部状态切换、新消息进入。
  static const Duration standard = Duration(milliseconds: 220);

  /// 底部面板、详情、共享元素、弹窗。
  static const Duration panel = Duration(milliseconds: 280);

  /// 旧的 panel 名称，等同 [panel]。
  static const Duration emphasized = panel;

  /// 主页面焦点首次入场，不阻塞操作。
  static const Duration focalEnter = Duration(milliseconds: 480);

  /// 旧的 focal 名称，等同 [focalEnter]。
  static const Duration gentle = focalEnter;

  /// 世界/语音首次场景建立，需可跳过/降级。
  static const Duration sceneEnter = Duration(milliseconds: 720);

  /// Delay between items of a staggered entrance or an expanding stack.
  static const Duration stagger = Duration(milliseconds: 30);

  /// 减少动效时保留的最长淡入淡出；位移、缩放、弹簧、粒子一律取消。
  static const Duration reduced = Duration(milliseconds: 100);

  /// Exit duration for something that entered over [enter]: about 0.7x.
  static Duration exit(Duration enter) =>
      Duration(microseconds: (enter.inMicroseconds * 0.7).round());
}

/// Motion curves from v3 详细设计规格 3.1.
///
/// 进出场用减速曲线，退场用加速曲线；强调动效使用一段前快后慢的
/// cubic，弹簧接近临界阻尼、最多一次轻微回弹。
abstract final class JyCurves {
  /// Elements entering.
  static const Curve enter = Curves.easeOutCubic;

  /// Elements leaving, for an animation that runs forwards in time, such
  /// as `controller.animateTo(0, curve: JyCurves.exit)`.
  static const Curve exit = Curves.easeInCubic;

  /// [exit] for `CurvedAnimation.reverseCurve`, which is applied to a parent
  /// value running from 1 back to 0.
  static const Curve exitReverse = Curves.easeOutCubic;

  /// Emphasised motion: page transitions, sheets, dialogs.
  static const Curve emphasized = Cubic(0.2, 0, 0, 1);

  /// Settling spring: overshoots a little and stops quickly.
  static const SpringDescription spring = SpringDescription(
    mass: 1,
    stiffness: 520,
    damping: 34,
  );
}

/// Reduced-motion policy (v3 详细设计规格 3.1).
///
/// When motion is reduced, movement, scaling, springs and decorative loops are
/// turned off; only fades of at most [JyDurations.reduced] remain, and loops
/// become static indicators that still have a text description.
abstract final class JyMotion {
  /// Whether motion is reduced, by the system setting or by the in-app
  /// switch passed down through [JyMotionScope].
  static bool reducedOf(BuildContext context) {
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      return true;
    }
    return JyMotionScope.maybeReduceOf(context) ?? false;
  }

  /// [duration], capped at [JyDurations.reduced] when motion is reduced.
  /// Use it for fades only.
  static Duration of(BuildContext context, Duration duration) {
    if (duration <= JyDurations.reduced || !reducedOf(context)) {
      return duration;
    }
    return JyDurations.reduced;
  }
}

/// Passes the in-app reduced-motion preference down the tree.
///
/// Put it above the Navigator, for example in `MaterialApp.builder`, so
/// that routes, dialogs and sheets see it too.
class JyMotionScope extends InheritedWidget {
  const JyMotionScope({super.key, required this.reduce, required super.child});

  /// Whether the user turned on reduced motion in settings.
  final bool reduce;

  /// The nearest scope's preference, or null when there is none.
  static bool? maybeReduceOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<JyMotionScope>()?.reduce;

  @override
  bool updateShouldNotify(JyMotionScope oldWidget) =>
      reduce != oldWidget.reduce;
}

/// Page transition for every platform: the new page fades in, moves in
/// 24px from the end side and grows from 0.98 to 1; going back reverses it
/// faster. With reduced motion it is a fade of at most 100ms.
class JyPageTransitionsBuilder extends PageTransitionsBuilder {
  const JyPageTransitionsBuilder();

  @override
  Duration get transitionDuration => JyDurations.panel;

  @override
  Duration get reverseTransitionDuration =>
      JyDurations.exit(JyDurations.panel);

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return _JyPageTransition(animation: animation, child: child);
  }
}

class _JyPageTransition extends StatefulWidget {
  const _JyPageTransition({required this.animation, required this.child});

  final Animation<double> animation;
  final Widget child;

  @override
  State<_JyPageTransition> createState() => _JyPageTransitionState();
}

class _JyPageTransitionState extends State<_JyPageTransition> {
  late CurvedAnimation _move;
  late CurvedAnimation _fade;
  late CurvedAnimation _reducedFade;

  @override
  void initState() {
    super.initState();
    _createCurves();
  }

  @override
  void didUpdateWidget(_JyPageTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _disposeCurves();
      _createCurves();
    }
  }

  @override
  void dispose() {
    _disposeCurves();
    super.dispose();
  }

  void _createCurves() {
    _move = CurvedAnimation(
      parent: widget.animation,
      curve: JyCurves.emphasized,
      reverseCurve: JyCurves.exitReverse,
    );
    _fade = CurvedAnimation(
      parent: widget.animation,
      curve: const Interval(0, 0.6, curve: Curves.easeOutCubic),
    );
    // The reduced fade lasts only [JyDurations.reduced] of the 280ms panel.
    _reducedFade = CurvedAnimation(
      parent: widget.animation,
      curve: Interval(
        0,
        (JyDurations.reduced.inMicroseconds /
                JyDurations.panel.inMicroseconds)
            .clamp(0.0, 1.0),
      ),
    );
  }

  void _disposeCurves() {
    _move.dispose();
    _fade.dispose();
    _reducedFade.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bool reduced = JyMotion.reducedOf(context);
    final double direction = Directionality.of(context) == TextDirection.rtl
        ? -1
        : 1;
    // The tree shape stays the same when the preference changes, so the
    // page keeps its state.
    return FadeTransition(
      opacity: reduced ? _reducedFade : _fade,
      child: AnimatedBuilder(
        animation: _move,
        child: widget.child,
        builder: (BuildContext context, Widget? child) {
          final double t = reduced ? 1 : _move.value;
          return Transform.translate(
            offset: Offset(direction * 24 * (1 - t), 0),
            child: Transform.scale(scale: 0.98 + 0.02 * t, child: child),
          );
        },
      ),
    );
  }
}
