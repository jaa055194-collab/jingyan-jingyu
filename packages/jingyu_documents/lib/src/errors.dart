/// Errors thrown by the shared document engine.
///
/// Validation errors keep the two categories used by the Work Modes browser
/// reference (`engine.js`): JavaScript `TypeError` maps to [type] and
/// JavaScript `RangeError` maps to [range]. Messages for the three Office
/// formats mirror the reference wording so fixtures can be compared directly.
class DocumentValidationException implements Exception {
  const DocumentValidationException._(this.category, this.message);

  /// Mirrors the reference `TypeError` category.
  const DocumentValidationException.type(String message)
      : this._(DocumentErrorCategory.type, message);

  /// Mirrors the reference `RangeError` category.
  const DocumentValidationException.range(String message)
      : this._(DocumentErrorCategory.range, message);

  final DocumentErrorCategory category;
  final String message;

  @override
  String toString() => 'DocumentValidationException(${category.name}): $message';
}

enum DocumentErrorCategory { type, range }

/// Raised through the byte stream when [DocumentCancelToken.cancel] was called
/// before the document finished. No complete document is produced.
class DocumentCancelledException implements Exception {
  const DocumentCancelledException();

  @override
  String toString() => 'DocumentCancelledException: document generation cancelled';
}

/// Raised when a validated document cannot be represented as valid output
/// (for example an XML 1.0-invalid code point or an internal ZIP limit).
class DocumentWriteException implements Exception {
  const DocumentWriteException(this.message);

  final String message;

  @override
  String toString() => 'DocumentWriteException: $message';
}
