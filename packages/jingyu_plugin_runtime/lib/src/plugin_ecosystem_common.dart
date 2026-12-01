/// Shared cancellation and HTTP transport contracts for plugin ecosystem IO.
library;

import 'dart:typed_data';

/// Cooperative cancellation for source inspection, downloads and installation.
///
/// Cancellation is sticky. IO adapters receive the same token so they can stop
/// before writing or returning bytes; the installer checks it again before any
/// manager mutation.
final class PluginOperationCancellation {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
  }
}

/// A bounded HTTP response. Response bodies are bytes, never decoded by the
/// transport, so callers can apply their own JSON or package validation.
final class PluginHttpResponse {
  const PluginHttpResponse({required this.statusCode, required this.bytes});

  final int statusCode;
  final Uint8List bytes;
}

/// Injectable HTTP boundary. Implementations must not add credentials or
/// implicit access to sources; they only fetch the exact URI supplied here.
abstract interface class PluginHttpTransport {
  Future<PluginHttpResponse> get(
    Uri uri, {
    required int maxBytes,
    PluginOperationCancellation? cancellation,
  });
}
