/// Last-boundary redaction for host-supplied tool argument/result summaries.
/// The host must redact too; the client does not display a raw payload merely
/// because it arrived in an otherwise valid event.
abstract final class AgentSafeSummary {
  static const maxLength = 1024;

  static final _credential = RegExp(
    r'(authorization|api[_-]?key|access[_-]?token|refresh[_-]?token|token|secret|password|cookie)(\s*[:=]\s*)(?:bearer\s+)?[^\s,;]+',
    caseSensitive: false,
  );
  static final _bearer = RegExp(
    r'bearer\s+[A-Za-z0-9._~+/=-]+',
    caseSensitive: false,
  );
  static final _controls = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]');

  static String summarize(String raw) {
    var value = raw.replaceAll(_controls, ' ');
    value = value.replaceAllMapped(_credential, (match) {
      return '${match.group(1)}${match.group(2)}[已隐藏]';
    });
    value = value.replaceAll(_bearer, 'Bearer [已隐藏]');
    if (value.length > maxLength) {
      return '${value.substring(0, maxLength - 1)}…';
    }
    return value;
  }
}
