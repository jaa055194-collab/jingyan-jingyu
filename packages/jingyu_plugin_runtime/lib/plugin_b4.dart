/// B4 trusted Host extensions, transactional HMR, generated plugins and MCP.
///
/// This entry point stays free of Flutter and `dart:io`. Import
/// `plugin_mcp_io.dart` separately for the guarded process/HTTP adapters.
library;

export 'src/plugin_activation.dart';
export 'src/plugin_dynamic.dart';
export 'src/plugin_hmr.dart';
export 'src/plugin_host_extension.dart';
export 'src/plugin_mcp.dart';
export 'src/plugin_operation_lock.dart';
