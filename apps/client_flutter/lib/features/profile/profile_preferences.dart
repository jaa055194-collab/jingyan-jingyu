import 'package:material_ui/material_ui.dart';

/// Local-device profile customisation: limits, keys and normalisation.
///
/// The host has no profile or avatar API yet, so the display name, signature
/// and avatar style live only in this device's encrypted settings map. Nothing
/// here is sent to, read from or restored by the host; the bounded values and
/// the unknown-style fallback are therefore the only validation there is.

/// Longest accepted local display name, in characters.
const int profileDisplayNameMaxCharacters = 24;

/// Longest accepted local signature, in characters.
const int profileSignatureMaxCharacters = 60;

/// Device-settings keys for the local profile.
const String profileDisplayNamePreferenceKey = 'profileDisplayName';
const String profileSignaturePreferenceKey = 'profileSignature';
const String profileAvatarStylePreferenceKey = 'profileAvatarStyle';

/// Built-in avatar style identifiers.
///
/// Kept free of widgets so the runtime can validate a persisted id without
/// importing the picker. The picker owns the visible glyphs and palette tints.
abstract final class ProfileAvatarStyleIds {
  /// The default: the local name's first character on a soft accent disc.
  static const String letter = 'letter';
  static const String spark = 'spark';
  static const String moon = 'moon';
  static const String pine = 'pine';
  static const String wave = 'wave';
  static const String cloud = 'cloud';
  static const String note = 'note';
  static const String heart = 'heart';
  static const String sun = 'sun';
  static const String paw = 'paw';

  /// Style shown when no choice is stored or a stored id is unknown.
  static const String defaultStyle = letter;

  /// Every selectable style, in picker order. The first is [defaultStyle].
  static const List<String> all = <String>[
    letter,
    spark,
    moon,
    pine,
    wave,
    cloud,
    note,
    heart,
    sun,
    paw,
  ];

  /// True when [id] names a built-in style.
  static bool isValid(String id) => all.contains(id);
}

final RegExp _profileControlCharacters = RegExp(r'[\x00-\x1f\x7f]');

String _cleanSingleLine(String value) =>
    value.replaceAll(_profileControlCharacters, ' ').trim();

String _takeCharacters(String value, int max) {
  final Characters characters = value.characters;
  return characters.length <= max ? value : characters.take(max).toString();
}

/// The bounded display name stored on this device, or '' when none is stored.
///
/// A persisted value that is too long or carries control characters is
/// repaired instead of being trusted: loading never shows an unbounded name.
String normalizeProfileDisplayName(Object? raw) {
  if (raw is! String) {
    return '';
  }
  return _takeCharacters(
    _cleanSingleLine(raw),
    profileDisplayNameMaxCharacters,
  );
}

/// The bounded signature stored on this device, or '' when none is stored.
String normalizeProfileSignature(Object? raw) {
  if (raw is! String) {
    return '';
  }
  return _takeCharacters(_cleanSingleLine(raw), profileSignatureMaxCharacters);
}

/// A stored avatar style id, or [ProfileAvatarStyleIds.defaultStyle].
String normalizeProfileAvatarStyleId(Object? raw) =>
    raw is String && ProfileAvatarStyleIds.isValid(raw)
    ? raw
    : ProfileAvatarStyleIds.defaultStyle;

/// Why [raw] cannot be saved as a display name, or null when it can.
///
/// An empty value is not valid here: clearing the local override is an
/// explicit revert action, which the runtime accepts as an empty setter value
/// without running this check.
String? profileDisplayNameError(String raw) {
  final String value = raw.trim();
  if (value.isEmpty) {
    return '昵称需要 1–24 个字符';
  }
  if (_profileControlCharacters.hasMatch(value)) {
    return '昵称不能包含换行或控制字符';
  }
  if (value.characters.length > profileDisplayNameMaxCharacters) {
    return '昵称最多 $profileDisplayNameMaxCharacters 个字符';
  }
  return null;
}

/// Why [raw] cannot be saved as a signature, or null when it can.
///
/// The signature may be empty: it is optional and its absence is a real state,
/// not a validation error.
String? profileSignatureError(String raw) {
  final String value = raw.trim();
  if (_profileControlCharacters.hasMatch(value)) {
    return '签名不能包含换行或控制字符';
  }
  if (value.characters.length > profileSignatureMaxCharacters) {
    return '签名最多 $profileSignatureMaxCharacters 个字符';
  }
  return null;
}
