/// Shared response-shape contract for client decoders (ADR 0006).
///
/// The client must tolerate a host that adds *optional* response fields, while
/// staying just as strict about everything it actually reads:
///
/// 1. **Required fields stay required.** [requireFields] never fills a default,
///    never coerces a type and never truncates; every field the DTO reads must
///    still pass that DTO's own type/range/consistency checks.
/// 2. **Unknown response keys are ignored.** A newer host may add optional
///    fields; a released client decodes exactly the fields it knows and does
///    not retain, render or forward the rest.
/// 3. **Sensitive keys are still denied.** An unknown key that names credential
///    material (`api_key`, `accessToken`, `authorization`, ...) is not treated
///    as forward compatibility: the whole payload is rejected instead of being
///    partly accepted. Declared fields are never affected, so the legitimate
///    `key_mask` metadata or a voice session `token` keeps working.
/// 4. **A receipt is not the resource.** A write receipt may carry extra
///    bookkeeping keys; the client still reads only the receipt fields it
///    declared and never treats the receipt as the stored resource.
///
/// Closed, domain-keyed maps (budget layers, capabilities, ...) use
/// [requireDomainKeys] instead: dropping an unknown layer or capability would
/// silently corrupt the cross-field totals the DTO verifies.
library;

/// Wire-shape checks shared by the `lib/net` response decoders.
abstract final class WireShape {
  static const _missing = FormatException('响应缺少必需字段');
  static const _sensitive = FormatException('响应包含敏感字段');
  static const _forbidden = FormatException('响应包含不应返回的字段');
  static const _shape = FormatException('响应字段形状无效');

  /// Credential words that mark an *unknown* key as sensitive. Matching is by
  /// whole word after splitting `_`/`-`/`.` and camelCase, so `authorId`,
  /// `kindLabel` or `monkey` stay benign while `api_key`, `apiKey`,
  /// `x-api-key` and `vendorKey` are all recognised.
  static const _sensitiveWords = {
    'key',
    'keys',
    'apikey',
    'accesskey',
    'secretkey',
    'privatekey',
    'sessionkey',
    'signingkey',
    'secret',
    'secrets',
    'clientsecret',
    'password',
    'passwd',
    'passphrase',
    'credential',
    'credentials',
    'authorization',
    'bearer',
    'cookie',
    'token',
    // `tokens` alone is deliberately absent: recorded-token counters such as
    // `dailyTokens`/`pendingTokens` are usage numbers, not credentials. The
    // compound credential names below still match after camel/snake splitting.
    'accesstoken',
    'accesstokens',
    'refreshtoken',
    'refreshtokens',
    'idtoken',
    'authtoken',
    'bearertoken',
    'sessiontoken',
    'csrftoken',
    'apitoken',
  };

  /// True when [raw] names credential material (see [_sensitiveWords]).
  static bool isSensitiveKey(String raw) {
    final words = <String>[];
    final buffer = StringBuffer();
    void flush() {
      if (buffer.isNotEmpty) {
        words.add(buffer.toString().toLowerCase());
        buffer.clear();
      }
    }

    var previousWasLowerOrDigit = false;
    for (final rune in raw.runes) {
      final char = String.fromCharCode(rune);
      if (char == '_' || char == '-' || char == '.' || char == ' ') {
        flush();
        previousWasLowerOrDigit = false;
        continue;
      }
      final isUpper = char.toUpperCase() == char && char.toLowerCase() != char;
      if (isUpper && previousWasLowerOrDigit) flush();
      buffer.write(char);
      previousWasLowerOrDigit = char.toLowerCase() == char &&
          char.toUpperCase() != char;
    }
    flush();
    return words.any(_sensitiveWords.contains);
  }

  /// Checks the *open* response contract for a DTO.
  ///
  /// Every [required] key must be present. [optional] keys may be present or
  /// absent. Any other key is ignored **unless** it looks like credential
  /// material, in which case the payload is rejected. Keys listed in
  /// [forbidden] are always rejected, even if they are also declared optional
  /// (used for content the adapter must never ingest, such as decrypted text
  /// or raw bytes in a metadata-only list).
  static void requireFields(
    Map<Object?, Object?> map,
    Set<String> required, {
    Set<String> optional = const {},
    Set<String> forbidden = const {},
  }) {
    for (final key in map.keys) {
      if (key is! String) throw _shape;
      if (forbidden.contains(key)) throw _forbidden;
    }
    for (final key in required) {
      if (!map.containsKey(key)) throw _missing;
    }
    if (map.length == required.length) return;
    final allowed = {...required, ...optional};
    for (final key in map.keys) {
      if (key is! String) throw _shape;
      if (!allowed.contains(key) && isSensitiveKey(key)) throw _sensitive;
    }
  }

  /// Checks a *closed*, domain-keyed map: exactly [keys], nothing else.
  ///
  /// This is intentionally not forward compatible. The map's keys are domain
  /// values (budget layers, capabilities, media kinds) that participate in
  /// totals or invariants; silently dropping an unknown entry would report
  /// wrong numbers. An extended domain therefore still decodes as an honest
  /// "unknown/unsupported" outcome instead of a plausible lie.
  static void requireDomainKeys(
    Map<Object?, Object?> map,
    Set<String> keys, {
    Set<String> optional = const {},
  }) {
    final allowed = {...keys, ...optional};
    if (map.keys.any((key) => key is! String || !allowed.contains(key))) {
      throw _shape;
    }
    for (final key in keys) {
      if (!map.containsKey(key)) throw _shape;
    }
  }
}
