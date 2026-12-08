import 'dart:io';

/// Locates the bundled Kurolace model directories without downloading anything.
///
/// The host distribution ships `assets/kurolace/` next to the executable; a
/// developer checkout runs from `apps/host`. A deployer can override the root
/// with `JY_KUROLACE_ASSET_DIR` when the application files live elsewhere.
/// This only checks for the model files; it never opens ONNX or reads weights.
String resolveKurolaceAssetRoot() {
  final override = Platform.environment['JY_KUROLACE_ASSET_DIR'];
  if (override != null && override.trim().isNotEmpty) {
    return override.trim();
  }
  final executableDir = File(Platform.resolvedExecutable).parent.path;
  final candidates = [
    '${Directory.current.path}/assets/kurolace',
    '${Directory.current.path}/apps/host/assets/kurolace',
    '$executableDir/assets/kurolace',
    '$executableDir/../assets/kurolace',
  ];
  for (final candidate in candidates) {
    final normalized = File(candidate).absolute.path;
    final probe = File(
      '$normalized/kurolace-embed-small-zh-v1.1/model_quantized.onnx',
    );
    if (probe.existsSync()) return normalized;
  }
  return '${Directory.current.path}/assets/kurolace';
}
