import 'package:material_ui/material_ui.dart';

/// v3「精密陪伴」的颜色 token。
///
/// 挂在 [ThemeData.extensions] 上；页面用 [JyPalette.of] 取色，不写
/// `Color(0x…)`。字段名和规范表格里的 token 同名，[dark]、[light] 是两套值。
///
/// v3 把页面底色换成雾青/松烟、主强调色换成松绿/青绿，深浅两套都只用
/// 一个强调色；token 名沿用 v2（`signal` 是主行动/当前选择，`ember` 只留给
/// 伙伴在场），这样页面不必跟着改名。候选对比（以 v3 规格记录）：
/// 浅色 signal/canvas 5.66:1、白字/signal 6.28:1、正文/canvas 14.85:1、
/// 深色 signal/canvas 10.43:1、正文/canvas 16.01:1；其余见各组件测试。
@immutable
class JyPalette extends ThemeExtension<JyPalette> {
  /// 一套完整的 token。
  const JyPalette({
    required this.canvas,
    required this.slab,
    required this.raised,
    required this.overlay,
    required this.text1,
    required this.text2,
    required this.text3,
    required this.signal,
    required this.onSignal,
    required this.signalSoft,
    required this.onSignalSoft,
    required this.ember,
    required this.onEmber,
    required this.emberSoft,
    required this.onEmberSoft,
    required this.success,
    required this.warning,
    required this.danger,
    required this.onDanger,
    required this.dangerSoft,
    required this.onDangerSoft,
    required this.outline,
    required this.hairline,
    required this.edgeHighlight,
    required this.scrim,
    required this.shadow,
  });

  /// 深色（松烟底 + 青绿强调）。
  static const JyPalette dark = JyPalette(
    canvas: Color(0xFF111815),
    slab: Color(0xFF161E1A),
    raised: Color(0xFF1D2721),
    overlay: Color(0xFF1B2420),
    text1: Color(0xFFEDF3EE),
    text2: Color(0xFFAEB9B2),
    text3: Color(0xFF93A099),
    signal: Color(0xFF7AD6BA),
    onSignal: Color(0xFF07231B),
    signalSoft: Color(0xFF16332B),
    onSignalSoft: Color(0xFFC3EEDF),
    ember: Color(0xFFF2C98A),
    onEmber: Color(0xFF231806),
    emberSoft: Color(0xFF33281A),
    onEmberSoft: Color(0xFFF7DFB8),
    success: Color(0xFF6FD9AE),
    warning: Color(0xFFF1C86B),
    danger: Color(0xFFFF8591),
    onDanger: Color(0xFF2A0509),
    dangerSoft: Color(0xFF3A161B),
    onDangerSoft: Color(0xFFFFD3D7),
    outline: Color(0xFF6E7F77),
    hairline: Color(0xFF23302A),
    edgeHighlight: Color(0x14FFFFFF), // 白，8%
    scrim: Color(0x99000000), // 黑，60%
    shadow: Color(0x73000000), // 黑，45%
  );

  /// 浅色（雾青底 + 松绿强调）。
  static const JyPalette light = JyPalette(
    canvas: Color(0xFFF1F4EF),
    slab: Color(0xFFF7FAF5),
    raised: Color(0xFFE7EDE4),
    overlay: Color(0xFFFCFDFA),
    text1: Color(0xFF18211D),
    text2: Color(0xFF4A564F),
    text3: Color(0xFF5E6A63),
    signal: Color(0xFF146C60),
    onSignal: Color(0xFFFFFFFF),
    signalSoft: Color(0xFFD9E9E2),
    onSignalSoft: Color(0xFF0C3B32),
    ember: Color(0xFF8A5A24),
    onEmber: Color(0xFFFFFFFF),
    emberSoft: Color(0xFFF4E7D6),
    onEmberSoft: Color(0xFF4A2D08),
    success: Color(0xFF127A55),
    warning: Color(0xFF8A6100),
    danger: Color(0xFFC42F40),
    onDanger: Color(0xFFFFFFFF),
    dangerSoft: Color(0xFFFBE3E6),
    onDangerSoft: Color(0xFF6E0F1B),
    outline: Color(0xFF6F7C74),
    hairline: Color(0xFFDBE3DB),
    edgeHighlight: Color(0xFFFFFFFF), // 白，100%
    scrim: Color(0x66131F19), // #131F19，40%
    shadow: Color(0x1F131F19), // #131F19，12%
  );

  /// 按亮度取 [dark] 或 [light]。
  static JyPalette fallback(Brightness brightness) =>
      brightness == Brightness.dark ? dark : light;

  /// 当前主题挂的调色板；主题没挂时按主题亮度退回 [fallback]。
  static JyPalette of(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return theme.extension<JyPalette>() ?? fallback(theme.brightness);
  }

  /// 页面底色。
  final Color canvas;

  /// 主板。
  final Color slab;

  /// 板上的次级面：输入框、对方气泡、按下底。
  final Color raised;

  /// 弹窗、底部面板、dock、浮动输入条。
  final Color overlay;

  /// 主文字。
  final Color text1;

  /// 次要文字。
  final Color text2;

  /// 说明、时间。
  final Color text3;

  /// 交互主色、己方气泡。
  final Color signal;

  /// signal 上的文字。
  final Color onSignal;

  /// 选中底、徽标底。
  final Color signalSoft;

  /// signalSoft 上的文字。
  final Color onSignalSoft;

  /// AI 伙伴的在场。
  final Color ember;

  /// ember 上的文字。
  final Color onEmber;

  /// 伙伴相关的底。
  final Color emberSoft;

  /// emberSoft 上的文字。
  final Color onEmberSoft;

  /// 成功。
  final Color success;

  /// 警告。
  final Color warning;

  /// 错误、危险操作。
  final Color danger;

  /// danger 上的文字。
  final Color onDanger;

  /// 错误提示条底。
  final Color dangerSoft;

  /// dangerSoft 上的文字。
  final Color onDangerSoft;

  /// 可交互控件的边界（对各面 ≥3:1）。
  final Color outline;

  /// 装饰性分隔，不承载信息。
  final Color hairline;

  /// 板上沿高光；浅色只画在 raised 和 canvas 上。
  final Color edgeHighlight;

  /// 遮罩。
  final Color scrim;

  /// 悬浮物阴影。
  final Color shadow;

  /// 第 4 节的 ColorScheme 映射。surfaceContainerHighest 没有对应 token：
  /// 深色 #24312B、浅色 #E3EAE2。关掉 surfaceTint，面只用 token 色。
  ColorScheme toColorScheme(Brightness brightness) {
    return ColorScheme(
      brightness: brightness,
      primary: signal,
      onPrimary: onSignal,
      primaryContainer: signalSoft,
      onPrimaryContainer: onSignalSoft,
      secondary: ember,
      onSecondary: onEmber,
      secondaryContainer: emberSoft,
      onSecondaryContainer: onEmberSoft,
      tertiary: success,
      onTertiary: onSignal,
      error: danger,
      onError: onDanger,
      errorContainer: dangerSoft,
      onErrorContainer: onDangerSoft,
      surface: slab,
      onSurface: text1,
      onSurfaceVariant: text2,
      surfaceDim: canvas,
      surfaceContainerLowest: canvas,
      surfaceContainerLow: slab,
      surfaceContainer: raised,
      surfaceContainerHigh: overlay,
      surfaceContainerHighest: brightness == Brightness.dark
          ? const Color(0xFF24312B)
          : const Color(0xFFE3EAE2),
      outline: outline,
      outlineVariant: hairline,
      shadow: shadow.withAlpha(0xFF),
      scrim: scrim.withAlpha(0xFF),
      surfaceTint: const Color(0x00000000),
    );
  }

  @override
  JyPalette copyWith({
    Color? canvas,
    Color? slab,
    Color? raised,
    Color? overlay,
    Color? text1,
    Color? text2,
    Color? text3,
    Color? signal,
    Color? onSignal,
    Color? signalSoft,
    Color? onSignalSoft,
    Color? ember,
    Color? onEmber,
    Color? emberSoft,
    Color? onEmberSoft,
    Color? success,
    Color? warning,
    Color? danger,
    Color? onDanger,
    Color? dangerSoft,
    Color? onDangerSoft,
    Color? outline,
    Color? hairline,
    Color? edgeHighlight,
    Color? scrim,
    Color? shadow,
  }) {
    return JyPalette(
      canvas: canvas ?? this.canvas,
      slab: slab ?? this.slab,
      raised: raised ?? this.raised,
      overlay: overlay ?? this.overlay,
      text1: text1 ?? this.text1,
      text2: text2 ?? this.text2,
      text3: text3 ?? this.text3,
      signal: signal ?? this.signal,
      onSignal: onSignal ?? this.onSignal,
      signalSoft: signalSoft ?? this.signalSoft,
      onSignalSoft: onSignalSoft ?? this.onSignalSoft,
      ember: ember ?? this.ember,
      onEmber: onEmber ?? this.onEmber,
      emberSoft: emberSoft ?? this.emberSoft,
      onEmberSoft: onEmberSoft ?? this.onEmberSoft,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      danger: danger ?? this.danger,
      onDanger: onDanger ?? this.onDanger,
      dangerSoft: dangerSoft ?? this.dangerSoft,
      onDangerSoft: onDangerSoft ?? this.onDangerSoft,
      outline: outline ?? this.outline,
      hairline: hairline ?? this.hairline,
      edgeHighlight: edgeHighlight ?? this.edgeHighlight,
      scrim: scrim ?? this.scrim,
      shadow: shadow ?? this.shadow,
    );
  }

  @override
  JyPalette lerp(covariant ThemeExtension<JyPalette>? other, double t) {
    if (other is! JyPalette) {
      return this;
    }
    final List<Color> a = _colors;
    final List<Color> b = other._colors;
    return _fromColors(<Color>[
      for (int i = 0; i < a.length; i++) Color.lerp(a[i], b[i], t)!,
    ]);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is! JyPalette) {
      return false;
    }
    final List<Color> a = _colors;
    final List<Color> b = other._colors;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_colors);

  List<Color> get _colors => <Color>[
    canvas,
    slab,
    raised,
    overlay,
    text1,
    text2,
    text3,
    signal,
    onSignal,
    signalSoft,
    onSignalSoft,
    ember,
    onEmber,
    emberSoft,
    onEmberSoft,
    success,
    warning,
    danger,
    onDanger,
    dangerSoft,
    onDangerSoft,
    outline,
    hairline,
    edgeHighlight,
    scrim,
    shadow,
  ];

  static JyPalette _fromColors(List<Color> c) {
    return JyPalette(
      canvas: c[0],
      slab: c[1],
      raised: c[2],
      overlay: c[3],
      text1: c[4],
      text2: c[5],
      text3: c[6],
      signal: c[7],
      onSignal: c[8],
      signalSoft: c[9],
      onSignalSoft: c[10],
      ember: c[11],
      onEmber: c[12],
      emberSoft: c[13],
      onEmberSoft: c[14],
      success: c[15],
      warning: c[16],
      danger: c[17],
      onDanger: c[18],
      dangerSoft: c[19],
      onDangerSoft: c[20],
      outline: c[21],
      hairline: c[22],
      edgeHighlight: c[23],
      scrim: c[24],
      shadow: c[25],
    );
  }
}
