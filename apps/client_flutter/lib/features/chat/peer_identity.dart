import 'dart:convert';

import 'package:material_ui/material_ui.dart';

/// Who the other side of a direct chat is, as this device shows it.
///
/// The host has no profile, avatar or remark API: a direct conversation carries
/// only its two account ids. [defaultName] is therefore the name this device
/// last read from the host (a friend's display name, or an own AI's persona
/// card name), and [remark] is a note stored only on this device for the
/// signed-in user. Neither value is ever sent to the host, so a remark is
/// visible to nobody but its author.
class ShellPeer {
  /// Creates the peer identity shown for one direct chat.
  const ShellPeer({
    this.accountId,
    this.peerKey = '',
    this.defaultName = '',
    this.remark = '',
    this.isAi = false,
  });

  /// The peer's host account id. Null while the member pair is unknown, for
  /// example on a cached direct chat before the next host read.
  final String? accountId;

  /// Opaque, stable key for this (owner, peer) pair on this device, never the
  /// account id itself: the account snapshot must not carry another account's
  /// identity, so the private remark is keyed by this hash.
  final String peerKey;

  /// The name read from the host; '' when this device has not read one yet.
  final String defaultName;

  /// This device's private note; '' when none is set.
  final String remark;

  /// True when the peer is one of the signed-in user's own AI accounts.
  final bool isAi;

  /// Whether a private remark replaces the default name.
  bool get hasRemark => remark.isNotEmpty;

  /// The name to show: the private remark first, then the default name.
  String get displayName => hasRemark ? remark : defaultName;

  /// A remark can only be edited while the peer's account id is known.
  bool get canEditRemark => accountId != null;

  @override
  bool operator ==(Object other) =>
      other is ShellPeer &&
      other.accountId == accountId &&
      other.peerKey == peerKey &&
      other.defaultName == defaultName &&
      other.remark == remark &&
      other.isAi == isAi;

  @override
  int get hashCode => Object.hash(
    accountId,
    peerKey,
    defaultName,
    remark,
    isAi,
  );
}

/// Longest accepted remark, in characters.
const int peerRemarkMaxCharacters = 24;

/// Longest default name kept for display, in characters. The host already
/// bounds friend and AI names to 100; this only repairs a hand-edited cache.
const int peerNameMaxCharacters = 100;

final RegExp _peerControlCharacters = RegExp(r'[\x00-\x1f\x7f]');

String _cleanSingleLine(String value) =>
    value.replaceAll(_peerControlCharacters, ' ').trim();

String _takeCharacters(String value, int max) {
  final Characters characters = value.characters;
  return characters.length <= max ? value : characters.take(max).toString();
}

/// The bounded remark stored on this device, or '' when none is stored.
///
/// A persisted value that is too long or carries control characters is
/// repaired instead of being trusted: loading never shows an unbounded remark.
String normalizePeerRemark(Object? raw) {
  if (raw is! String) {
    return '';
  }
  return _takeCharacters(_cleanSingleLine(raw), peerRemarkMaxCharacters);
}

/// The bounded default name stored on this device, or '' when none is stored.
String normalizePeerName(Object? raw) {
  if (raw is! String) {
    return '';
  }
  return _takeCharacters(_cleanSingleLine(raw), peerNameMaxCharacters);
}

/// Why [raw] cannot be saved as a remark, or null when it can.
///
/// An empty value is valid: clearing the remark is how the default name comes
/// back.
String? peerRemarkError(String raw) {
  final String value = raw.trim();
  if (value.isEmpty) {
    return null;
  }
  if (_peerControlCharacters.hasMatch(value)) {
    return '备注不能包含换行或控制字符';
  }
  if (value.characters.length > peerRemarkMaxCharacters) {
    return '备注最多 $peerRemarkMaxCharacters 个字符';
  }
  return null;
}

/// The persona card's own name from a host `layers` object: `p0.name`, then
/// `p0.称呼`. Returns '' when the card has neither, is malformed, or is not a
/// JSON object; the caller then falls back to the AI account's display name.
String personaCardNameFromLayers(Object? layers) {
  if (layers is! Map) {
    return '';
  }
  final Object? p0 = layers['p0'];
  if (p0 is! Map) {
    return '';
  }
  for (final String key in const <String>['name', '称呼']) {
    final Object? value = p0[key];
    if (value is String) {
      final String name = normalizePeerName(value);
      if (name.isNotEmpty) {
        return name;
      }
    }
  }
  return '';
}

/// [personaCardNameFromLayers] for the JSON text `PersonaV2Api.loadCard`
/// returns. Malformed text yields '' rather than throwing.
String personaCardNameFromCardJson(String cardJson) {
  try {
    return personaCardNameFromLayers(jsonDecode(cardJson));
  } on FormatException {
    return '';
  }
}
