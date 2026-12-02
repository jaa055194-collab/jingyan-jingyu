import 'package:material_ui/material_ui.dart';

import '../../ui/jy_palette.dart';
import 'profile_preferences.dart';

/// Which palette token a built-in avatar style draws with.
enum ProfileAvatarTint { signal, ember, success, warning, onSignalSoft, text2 }

/// One built-in local avatar style: a glyph (or the name's first character)
/// on a palette-tinted disc.
class ProfileAvatarStyle {
  const ProfileAvatarStyle({
    required this.id,
    required this.label,
    required this.icon,
    required this.tint,
  });

  /// Stable identifier persisted in the device preferences.
  final String id;

  /// Short label shown under the picker tile.
  final String label;

  /// The glyph. The default [ProfileAvatarStyleIds.letter] style draws the
  /// name's first character instead.
  final IconData icon;

  /// The palette role used for the glyph and its soft disc.
  final ProfileAvatarTint tint;

  /// The resolved glyph colour for the current theme.
  Color colorOf(JyPalette palette) => switch (tint) {
    ProfileAvatarTint.signal => palette.signal,
    ProfileAvatarTint.ember => palette.ember,
    ProfileAvatarTint.success => palette.success,
    ProfileAvatarTint.warning => palette.warning,
    ProfileAvatarTint.onSignalSoft => palette.onSignalSoft,
    ProfileAvatarTint.text2 => palette.text2,
  };
}

/// Every built-in style, in picker order.
///
/// The ids match [ProfileAvatarStyleIds.all]; the UI test checks that the two
/// lists stay aligned. The default style is first.
const List<ProfileAvatarStyle> profileAvatarStyles = <ProfileAvatarStyle>[
  ProfileAvatarStyle(
    id: ProfileAvatarStyleIds.letter,
    label: '字母',
    icon: Icons.person_outline_rounded,
    tint: ProfileAvatarTint.signal,
  ),
  ProfileAvatarStyle(
    id: ProfileAvatarStyleIds.spark,
    label: '星光',
    icon: Icons.auto_awesome_rounded,
    tint: ProfileAvatarTint.ember,
  ),
  ProfileAvatarStyle(
    id: ProfileAvatarStyleIds.moon,
    label: '月牙',
    icon: Icons.dark_mode_rounded,
    tint: ProfileAvatarTint.onSignalSoft,
  ),
  ProfileAvatarStyle(
    id: ProfileAvatarStyleIds.pine,
    label: '松叶',
    icon: Icons.park_rounded,
    tint: ProfileAvatarTint.success,
  ),
  ProfileAvatarStyle(
    id: ProfileAvatarStyleIds.wave,
    label: '海浪',
    icon: Icons.waves_rounded,
    tint: ProfileAvatarTint.signal,
  ),
  ProfileAvatarStyle(
    id: ProfileAvatarStyleIds.cloud,
    label: '云朵',
    icon: Icons.cloud_rounded,
    tint: ProfileAvatarTint.text2,
  ),
  ProfileAvatarStyle(
    id: ProfileAvatarStyleIds.note,
    label: '音符',
    icon: Icons.music_note_rounded,
    tint: ProfileAvatarTint.ember,
  ),
  ProfileAvatarStyle(
    id: ProfileAvatarStyleIds.heart,
    label: '心形',
    icon: Icons.favorite_rounded,
    tint: ProfileAvatarTint.success,
  ),
  ProfileAvatarStyle(
    id: ProfileAvatarStyleIds.sun,
    label: '暖阳',
    icon: Icons.wb_sunny_rounded,
    tint: ProfileAvatarTint.warning,
  ),
  ProfileAvatarStyle(
    id: ProfileAvatarStyleIds.paw,
    label: '脚印',
    icon: Icons.pets_rounded,
    tint: ProfileAvatarTint.onSignalSoft,
  ),
];

/// The style named by [id], or the default style for an unknown id.
ProfileAvatarStyle profileAvatarStyleOf(String id) {
  for (final ProfileAvatarStyle style in profileAvatarStyles) {
    if (style.id == id) {
      return style;
    }
  }
  return profileAvatarStyles.first;
}

/// The local profile avatar: the chosen built-in style on a palette disc, or
/// the monogram fallback when the default style is selected or the name is
/// empty.
///
/// It is decorative and hidden from screen readers; the name it stands for is
/// always shown next to it.
class ProfileAvatar extends StatelessWidget {
  const ProfileAvatar({
    super.key,
    required this.styleId,
    required this.label,
    this.size = 72,
  });

  /// A [ProfileAvatarStyleIds] value; unknown ids fall back to the default.
  final String styleId;

  /// The name whose first character is the monogram fallback.
  final String label;

  /// The width and height.
  final double size;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final ProfileAvatarStyle style = profileAvatarStyleOf(
      normalizeProfileAvatarStyleId(styleId),
    );
    final bool monogram = style.id == ProfileAvatarStyleIds.defaultStyle;
    final Color tint = style.colorOf(palette);
    final Color ink = monogram ? palette.onSignalSoft : tint;
    final String name = normalizeProfileDisplayName(label);
    final Widget face = monogram && name.isNotEmpty
        ? Text(
            name.characters.first.toUpperCase(),
            textScaler: TextScaler.noScaling,
            style: TextStyle(
              color: ink,
              fontSize: size * 0.4,
              fontWeight: FontWeight.w600,
              height: 1,
            ),
          )
        : Icon(
            monogram ? Icons.person_outline_rounded : style.icon,
            size: size * 0.44,
            color: ink,
          );
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: size,
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: monogram ? palette.signalSoft : tint.withValues(alpha: 0.16),
            shape: CircleBorder(
              side: monogram
                  ? BorderSide.none
                  : BorderSide(color: tint.withValues(alpha: 0.35)),
            ),
          ),
          child: Center(child: face),
        ),
      ),
    );
  }
}
